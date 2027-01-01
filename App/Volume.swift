import AudioToolbox
import Foundation

/// Keeps the Mac's volume and HarmonyOS's slider together, in both directions.
/// HarmonyOS plays at its full level and the Mac turns it down, as turning it down
/// twice would be too quiet. Some outputs, HDMI for example, have no volume in macOS.
/// There HarmonyOS's slider sets how loud Macmony plays.
@MainActor final class Volume {
    struct Setting:Equatable {
        /// 0 to 100
        var level:Int
        var muted:Bool
        /// The Mac can only choose one of 15 steps in HarmonyOS, see vm/guest/volume.c.
        private var step:Int {level>0 ? max(1,(level*15+50)/100) : 0}
        func matches(_ other:Setting)->Bool {muted==other.muted && (muted || step==other.step)}
    }
    private let send:(Setting)->Void
    private let gain:(Float)->Void
    var read:()->Setting?={Volume.measure()}
    var write:(Setting)->Void={Volume.apply($0)}
    private var guest:Setting?
    private var goal:(Setting,until:TimeInterval)?   // sent to HarmonyOS, which has not got there yet
    private var quiet:TimeInterval=0                 // until then the Mac follows HarmonyOS
    private var watched:[(AudioObjectID,AudioObjectPropertyAddress,AudioObjectPropertyListenerBlock)]=[]
    private var device=AudioObjectID(kAudioObjectUnknown)
    private var later:DispatchWorkItem?

    init(send:@escaping (Setting)->Void,gain:@escaping (Float)->Void) {
        self.send=send;self.gain=gain
        var chosen=Self.address(kAudioHardwarePropertyDefaultOutputDevice,kAudioObjectPropertyScopeGlobal)
        let system=AudioObjectID(kAudioObjectSystemObject)
        let block:AudioObjectPropertyListenerBlock={[weak self] _,_ in
            MainActor.assumeIsolated {self?.follow();self?.quiet=0;self?.macChanged()}
        }
        AudioObjectAddPropertyListenerBlock(system,&chosen,.main,block)
        watched=[(system,chosen,block)]
        follow()
    }
    func close() {
        later?.cancel()
        for (id,address,block) in watched {var a=address;AudioObjectRemovePropertyListenerBlock(id,&a,.main,block)}
        watched=[]
    }

    private func follow() {
        for (id,address,block) in watched.dropFirst() {var a=address;AudioObjectRemovePropertyListenerBlock(id,&a,.main,block)}
        watched.removeSubrange(1...)
        device=Self.output
        for what in [kAudioHardwareServiceDeviceProperty_VirtualMainVolume,kAudioDevicePropertyMute] {
            var a=Self.address(what)
            guard AudioObjectHasProperty(device,&a) else {continue}
            let block:AudioObjectPropertyListenerBlock={[weak self] _,_ in MainActor.assumeIsolated {self?.macChanged()}}
            if AudioObjectAddPropertyListenerBlock(device,&a,.main,block)==noErr {watched.append((device,a,block))}
        }
    }

    /// The volume keys, Control Center, or another output.
    func macChanged() {
        guard guest != nil else {return}
        guard let now=read() else {return play()}
        gain(1)
        let time=ProcessInfo.processInfo.systemUptime
        guard time>=quiet else {return settle(quiet-time)}
        guard let guest,!now.matches(guest) else {return}
        if let goal,goal.0.matches(now),time<goal.until {return}
        goal=(now,time+1.5)
        send(now)
    }
    /// Looks again when the other side has come to rest, so that the two end up the same.
    private func settle(_ wait:TimeInterval) {
        later?.cancel()
        let work=DispatchWorkItem {[weak self] in MainActor.assumeIsolated {self?.macChanged()}}
        later=work
        DispatchQueue.main.asyncAfter(deadline:.now()+wait+0.05,execute:work)
    }

    /// HarmonyOS's slider, its volume keys or an app. The Mac decides at the start.
    func changed(_ setting:Setting) {
        var now=setting
        // It says 0 while it is muted. The Mac keeps its level then.
        if now.muted {now.level=read()?.level ?? guest?.level ?? 0}
        let first=guest==nil,time=ProcessInfo.processInfo.systemUptime
        guest=now
        guard let mac=read() else {return play()}
        gain(1)
        if first {return macChanged()}
        if let goal {
            if now.matches(goal.0) {self.goal=nil;return}
            if time<goal.until {return settle(goal.until-time)}
            self.goal=nil
        }
        guard now != mac else {return}
        quiet=time+0.6
        write(now)
        // Some outputs have fewer steps than HarmonyOS, which then takes over theirs.
        settle(0.6)
    }

    /// The Mac cannot turn this output down.
    private func play() {
        guard let guest else {return}
        gain(guest.muted ? 0 : Self.loudness(guest.level))
    }
    /// About as loud as a slider of the Mac: 0 dB at the top, -48 dB at 1 percent.
    nonisolated static func loudness(_ level:Int)->Float {
        level<=0 ? 0 : pow(10,-48*(1-Float(min(100,level))/100)/20)
    }

    // MARK: The Mac's output

    private nonisolated static func address(_ what:AudioObjectPropertySelector,_ scope:AudioObjectPropertyScope=kAudioDevicePropertyScopeOutput)->AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector:what,mScope:scope,mElement:kAudioObjectPropertyElementMain)
    }
    private static var output:AudioObjectID {
        var id=AudioObjectID(kAudioObjectUnknown),size=UInt32(MemoryLayout<AudioObjectID>.size)
        var a=address(kAudioHardwarePropertyDefaultOutputDevice,kAudioObjectPropertyScopeGlobal)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),&a,0,nil,&size,&id)
        return id
    }
    private static func settable(_ id:AudioObjectID,_ what:AudioObjectPropertySelector)->Bool {
        var a=address(what),can=DarwinBoolean(false)
        return AudioObjectHasProperty(id,&a) && AudioObjectIsPropertySettable(id,&a,&can)==noErr && can.boolValue
    }
    private static func measure()->Setting? {
        let id=output
        guard id != kAudioObjectUnknown,settable(id,kAudioHardwareServiceDeviceProperty_VirtualMainVolume) else {return nil}
        var volume:Float32=0,size=UInt32(MemoryLayout<Float32>.size),a=address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
        guard AudioObjectGetPropertyData(id,&a,0,nil,&size,&volume)==noErr else {return nil}
        var mute:UInt32=0
        size=UInt32(MemoryLayout<UInt32>.size);a=address(kAudioDevicePropertyMute)
        if AudioObjectHasProperty(id,&a) {AudioObjectGetPropertyData(id,&a,0,nil,&size,&mute)}
        return Setting(level:Int((max(0,min(1,volume))*100).rounded()),muted:mute != 0)
    }
    private static func apply(_ to:Setting) {
        let id=output
        let now=measure()
        if now?.level != to.level {
            var volume=Float32(to.level)/100,a=address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
            AudioObjectSetPropertyData(id,&a,0,nil,UInt32(MemoryLayout<Float32>.size),&volume)
        }
        if now?.muted != to.muted,settable(id,kAudioDevicePropertyMute) {
            var mute:UInt32=to.muted ? 1 : 0,a=address(kAudioDevicePropertyMute)
            AudioObjectSetPropertyData(id,&a,0,nil,UInt32(MemoryLayout<UInt32>.size),&mute)
        }
    }
}
