import AVFoundation

/// Plays what HarmonyOS plays, and lends it the Mac's microphone while an app there
/// records. Both use one socket. Each part starts with five numbers:
/// "MPCM", stream, rate, channels | format<<8, bytes. "MMIC" asks for the microphone,
/// with rate 0 when it is no longer needed. See vm/guest/sound.py.
final class GuestSound {
    private struct Shape:Equatable {
        let rate:UInt32,channels:Int,kind:UInt32
        var width:Int {kind==1 ? 2 : kind==3 ? 3 : 4}
        init?(rate:UInt32,packed:UInt32) {
            self.rate=rate;channels=Int(packed&0xff);kind=packed>>8
            guard (8000...384000).contains(rate),(1...8).contains(channels),(1...4).contains(kind) else {return nil}
        }
    }
    private final class Stream {
        let shape:Shape,node=AVAudioPlayerNode(),format:AVAudioFormat
        var queued=0,playing=false
        init(shape:Shape,format:AVAudioFormat) {self.shape=shape;self.format=format}
    }
    private static let sound:UInt32=0x4d43504d,microphone:UInt32=0x43494d4d
    private let fd:Int32
    private let queue=DispatchQueue(label:"org.macmony.sound",qos:.userInteractive)
    private let engine=AVAudioEngine()
    private var streams:[UInt32:Stream]=[:]
    private var recorder:AVAudioEngine?
    private var wanted:(id:UInt32,shape:Shape)?
    private var observers:[NSObjectProtocol]=[]
    private var closed=false

    init(path:String) throws {
        fd=try openLocalSocket(path)
        // Another output was chosen, headphones for example: the engine has stopped.
        observers.append(NotificationCenter.default.addObserver(forName:.AVAudioEngineConfigurationChange,object:engine,queue:nil) {[weak self] _ in
            guard let self else {return}
            self.queue.async {self.forget()}
        })
        let fd=self.fd
        // The thread has the socket until it ends, so that its number is not reused.
        Thread.detachNewThread {[weak self] in
            defer {Darwin.close(fd)}
            while let head=Self.take(fd,20) {
                let n=head.withUnsafeBytes {raw in (0..<5).map {raw.loadUnaligned(fromByteOffset:$0*4,as:UInt32.self)}}
                guard n[0]==Self.sound || n[0]==Self.microphone,n[4]<=1<<20,let data=Self.take(fd,Int(n[4])),let self else {break}
                self.queue.async {
                    if n[0]==Self.sound {self.play(n[1],Shape(rate:n[2],packed:n[3]),data)}
                    else {self.listen(n[1],Shape(rate:n[2],packed:n[3]))}
                }
            }
            guard let self else {return}
            self.queue.async {self.finish()}
        }
    }
    /// For an output that macOS cannot turn down.
    func loudness(_ gain:Float) {queue.async {self.engine.mainMixerNode.outputVolume=gain}}
    func close() {
        shutdown(fd,SHUT_RDWR)
        queue.async {self.finish()}
    }
    deinit {observers.forEach(NotificationCenter.default.removeObserver)}

    private static func take(_ fd:Int32,_ count:Int)->[UInt8]? {
        var data=[UInt8](repeating:0,count:count),done=0
        while done<count {
            let n=data.withUnsafeMutableBytes {Darwin.read(fd,$0.baseAddress!+done,count-done)}
            if n<0 && errno==EINTR {continue}
            guard n>0 else {return nil}
            done+=n
        }
        return data
    }
    private func finish() {
        closed=true
        stopListening()
        forget()
    }
    private func forget() {
        for stream in streams.values {stream.node.stop();engine.detach(stream.node)}
        streams=[:]
        engine.stop()
    }

    // MARK: HarmonyOS plays
    private func play(_ id:UInt32,_ shape:Shape?,_ data:[UInt8]) {
        guard !closed,let shape else {return}
        if let old=streams[id],old.shape != shape {
            old.node.stop();engine.detach(old.node);streams[id]=nil
        }
        guard let stream=streams[id] ?? open(id,shape) else {return}
        let frames=data.count/(shape.width*shape.channels)
        // A tenth of a second waits already: rather a gap than a delay.
        guard frames>0,stream.queued<Int(shape.rate)/10,
              let buffer=AVAudioPCMBuffer(pcmFormat:stream.format,frameCapacity:AVAudioFrameCount(frames)),
              let out=buffer.floatChannelData else {return}
        buffer.frameLength=AVAudioFrameCount(frames)
        let outputs=Int(stream.format.channelCount)
        data.withUnsafeBytes {raw in
            for channel in 0..<outputs {
                for frame in 0..<frames {
                    let at=(frame*shape.channels+channel)*shape.width
                    switch shape.kind {
                    case 1: out[channel][frame]=Float(raw.loadUnaligned(fromByteOffset:at,as:Int16.self))/32768
                    case 2: out[channel][frame]=raw.loadUnaligned(fromByteOffset:at,as:Float.self)
                    case 3:
                        let value=Int32(raw[at])<<8|Int32(raw[at+1])<<16|Int32(Int8(bitPattern:raw[at+2]))<<24
                        out[channel][frame]=Float(value)/2147483648
                    default: out[channel][frame]=Float(raw.loadUnaligned(fromByteOffset:at,as:Int32.self))/2147483648
                    }
                }
            }
        }
        stream.queued+=frames
        stream.node.scheduleBuffer(buffer,completionCallbackType:.dataConsumed) {[weak self,weak stream] _ in
            guard let self else {return}
            self.queue.async {
                guard let stream else {return}
                stream.queued-=frames
                // Ran dry: collect a little again before going on.
                if stream.queued<=0 && stream.playing {stream.node.pause();stream.playing=false}
            }
        }
        if !stream.playing && stream.queued>=Int(shape.rate)/25 {
            stream.node.play();stream.playing=true
        }
    }
    private func open(_ id:UInt32,_ shape:Shape)->Stream? {
        // The Mac mixes two channels. Of more, the first two are left and right.
        guard let format=AVAudioFormat(standardFormatWithSampleRate:Double(shape.rate),channels:AVAudioChannelCount(min(shape.channels,2))) else {return nil}
        // HarmonyOS doesn't tell when a stream ends. Make room for new ones.
        for (key,stream) in streams where !stream.playing && stream.queued<=0 {
            engine.detach(stream.node);streams[key]=nil
        }
        let stream=Stream(shape:shape,format:format)
        engine.attach(stream.node)
        engine.connect(stream.node,to:engine.mainMixerNode,format:format)
        if !engine.isRunning {
            do {try engine.start()} catch {
                engine.detach(stream.node)
                return nil
            }
        }
        streams[id]=stream
        return stream
    }

    // MARK: HarmonyOS records
    private func listen(_ id:UInt32,_ shape:Shape?) {
        guard !closed else {return}
        guard let shape else {
            if wanted?.id==id {stopListening()}
            return
        }
        stopListening()
        wanted=(id,shape)
        // macOS asks the first time. Without permission HarmonyOS hears silence.
        AVCaptureDevice.requestAccess(for:.audio) {[weak self] allowed in
            guard allowed,let self else {return}
            self.queue.async {
                if !self.closed,let now=self.wanted,now.id==id {self.record(id,now.shape)}
            }
        }
    }
    private func stopListening() {
        wanted=nil
        recorder?.inputNode.removeTap(onBus:0)
        recorder?.stop()
        recorder=nil
    }
    private func record(_ id:UInt32,_ shape:Shape) {
        guard recorder==nil else {return}
        let engine=AVAudioEngine(),input=engine.inputNode,source=input.outputFormat(forBus:0)
        guard source.sampleRate>0,source.channelCount>0,
              let mono=AVAudioFormat(commonFormat:.pcmFormatFloat32,sampleRate:source.sampleRate,channels:1,interleaved:false),
              let target=AVAudioFormat(commonFormat:.pcmFormatFloat32,sampleRate:Double(shape.rate),channels:1,interleaved:false),
              let converter=AVAudioConverter(from:mono,to:target) else {return}
        input.installTap(onBus:0,bufferSize:AVAudioFrameCount(source.sampleRate/50),format:source) {[weak self] buffer,_ in
            guard let samples=buffer.floatChannelData,
                  let first=AVAudioPCMBuffer(pcmFormat:mono,frameCapacity:max(buffer.frameLength,1)) else {return}
            first.frameLength=buffer.frameLength
            first.floatChannelData![0].update(from:samples[0],count:Int(buffer.frameLength))
            let room=AVAudioFrameCount(Double(buffer.frameLength)*target.sampleRate/mono.sampleRate)+64
            guard let out=AVAudioPCMBuffer(pcmFormat:target,frameCapacity:room) else {return}
            var given=false
            converter.convert(to:out,error:nil) {_,status in
                status.pointee=given ? .noDataNow : .haveData
                defer {given=true}
                return given ? nil : first
            }
            guard out.frameLength>0 else {return}
            let values=Array(UnsafeBufferPointer(start:out.floatChannelData![0],count:Int(out.frameLength)))
            self?.queue.async {self?.send(id,shape,values)}
        }
        do {try engine.start()} catch {input.removeTap(onBus:0);return}
        recorder=engine
        // Another microphone was chosen.
        observers.append(NotificationCenter.default.addObserver(forName:.AVAudioEngineConfigurationChange,object:engine,queue:nil) {[weak self,weak engine] _ in
            guard let self else {return}
            self.queue.async {
                guard let engine,self.recorder===engine,let now=self.wanted else {return}
                self.stopListening()
                self.wanted=now
                self.record(now.id,now.shape)
            }
        })
    }
    private func send(_ id:UInt32,_ shape:Shape,_ values:[Float]) {
        guard !closed,wanted?.id==id else {return}
        // 20 ms at a time, as HarmonyOS's own sound.
        for start in stride(from:0,to:values.count,by:Int(shape.rate)/50) {
            let part=values[start..<min(values.count,start+Int(shape.rate)/50)]
            var body=Data(capacity:part.count*shape.width*shape.channels)
            for value in part {
                let v=min(max(value,-1),1)
                let bytes:[UInt8]
                switch shape.kind {
                case 1: bytes=withUnsafeBytes(of:Int16(v*32767).littleEndian,Array.init)
                case 2: bytes=withUnsafeBytes(of:v,Array.init)
                case 3: bytes=Array(withUnsafeBytes(of:Int32(v*8388607).littleEndian,Array.init).prefix(3))
                default: bytes=withUnsafeBytes(of:Int32(Double(v)*2147483647).littleEndian,Array.init)
                }
                for _ in 0..<shape.channels {body.append(contentsOf:bytes)}
            }
            var message=Data()
            for number in [Self.sound,id,shape.rate,UInt32(shape.channels)|shape.kind<<8,UInt32(body.count)] {
                withUnsafeBytes(of:number.littleEndian) {message.append(contentsOf:$0)}
            }
            message.append(body)
            let whole=message.withUnsafeBytes {raw->Bool in
                var done=0
                while done<raw.count {
                    let n=Darwin.write(fd,raw.baseAddress!+done,raw.count-done)
                    if n<0 && errno==EINTR {continue}
                    guard n>0 else {return false}
                    done+=n
                }
                return true
            }
            if !whole {return stopListening()}
        }
    }
}
