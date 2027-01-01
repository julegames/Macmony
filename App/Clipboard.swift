import AppKit

/// Gives text that was copied on the Mac to HarmonyOS. The Mac's clipboard is only
/// read when something is about to be pasted there, so HarmonyOS does not see what
/// is copied for other apps. What HarmonyOS copied itself is kept if it is newer.
final class MacClipboard {
    static let most=1<<20
    private let path:String
    private let queue=DispatchQueue(label:"org.macmony.clipboard",qos:.userInteractive)
    private var fd:Int32 = -1
    private var number:UInt32=0
    /// The Mac's clipboard as it was when HarmonyOS last got or copied something.
    private var seen = -1

    init(path:String) {
        self.path=path
        queue.async {[weak self] in self?.connect()}
    }
    deinit {if fd>=0 {Darwin.close(fd)}}

    func copiedThere() {seen=NSPasteboard.general.changeCount}

    /// Calls back on the main thread, with false if the text did not get there.
    func offer(_ done:@escaping (Bool)->Void) {
        let board=NSPasteboard.general,now=board.changeCount
        guard now != seen else {return done(true)}
        guard let text=board.string(forType:.string)?.replacingOccurrences(of:"\0",with:""),!text.isEmpty else {
            return done(true)
        }
        let bytes=Data(text.utf8)
        guard bytes.count<=Self.most else {return done(false)}
        queue.async {[weak self] in
            let sent=self?.send(bytes) ?? false
            DispatchQueue.main.async {
                if sent {self?.seen=now}
                done(sent)
            }
        }
    }

    private func connect() {
        guard fd<0 else {return}
        var address=sockaddr_un()
        address.sun_family=sa_family_t(AF_UNIX)
        guard path.utf8.count<MemoryLayout.size(ofValue:address.sun_path) else {return}
        withUnsafeMutableBytes(of:&address.sun_path) {$0.copyBytes(from:path.utf8)}
        let s=socket(AF_UNIX,SOCK_STREAM,0)
        guard s>=0 else {return}
        var on:Int32=1,limit=timeval(tv_sec:4,tv_usec:0)
        setsockopt(s,SOL_SOCKET,SO_NOSIGPIPE,&on,socklen_t(MemoryLayout<Int32>.size))
        setsockopt(s,SOL_SOCKET,SO_RCVTIMEO,&limit,socklen_t(MemoryLayout<timeval>.size))
        setsockopt(s,SOL_SOCKET,SO_SNDTIMEO,&limit,socklen_t(MemoryLayout<timeval>.size))
        _=fcntl(s,F_SETFD,FD_CLOEXEC)
        let ok=withUnsafePointer(to:&address) {
            $0.withMemoryRebound(to:sockaddr.self,capacity:1) {Darwin.connect(s,$0,socklen_t(MemoryLayout<sockaddr_un>.size))==0}
        }
        if ok {fd=s} else {Darwin.close(s)}
    }

    private func send(_ text:Data)->Bool {
        connect()
        guard fd>=0 else {return false}
        number&+=1
        let message=Data("TEXT \(number) \(text.count)\n".utf8)+text
        let written=message.withUnsafeBytes { b->Bool in
            var at=0
            while at<b.count {
                let n=Darwin.write(fd,b.baseAddress!+at,b.count-at)
                if n>0 {at+=n} else if errno != EINTR {return false}
            }
            return true
        }
        if written,let answer=line() {
            if answer=="OK \(number)" {return true}
            if answer.hasPrefix("ERROR \(number)") {return false}
        }
        // Too late or broken: start afresh, so that no old answer is taken for a new one.
        Darwin.close(fd)
        fd = -1
        return false
    }

    private func line()->String? {
        var out=[UInt8](),c:UInt8=0
        while out.count<200 {
            let n=Darwin.read(fd,&c,1)
            if n<0 && errno==EINTR {continue}
            if n != 1 {return nil}
            if c==10 {return String(decoding:out,as:UTF8.self)}
            out.append(c)
        }
        return nil
    }
}
