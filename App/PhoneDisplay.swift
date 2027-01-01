import AppKit
import SwiftUI
import Darwin

// Local RFB client for QEMU. Only raw rectangles are negotiated. No TCP listener.
enum ScreenError:Error { case disconnected, protocolMismatch }

func openLocalSocket(_ path:String) throws -> Int32 {
    let fd = socket(AF_UNIX,SOCK_STREAM,0)
    guard fd>=0 else { throw ScreenError.disconnected }
    var addr=sockaddr_un()
    addr.sun_family=sa_family_t(AF_UNIX)
    addr.sun_len=UInt8(MemoryLayout<sockaddr_un>.size)
    let bytes=path.utf8CString
    guard bytes.count<=MemoryLayout.size(ofValue:addr.sun_path) else {
        Darwin.close(fd);throw ScreenError.protocolMismatch
    }
    withUnsafeMutableBytes(of:&addr.sun_path) { raw in raw.copyBytes(from:bytes.map{UInt8(bitPattern:$0)}) }
    var flag:Int32=1
    setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&flag,socklen_t(MemoryLayout.size(ofValue:flag)))
    let connected=withUnsafePointer(to:&addr) { ptr in
        ptr.withMemoryRebound(to:sockaddr.self,capacity:1) {
            Darwin.connect(fd,$0,socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    if connected != 0 { Darwin.close(fd);throw ScreenError.disconnected }
    return fd
}

final class LocalDisplay {
    private let fd:Int32
    private let harmonyScanout:Bool
    init(path:String,harmonyScanout:Bool=true) throws {
        self.harmonyScanout=harmonyScanout
        fd=try openLocalSocket(path)
    }
    deinit { Darwin.close(fd) }
    func read(_ n:Int) throws -> [UInt8] {
        var data=[UInt8](repeating:0,count:n)
        try data.withUnsafeMutableBytes { raw in
            var offset=0
            while offset<n {
                let count=Darwin.read(fd,raw.baseAddress!+offset,n-offset)
                if count<0 && errno==EINTR { continue }
                guard count>0 else { throw ScreenError.disconnected }
                offset+=count
            }
        }
        return data
    }
    func send(_ data:[UInt8]) throws {
        let count=data.withUnsafeBytes { Darwin.write(fd,$0.baseAddress!,data.count) }
        guard count==data.count else { throw ScreenError.disconnected }
    }
    func number(_ n:Int) throws -> Int { try read(n).reduce(0){$0*256+Int($1)} }
    func receive(_ deliver:(CGImage,Bool)->Void) throws {
        let version=Array("RFB 003.008\n".utf8)
        guard try read(12)==version else {throw ScreenError.protocolMismatch}
        try send(version)
        guard try read(number(1)).contains(1) else {throw ScreenError.protocolMismatch}
        try send([1])
        guard try number(4)==0 else {throw ScreenError.protocolMismatch}
        try send([1])
        var w=try number(2),h=try number(2)
        func valid(_ x:Int,_ y:Int)->Bool { x>0 && y>0 && x<=4096 && y<=4096 && x*y<=4096*2160 }
        guard valid(w,h) else {throw ScreenError.protocolMismatch}
        _=try read(16)
        let length=try number(4)
        guard length<4096 else {throw ScreenError.protocolMismatch}
        _=try read(length)
        try send([0,0,0,0,32,24,0,1,0,255,0,255,0,255,16,8,0,0,0,0])
        // Virtio GPU starts with a firmware resolution, then switches modes.
        try send([2,0,0,2,0,0,0,0,255,255,255,33])
        var pixels=Data(count:w*h*4)
        var incremental:UInt8=0
        while true {
            try send([3,incremental,0,0,0,0,UInt8(w>>8),UInt8(w&255),UInt8(h>>8),UInt8(h&255)])
            incremental=1
            while true {
                let type=try number(1)
                if type==0 { break }
                if type==2 {continue}
                guard type==3 else {throw ScreenError.protocolMismatch}
                _=try read(3)
                let n=try number(4)
                guard n<=1048576 else {throw ScreenError.protocolMismatch}
                _=try read(n)
            }
            _=try read(1)
            let count=try number(2)
            for _ in 0..<count {
                let x=try number(2),y=try number(2),rw=try number(2),rh=try number(2)
                let encoding=try number(4)
                if encoding==0xffffff21 {
                    guard valid(rw,rh) else {throw ScreenError.protocolMismatch}
                    w=rw;h=rh
                    pixels=Data(count:w*h*4)
                    incremental=0
                    continue
                }
                guard encoding==0, x+rw<=w,y+rh<=h, rw>0,rh>0 else { throw ScreenError.protocolMismatch }
                let raw=try read(rw*rh*4)
                pixels.withUnsafeMutableBytes { dst in raw.withUnsafeBytes { src in
                    for row in 0..<rh {
                        memcpy(dst.baseAddress!+((y+row)*w+x)*4,src.baseAddress!+row*rw*4,rw*4)
                    }
                }}
            }
            // The software compositor copies RGBX layers into an XR24 scanout.
            // Interpret the received bytes directly. RAMFB recovery uses BGRX.
            let flags=harmonyScanout
                ? CGBitmapInfo.byteOrder32Big.union(CGBitmapInfo(rawValue:CGImageAlphaInfo.noneSkipLast.rawValue))
                : CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue:CGImageAlphaInfo.noneSkipFirst.rawValue))
            if incremental != 0,count>0,let provider=CGDataProvider(data:pixels as CFData),
               let image=CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:w*4,
                                 space:CGColorSpace(name:CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),bitmapInfo:flags,provider:provider,
                                 decode:nil,shouldInterpolate:true,intent:.defaultIntent) {
                let visible=pixels.withUnsafeBytes { (buf:UnsafeRawBufferPointer)->Bool in
                    for i in stride(from:0,to:buf.count-3,by:388) {
                        if buf[i]>12 || buf[i+1]>12 || buf[i+2]>12 {return true}
                    }
                    return false
                }
                deliver(image,visible)
            }
        }
    }
}

struct PhoneDisplay: View {
    @ObservedObject var session:Session
    @Binding var settings:Bool
    @State private var started:Date?
    @AppStorage("phoneBezel") private var showFrame=true
    private static let frame=NSImage(contentsOf:assets.appendingPathComponent("PhoneFrame.png"))
    var body: some View {
        VStack(spacing:12) {
            GeometryReader { geo in
                let framed=showFrame && Self.frame != nil
                let layout=PhoneLayout(available:geo.size,framed:framed)
                ZStack {
                    ZStack {
                        Color.black
                        if let size=session.screenSize {
                            ScreenView(feed:session.feed).aspectRatio(size,contentMode:.fit)
                        }
                    }.frame(width:layout.display.width,height:layout.display.height)
                     .clipShape(RoundedRectangle(cornerRadius:layout.radius,style:.circular))
                     .contentShape(RoundedRectangle(cornerRadius:layout.radius,style:.circular))
                     .gesture(DragGesture(minimumDistance:0,coordinateSpace:.local)
                         .onChanged { value in
                             if started==nil {started=value.time}
                         }
                         .onEnded { value in
                             let t=value.time.timeIntervalSince(started ?? value.time)
                             started=nil
                             let begin=layout.normalized(value.startLocation)
                             let end=layout.normalized(value.location)
                             if hypot(value.translation.width,value.translation.height)<5 {
                                 session.tap(begin.x,begin.y)
                             } else if session.action != "preview" {
                                 session.swipe(from:begin,to:end,duration:t)
                             }
                         })
                     .offset(y:layout.offset)
                    if framed,let frame=Self.frame {
                        Image(nsImage:frame).resizable().interpolation(.high)
                            .frame(width:layout.body.width,height:layout.body.height).allowsHitTesting(false)
                    }
                }.shadow(color:.black.opacity(0.21),radius:9,y:5)
                 .frame(width:geo.size.width,height:geo.size.height)
                 .overlay(alignment:.trailing) {
                     SideKeys(session:session,settings:$settings)
                        .padding(.trailing,max(0,(geo.size.width-layout.body.width)/2-87))
                 }
            }
            HStack {
                Toggle("手机边框",isOn:$showFrame).toggleStyle(.checkbox)
                NetworkStatus(session:session,settings:$settings)
                Spacer()
                Text(session.feedback.isEmpty ? session.status:session.feedback).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                PackageButton(session:session)
                Button("停止"){session.stop()}
            }
        }.padding(18)
    }
}

struct ComputerDisplay: View {
    @ObservedObject var session:Session
    @Binding var settings:Bool
    let full:Bool
    private var panel:some View {
        GeometryReader { geo in
            let w=CGFloat(session.screenSize?.width ?? 1440)
            let h=CGFloat(session.screenSize?.height ?? 960)
            let scale=min(geo.size.width/w,geo.size.height/h)
            // Absorb mode rounding and small differences in the Mac safe area.
            let fill=full && abs(geo.size.width*h/(max(1,geo.size.height)*w)-1)<0.01
            ZStack {
                DesktopPanel(session:session)
                if session.waitingForDisplay {
                    VStack(spacing:14) {
                        ProgressView().controlSize(.regular)
                        Text(session.status).font(.callout)
                        Button("停止"){session.stop()}
                    }.environment(\.colorScheme,.dark).foregroundStyle(.white)
                }
            }
            .frame(width:fill ? geo.size.width : scale*w,height:fill ? geo.size.height : scale*h)
            .frame(maxWidth:.infinity,maxHeight:.infinity)
        }.background(.black)
    }
    var body:some View {
        VStack(spacing:0){
            panel
            if !full {
                HStack {
                    NetworkStatus(session:session,settings:$settings)
                    Text(session.status).font(.callout).lineLimit(2)
                    Spacer()
                    PackageButton(session:session)
                    Button("电源"){ session.send("power") }
                    Button("设置"){settings=true}
                    Button("停止"){session.stop()}
                }.padding(12)
            }
        }
    }
}
