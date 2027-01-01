import Foundation

@main struct VolumeTests {
    @MainActor static func wait(_ s:TimeInterval) {RunLoop.main.run(until:Date(timeIntervalSinceNow:s))}
    @MainActor static func main() {
        var mac:Volume.Setting?=Volume.Setting(level:40,muted:false),sent=[Volume.Setting](),gain:Float=1
        let v=Volume(send:{sent.append($0)},gain:{gain=$0})
        v.read={mac};v.write={mac=$0}
        func set(_ l:Int,_ m:Bool=false)->Volume.Setting {.init(level:l,muted:m)}
        v.macChanged()
        precondition(sent.isEmpty,"nothing is sent before HarmonyOS is there")
        v.changed(set(33))
        precondition(sent==[set(40)] && mac==set(40),"the Mac decides at the start")
        v.changed(set(40))
        mac=set(42);v.macChanged()
        precondition(sent.count==1,"too little for a step in HarmonyOS")
        // A volume key on the Mac.
        mac=set(46);v.macChanged();v.macChanged()
        precondition(sent==[set(40),set(46)],"each change is sent once")
        v.changed(set(47))
        precondition(mac==set(46),"HarmonyOS's rounding does not move the Mac")
        // Dragging HarmonyOS's slider, the Mac follows and does not answer.
        for l in [50,55,61] {v.changed(set(l));precondition(mac==set(l));v.macChanged()}
        wait(0.8)
        precondition(sent.count==2,"no echo")
        v.changed(set(0,true))
        precondition(mac==set(61,true),"mute")
        wait(0.8)
        mac=set(61);v.macChanged();v.changed(set(61))
        precondition(sent.last==set(61),"unmuted on the Mac")
        // An output with few steps rounds: HarmonyOS takes over its level in the end.
        v.write={mac=Volume.Setting(level:($0.level/6)*6,muted:$0.muted)}
        v.changed(set(70));precondition(mac==set(66))
        wait(0.8)
        precondition(sent.last==set(66),"rounded level")
        // An output without a volume: Macmony plays as loud as HarmonyOS's slider.
        mac=nil
        v.changed(set(100));precondition(gain==1)
        v.changed(set(50));precondition(gain>0.05 && gain<0.08)
        v.changed(set(50,true));precondition(gain==0)
        mac=set(20);v.macChanged()
        precondition(gain==1 && sent.last==set(20),"back to one with a volume")
        v.close()
        print("Volume: all passed")
    }
}
