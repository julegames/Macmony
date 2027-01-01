import SwiftUI
import Vision
import UniformTypeIdentifiers

/// Look up a string in the current system language. Keys are the Chinese
/// source strings; English and other translations live in App/l10n/*.lproj.
func L(_ key:String,_ args:CVarArg...)->String {
    let format=Bundle.main.localizedString(forKey:key,value:key,table:nil)
    return args.isEmpty ? format : String(format:format,locale:.current,arguments:args)
}

@main struct Macmony: App {
    var body: some Scene {
        Window("Macmony", id:"main") {
            Launcher().frame(minWidth:840,minHeight:620)
        }.defaultSize(width:1000,height:724).windowToolbarStyle(.unified)
    }
}
let home = FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("Macmony")
let assets = Bundle.main.resourceURL!

final class Session: ObservableObject {
    let device:String
    init(_ device:String){
        self.device=device
        let prefs=UserDefaults.standard
        quality=prefs.string(forKey:device+".quality") ?? "native"
        lite=prefs.object(forKey:device+".lite") as? Bool ?? true
        network=prefs.bool(forKey:device+".network")
        gpu=prefs.object(forKey:device+".gpu") as? Bool ?? true
        notch=prefs.object(forKey:device+".notch") as? Bool ?? true
        cpus=prefs.integer(forKey:device+".cpus")
        memory=prefs.integer(forKey:device+".memory")
        if ![2,4,6,8].contains(cpus){ cpus=Self.defaultCores(for:device) }
        if !Self.memoryChoices.contains(memory){ memory=Self.defaultMemory(for:device) }
    }
    // The desktop drops frames with two. Take at most half of the fast cores.
    static func defaultCores(for device:String)->Int {
        guard device=="pc" else {return 2}
        var fast:Int32=0,size=MemoryLayout<Int32>.size
        sysctlbyname("hw.perflevel0.physicalcpu",&fast,&size,nil,0)
        return fast>=12 ? 6 : fast>=8 ? 4 : 2
    }
    // Leave the Mac at least half of its memory.
    static let memoryChoices=[3072,4096,6144,8192,12288,16384].filter {
        $0<=4096 || UInt64($0)<<21<=ProcessInfo.processInfo.physicalMemory
    }
    // The desktop fills 4 GiB with three apps open.
    static func defaultMemory(for device:String)->Int { device=="pc" ? memoryChoices.last! : 4096 }
    @Published var quality="native"
    @Published var mouseAvailable=false
    // The shape HarmonyOS wants for the pointer, -1 for none. Unknown while it
    // draws the pointer itself.
    var guestCursor:Int? { didSet {if guestCursor != oldValue {cursorChanged?()}} }
    var cursorChanged:(()->Void)?
    // HarmonyOS's own images for its pointer, by shape.
    private(set) var guestCursors:[Int:NSCursor]=[:]
    private var sound:GuestSound?
    @Published var desktopReady=false
    @Published var lite=true
    @Published var network=false
    @Published var gpu=true
    @Published var notch=true
    // Whether this start has the size of the whole screen.
    private(set) var fillsNotch=false
    @Published private(set) var sessionNetwork=false
    @Published var cpus=2
    @Published var memory=4096
    @Published var controlsReady=false
    @Published var guestKeys=false
    @Published var feedback=""
    private var findingBack=false
    private var controlPipe:Pipe?
    var acceptsInput:Bool { controlsReady && (action != "preview" || guestKeys) }
    func saveSettings(_ cpu:Int,_ ram:Int,_ online:Bool,_ low:Bool,_ mode:String,_ accelerated:Bool,_ whole:Bool) {
        notch=whole
        UserDefaults.standard.set(whole,forKey:device+".notch")
        gpu=accelerated
        UserDefaults.standard.set(accelerated,forKey:device+".gpu")
        quality=mode
        UserDefaults.standard.set(mode,forKey:device+".quality")
        lite=low
        UserDefaults.standard.set(low,forKey:device+".lite")
        network=online
        UserDefaults.standard.set(online,forKey:device+".network")
        cpus=cpu; memory=ram
        UserDefaults.standard.set(cpu,forKey:device+".cpus")
        UserDefaults.standard.set(ram,forKey:device+".memory")
    }
    private func hint(_ text:String) {
        feedback=text
        DispatchQueue.main.asyncAfter(deadline:.now()+3) { if self.feedback==text { self.feedback="" } }
    }
    private var inputSent=false
    private var firstSetup=false
    private var retryAfterShutdown=false
    private var retryUsed=false
    func send(_ command:String) {
        guard acceptsInput, let pipe=controlPipe,process?.isRunning==true else {return}
        inputSent=true
        do { try pipe.fileHandleForWriting.write(contentsOf:Data((command+"\n").utf8)) }
        catch { hint(L("按键通道已断开")) }
    }
    func tap(_ x:CGFloat,_ y:CGFloat) {
        guard x>=0,y>=0,x<=1,y<=1 else {return}
        send("tap \(Int(x*32767)) \(Int(y*32767))")
    }
    func back() {
        guard action=="preview" else {send("back");return}
        // Recovery ignores KEY_BACK. Find its actual, labelled Return button.
        // Refuse to guess a location next to the wipe and shutdown controls.
        guard let image=screen,!findingBack else {return}
        findingBack=true
        feedback=L("正在查找返回按钮…")
        DispatchQueue.global(qos:.userInitiated).async {
            let request=VNRecognizeTextRequest()
            request.recognitionLanguages=["zh-Hans","en-US"]
            request.usesLanguageCorrection=false
            request.recognitionLevel = .accurate
            request.regionOfInterest=CGRect(x:0.1,y:0,width:0.8,height:0.35)
            let handler=VNImageRequestHandler(cgImage:image)
            try? handler.perform([request])
            let boxes=(request.results ?? []).filter { item in
                guard let match=item.topCandidates(1).first,match.confidence>=0.7 else {return false}
                return ["返回","back"].contains(match.string.lowercased().replacingOccurrences(of:" ",with:""))
            }
            DispatchQueue.main.async {
                self.findingBack=false
                guard self.screen === image,self.action=="preview",boxes.count==1,let box=boxes.first?.boundingBox else {
                    self.hint(L("当前页未识别到返回按钮"));return
                }
                self.feedback=""
                self.tap(box.midX,1-box.midY)
            }
        }
    }
    let feed=ScreenFeed()
    @Published private(set) var screenSize:CGSize?
    // Kept for finding the back button in recovery.
    private var screen:CGImage?
    private func show(_ picture:Any?,_ size:CGSize?) {
        feed.show(picture)
        if screenSize != size {screenSize=size}
    }
    @Published var displaying=false
    private var displayStarted:Date?
    private var waitingForFrame:Bool {
        guard let start=displayStarted,action != "preview" else {return false}
        return Date().timeIntervalSince(start)>55 && !hasPixels
    }
    private var hasPixels=false
    @Published var waitingForDisplay=false
    private var blackSince:TimeInterval?
    private func trackScreen(_ visible:Bool,task:Process) {
        guard pc,action != "preview" else {return}
        if visible {
            blackSince=nil
            if waitingForDisplay {waitingForDisplay=false}
        } else if blackSince==nil {
            let since=ProcessInfo.processInfo.systemUptime
            blackSince=since
            DispatchQueue.main.asyncAfter(deadline:.now()+3) {
                guard self.process === task,self.blackSince==since,!self.status.hasPrefix(L("已息屏")) else {return}
                self.waitingForDisplay=true
                if self.hasPixels {self.status=L("正在等待系统输出画面…")}
            }
        }
    }
    func swipe(from:CGPoint,to:CGPoint,duration:Double) {
        func coord(_ point:CGPoint)->String {
            let x=Int(min(1,max(0,point.x))*32767)
            let y=Int(min(1,max(0,point.y))*32767)
            return "\(x) \(y)"
        }
        send("drag \(coord(from)) \(coord(to)) \(Int(duration*1000))")
    }
    private func connectSound(_ path:String,task:Process) {
        guard sound==nil,path.hasPrefix("/tmp/macmony-"),path.hasSuffix("/snd"),!path.contains(".."),process===task else {return}
        sound=try? GuestSound(path:path)
    }
    private func keepCursor(_ shape:Int,_ path:String) {
        guard path.hasPrefix("/tmp/macmony-"),path.hasSuffix(".svg"),!path.contains(".."),
              let image=NSImage(contentsOfFile:path) else {return}
        // Some of the files give another size, all are drawn on 40 by 40.
        image.size=NSSize(width:40,height:40)
        let tip:NSPoint
        switch shape {
        case 0,14,15,20: tip = .zero
        case 19: tip=NSPoint(x:5.5,y:0)
        default: tip=NSPoint(x:20,y:20)
        }
        guestCursors[shape]=NSCursor(image:image,hotSpot:tip)
        if shape==guestCursor {cursorChanged?()}
    }
    private func connectDisplay(_ path:String, task:Process) {
        guard !displaying, path.hasPrefix("/tmp/macmony-"), path.hasSuffix("/display.sock") || path.hasSuffix("/frames"),
              !path.contains("..") else {return}
        displaying=true
        displayStarted=Date()
        hasPixels=false
        waitingForDisplay=pc && action != "preview"
        blackSince=nil
        DispatchQueue.main.asyncAfter(deadline:.now()+56) {
            if self.process === task && self.waitingForFrame {
                self.status=L("正在等待 HarmonyOS 图形服务…")
            }
        }
        status=L("等待虚拟机画面…")
        let normal=action != "preview"
        DispatchQueue.global(qos:.userInitiated).async {
            do {
                // Only one frame may wait on the UI. QEMU coalesces dirty regions
                // until the next incremental request, including the final frame.
                let available=DispatchSemaphore(value:1)
                func deliver(_ picture:Any,_ size:CGSize,_ visible:Bool) {
                    available.wait()
                    DispatchQueue.main.async {
                        defer {available.signal()}
                        guard self.process === task else {return}
                        if !self.hasPixels && visible {
                            self.hasPixels=true
                            if self.action != "preview" {self.status=L("已收到系统画面")}
                        }
                        self.trackScreen(visible,task:task)
                        self.show(picture,size)
                    }
                }
                if path.hasSuffix("/frames") {
                    try SharedDisplay(path:path).receive { deliver($0,CGSize(width:$0.width,height:$0.height),$1) }
                } else {
                    try LocalDisplay(path:path,harmonyScanout:normal).receive { image,visible in
                        if !normal {DispatchQueue.main.async {self.screen=image}}
                        deliver(image,CGSize(width:image.width,height:image.height),visible)
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    if self.process === task && task.isRunning {self.status=L("显示连接已中断")}
                }
            }
        }
    }
    @Published var rate:Double = -1
    var speedLabel:String {
        if rate<0 { return L("测速中…") }
        if rate==0 { return L("0 KB/s · 等待数据") }
        let speed=rate>=1e6 ? String(format:"%.2f MB/s",rate/1e6) : String(format:"%.0f KB/s",rate/1000)
        let seconds=Int((Double(size)*(1-(progress ?? 0))/rate).rounded(.up))
        let eta=seconds>=3600 ? L("%d 小时 %d 分钟",seconds/3600,seconds%3600/60) : (seconds>=60 ? L("%d 分钟",seconds/60) : L("%d 秒",seconds))
        return speed+L("   ·   约剩 ")+eta
    }
    @Published var log = ""
    @Published var action = ""
    @Published var status = ""
    @Published var progress: Double?
    var process: Process?
    @Published private(set) var backgroundDownload=false
    private var samples=[(time:TimeInterval,bytes:Double)]()
    private var installingSince:TimeInterval?
    var running:Bool { !action.isEmpty || backgroundDownload }
    // Show transfers owned by another worker without opening a second writer.
    func refreshTransfer() {
        guard action.isEmpty else {return}
        let now=ProcessInfo.processInfo.systemUptime
        let fd=open(base.appendingPathComponent("downloads/.lock").path,O_RDONLY)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let locked=flock(fd,LOCK_SH|LOCK_NB) != 0 && errno==EWOULDBLOCK
        if !locked {
            guard backgroundDownload else {return}
            if cached && !installed {
                if installingSince==nil {installingSince=now}
                if now-(installingSince ?? now)<180 {
                    if progress != nil {progress=nil;status=L("正在等待后台安装完成…")}
                    return
                }
            }
            installingSince=nil
            backgroundDownload=false
            samples.removeAll()
            progress=nil
            rate = -1
            status=installed ? L("安装完成") : (cached ? L("已下载") : L("下载已暂停"))
            return
        }
        if !backgroundDownload {backgroundDownload=true}
        let fraction=partial
        let bytes=fraction*Double(size)
        if let last=samples.last,bytes<last.bytes {samples.removeAll()}
        samples.append((now,bytes))
        while samples.count>1,now-samples[1].time>=60 { samples.removeFirst() }
        if let first=samples.first,now>first.time,bytes>first.bytes || now-first.time>=60 {
            rate=(bytes-first.bytes)/(now-first.time)
        }
        progress=fraction
        status=String(format:L("后台下载  %.2f / %.2f GB"),bytes/1e9,Double(size)/1e9)
    }
    var pc:Bool { device == "pc" }
    var base:URL { home.appendingPathComponent("devices/\(device)") }
    var model:String { pc ? "MateBook Pro" : "Pura 70 Pro+" }
    var size:Int64 { pc ? 11960779168 : 7050120690 }
    var ready:Bool { exists("recovery/bin/sh") }
    var installed:Bool { exists("installed") }
    var kernel:Bool { FileManager.default.fileExists(atPath:home.appendingPathComponent("kernel/Image").path) }
    var hasImage:Bool { exists(pc ? "updater_ramdisk_a.img":"updater_ramdisk.img") }
    var cached:Bool { exists("downloads/\(size).zip") }
    var partial:Double {
        let url=base.appendingPathComponent("downloads/\(size).partial")
        let bytes = (try? url.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0
        return Double(bytes)/Double(size)
    }
    func exists(_ name:String)->Bool { FileManager.default.fileExists(atPath:base.appendingPathComponent(name).path) }
    func start(_ mode:String, command:String="", zip:URL?=nil, retry:Bool=false) {
        guard !running else { return }
        firstSetup=false;inputSent=false;retryUsed=retry;retryAfterShutdown=false
        let task = Process()
        task.executableURL = assets.appendingPathComponent("worker/worker")
        task.currentDirectoryURL = home
        var args = [mode,device]
        if mode=="run" {
            args += [assets.appendingPathComponent("msh").path,command]
            log += "$ " + command + "\n"
        } else {
            log = ""
            if mode != "prepare" { args.append(assets.path) }
            if let zip { args.append(zip.path) }
        }
        task.arguments = args
        rate = -1
        progress = nil
        status = mode == "install" ? L("正在准备安装…") : L("正在执行…")
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        var environment=ProcessInfo.processInfo.environment
        environment["MACMONY_CPUS"]=String(cpus)
        environment["MACMONY_RAM"]=String(memory)
        mouseAvailable=false;desktopReady=false;guestCursor=nil;guestCursors=[:]
        environment["MACMONY_QUALITY"]=quality
        sessionNetwork = network && ["install","boot"].contains(mode)
        environment["MACMONY_LITE"]=lite && !pc ? "1":"0"
        environment["MACMONY_GPU"]=gpu ? "1":"0"
        environment["MACMONY_HZ"]=String(((NSApp.mainWindow ?? NSApp.keyWindow)?.screen ?? NSScreen.main)?.maximumFramesPerSecond ?? 60)
        environment["MACMONY_NETWORK"]=sessionNetwork ? "1":"0"
        if pc, let screen = (NSApp.mainWindow ?? NSApp.keyWindow)?.screen ?? NSScreen.main {
            let size=screen.frame.size
            fillsNotch=notch && FullDisplay.fits(screen)
            let usableHeight=size.height-(fillsNotch ? 0:screen.safeAreaInsets.top)
            environment["MACMONY_DESKTOP"]="\(Int(size.width))x\(Int(usableHeight))@\(Int(screen.backingScaleFactor))"
        }
        task.environment=environment
        controlsReady=false; guestKeys=false; feedback=""
        let input=Pipe()
        task.standardInput=input
        controlPipe=input
        do {
            try FileManager.default.createDirectory(at:home,withIntermediateDirectories:true)
            try task.run()
        } catch { status = error.localizedDescription; return }
        process = task
        action = mode
        DispatchQueue.global().async {
            let reader = pipe.fileHandleForReading
            var buffer = Data()
            while true {
                let data = reader.availableData
                buffer.append(data)
                let end:Data.Index
                if data.isEmpty || buffer.count>65536 { end=buffer.endIndex }
                else if let newline=buffer.lastIndex(of:10){ end=buffer.index(after:newline) }
                else { continue }
                let chunk = String(decoding:buffer[..<end],as:UTF8.self)
                buffer.removeSubrange(..<end)
                DispatchQueue.main.async {
                    self.log = String((self.log+chunk).suffix(48000))
                    for line in chunk.split(separator:"\n") {
                        let parts = line.split(separator:" ")
                        if parts.first=="@download", parts.count>=3, let n=Double(parts[1]),let total=Double(parts[2]) {
                            self.progress=n/total
                            self.rate = parts.count>3 ? Double(parts[3]) ?? -1 : -1
                            self.status=String(format:L("正在下载   %.2f / %.2f GB"),n/1e9,total/1e9)
                        } else if line.hasPrefix("@frames ") {
                            self.connectDisplay(String(line.dropFirst(8)),task:task)
                        } else if line.hasPrefix("@screen ") {
                            self.connectDisplay(String(line.dropFirst(8)),task:task)
                        } else if line.hasPrefix("@sound ") {
                            self.connectSound(String(line.dropFirst(7)),task:task)
                        } else if line.hasPrefix("@shape "), parts.count==3, let shape=Int(parts[1]) {
                            self.keepCursor(shape,String(parts[2]))
                        } else if line.hasPrefix("@guest ") {
                            let phase = String(line.dropFirst(7))
                            if phase=="pointer ready" {self.mouseAvailable=true}
                            if phase.hasPrefix("cursor ") {self.guestCursor=Int(phase.dropFirst(7))}
                            if phase=="state preparing" {self.status=L("正在挂载华为固件…")}
                            if phase=="state starting" {self.status=L("正在启动 HarmonyOS…")}
                            if phase=="state running" {
                                self.desktopReady=true
                                self.status="HarmonyOS · "+self.model
                                // A fresh PC installation can leave the display black after
                                // bootanimation exits. Retry only an untouched first boot.
                                if self.pc && self.firstSetup && !self.retryUsed {
                                    DispatchQueue.main.asyncAfter(deadline:.now()+40) {
                                        guard self.process === task,task.isRunning,self.controlsReady,
                                              self.waitingForDisplay,!self.inputSent,
                                              let since=self.blackSince,
                                              ProcessInfo.processInfo.systemUptime-since>30 else {return}
                                        self.stop()
                                        self.retryAfterShutdown=true
                                        self.status=L("首次开机未出画面，正在重启电脑…")
                                    }
                                }
                            }
                            if phase=="asleep 1" {self.waitingForDisplay=false; self.status=L("已息屏 · 按电源键唤醒")}
                            if phase=="reveal" {self.status=L("首次设置还未显示，正在等待系统响应…")}
                            if phase=="stalled" {self.status=L("启动时间较长，可停止后重试或调整处理器核心数")}
                            if phase=="asleep 0" && self.status.hasPrefix(L("已息屏")) {self.status="HarmonyOS · "+self.model}
                            if phase=="state stopping" {self.status=L("正在关闭系统…")}
                            if phase.hasPrefix("error ") {self.status=String(phase.dropFirst(6))}
                            if phase.hasPrefix("again ") {self.status=L("系统正在重试，请查看日志")}
                            if parts.count==4 && parts[1]=="apps" {
                                if parts[2]=="0" { self.firstSetup=true }
                                self.status=L("正在准备系统应用 · 已安装 %d 个",Int(parts[2]) ?? 0)
                            }
                        } else if line=="@controls ready" {
                            self.controlsReady=true
                        } else if line.hasPrefix("@controls error") {
                            self.controlsReady=false
                            self.hint(L("按键通道不可用"))
                        } else if line.hasPrefix("@inputError") {
                            self.hint(String(line.dropFirst(12)))
                        } else if line.contains("Macmony: keyboard connected") {
                            self.guestKeys=true
                            self.status=L("系统恢复 · 音量键选择，电源键确认")
                        } else if line.contains("Macmony: live display connected") {
                            self.status=L("正在连接虚拟键盘…")
                        } else if line.contains("Macmony: no Virtio keyboard") {
                            self.status=L("未找到虚拟键盘，请检查内核的 Virtio Input 支持")
                        } else if line.contains("SAMGR: insert SA:") && self.action != "preview" {
                            if !self.waitingForFrame && !self.hasPixels {self.status=L("鸿蒙服务注册中，等待图形输出")}
                        } else if line.contains("ProcessCriticalProcessFault") {
                            self.status=L("关键服务退出，请查看运行日志")
                        } else if line.contains("Macmony: entering /bin/init") {
                            self.status=L("正在执行系统 init…")
                        } else if line.hasPrefix("正在") {
                            self.status=String(line)
                            self.progress=nil
                        }
                    }
                }
                if data.isEmpty { break }
            }
            task.waitUntilExit()
            DispatchQueue.main.async {
                if task.terminationReason == .uncaughtSignal { self.status = L("已停止") }
                else if task.terminationStatus == 75 { self.status = L("init 已退出，未收到系统画面") }
                else if task.terminationStatus != 0 {
                    self.status = String(self.log.split(separator:"\n").last.map(String.init) ?? L("操作失败"))
                } else { self.status = mode == "prepare" ? L("恢复环境已就绪") : (mode=="run" ? L("执行完成"):L("虚拟机已停止")) }
                self.controlPipe=nil
                self.controlsReady=false
                self.guestKeys=false
                self.displaying=false
                self.screen=nil
                self.sound?.close()
                self.sound=nil
                self.show(nil,nil)
                self.process=nil
                self.action=""
                self.progress=nil
                if self.retryAfterShutdown && task.terminationStatus==0 {
                    self.start("boot",retry:true)
                }
            }
        }
    }
    func stop(){
        retryAfterShutdown=false
        guard let task=process,task.isRunning else {return}
        if displaying {
            controlsReady=false
            status=L("正在关闭系统…")
        }
        task.terminate()
    }
}

struct Hardware: View {
    let pc: Bool
    var body: some View {
        // The supplied square MateBook export contains transparent margins.
        // Preserve both originals, adjusting only layout and optical alignment.
        Group {
            if let photo = NSImage(contentsOf: assets.appendingPathComponent(pc ? "MateBook.png" : "Pura70.png")) {
                Image(nsImage:photo)
                    .resizable().interpolation(.high).scaledToFit()
                    .frame(height:pc ? 406:202)
                    .offset(y:pc ? 1:0)
                    .shadow(color:.black.opacity(0.14),radius:8,y:6)
            } else {
                Image(systemName:pc ? "laptopcomputer" : "iphone")
                    .font(.system(size:100,weight:.ultraLight)).foregroundStyle(.secondary)
            }
        }
        .frame(height:220)
        .allowsHitTesting(false)
        .accessibilityLabel(pc ? "MateBook Pro" : "Pura 70 Pro+")
    }
}

struct Launcher: View {
    @StateObject private var phone=Session("phone")
    @StateObject private var laptop=Session("pc")
    @AppStorage("selectedModel") private var selected="pc"
    var s:Session { selected=="pc" ? laptop : phone }
    func row(_ session:Session)->some View {
        HStack {
            Label(session.model,systemImage:session.pc ? "laptopcomputer":"iphone")
            Spacer()
            if let fraction=session.progress {
                Text(String(format:"%.0f%%",fraction*100)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            } else if session.displaying {
                Image(systemName:"circle.fill").font(.system(size:7)).foregroundStyle(.green).accessibilityLabel("运行中")
            } else if session.running {
                ProgressView().controlSize(.small)
            }
        }.tag(session.device)
    }
    @State var keys=false
    @State var settings=false
    @State var events=""
    @State var shell=false
    @State var logs=false
    @State var full=false
    @State private var savedToolbar:NSToolbar?
    @State private var originalBackground:NSColor?
    @State private var originalTitle:NSWindow.TitleVisibility = .visible
    @State private var transparentTitle=false
    @State private var originallyFullSize=false
    private func chromeFree(_ enabled:Bool) {
        guard let w=window else {return}
        if enabled {
            if originalBackground==nil {
                savedToolbar=w.toolbar
                originalBackground=w.backgroundColor
                originalTitle=w.titleVisibility
                transparentTitle=w.titlebarAppearsTransparent
                originallyFullSize=w.styleMask.contains(.fullSizeContentView)
            }
            w.backgroundColor = .black
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent=true
            w.styleMask.insert(.fullSizeContentView)
            w.toolbar=nil
        } else if let color=originalBackground {
            w.backgroundColor=color
            w.titleVisibility=originalTitle
            w.titlebarAppearsTransparent=transparentTitle
            if !originallyFullSize { w.styleMask.remove(.fullSizeContentView) }
            if w.toolbar==nil {w.toolbar=savedToolbar}
            savedToolbar=nil
            originalBackground=nil
        }
    }
    @State private var autoFull=false
    @State private var entering=false
    @State private var savedColumns:NavigationSplitViewVisibility = .all
    @State private var window:NSWindow?
    private var showingPC:Bool { s.pc && laptop.displaying }
    @State private var whole:FullDisplay?
    private func cover() {
        guard whole==nil,let window,let screen=window.screen else {return}
        let display=FullDisplay(on:screen,ComputerDisplay(session:laptop,settings:$settings,full:true)) {uncover()}
        whole=display
        display.open()
        window.orderOut(nil)
    }
    private func uncover() {
        guard let display=whole else {return}
        whole=nil
        window?.makeKeyAndOrderFront(nil)
        display.finish()
    }
    private func toggleFull() {
        if showingPC,laptop.fillsNotch,!full {cover()} else {window?.toggleFullScreen(nil)}
    }
    private func updateDesktop() {
        guard let window,window.attachedSheet==nil,!entering else {return}
        if !showingPC {
            uncover()
            if !window.styleMask.contains(.fullScreen) {autoFull=false}
        } else if laptop.fillsNotch {
            if !autoFull && !window.styleMask.contains(.fullScreen) {
                autoFull=true
                cover()
            }
            return
        }
        if showingPC && !window.styleMask.contains(.fullScreen) && !autoFull {
            savedColumns=columns
            entering=true
            autoFull=true
            window.toggleFullScreen(nil)
        } else if !showingPC && autoFull && window.styleMask.contains(.fullScreen) {
            window.toggleFullScreen(nil)
        }
    }
    @State var input=""
    @State var confirm=false
    @State var columns:NavigationSplitViewVisibility = .all
    @FocusState var typing:Bool
    var body: some View {
        ZStack {
            if full && showingPC {
                ComputerDisplay(session:laptop,settings:$settings,full:true)
                    .background(Color.black)
                    .ignoresSafeArea()
            } else {
                navigation
            }
        }
        .onChange(of:full && showingPC) { immersive in
            DispatchQueue.main.async { chromeFree(full && showingPC) }
        }
        .toolbar(full && showingPC ? .hidden : .automatic, for: .windowToolbar)
        .onAppear {
            if selected != "pc" && selected != "phone" {selected="phone"}
            phone.refreshTransfer()
            laptop.refreshTransfer()
        }
        .onReceive(Timer.publish(every:3,on:.main,in:.common).autoconnect()) { _ in
            phone.refreshTransfer()
            laptop.refreshTransfer()
        }
        .sheet(isPresented:$settings){VMSettings(session:s)}
        .sheet(isPresented:$keys) {
            VStack(spacing:18) {
                Image(systemName:"keyboard").font(.system(size:42)).foregroundStyle(.secondary)
                Text("键盘映射测试").font(.title2.bold())
                Text("按键以预览 EV_KEY 键码。系统保留快捷键可能无法捕获。").foregroundStyle(.secondary)
                Text(events).font(.body.monospaced()).frame(width:410,height:86).background(.quaternary,in:RoundedRectangle(cornerRadius:10))
                    .overlay(KeyProbe { line in events = ([line]+events.components(separatedBy:"\n")).prefix(4).joined(separator:"\n") })
                Button("完成"){ keys=false }.keyboardShortcut(.cancelAction)
            }.padding(28)
        }
        .sheet(isPresented:$logs) {
            VStack(alignment:.leading) {
                HStack { Text("运行日志").font(.title2.bold());Spacer();Button("完成"){logs=false}.keyboardShortcut(.cancelAction) }
                console(s.log.isEmpty ? L("暂无日志") : s.log)
            }.frame(width:640,height:390).padding(20)
        }
        .alert("下载并安装 HarmonyOS？",isPresented:$confirm) {
            Button("取消",role:.cancel){}
            Button("继续"){ s.start("install") }
        } message:{
            Text(L("将从华为服务器下载完整更新包，校验分区后尝试启动。请预留 %d GB。首次启动还需约 81 MB 的 iDroidmony 运行组件。",s.pc ? 34:19))
        }
        .background(LauncherWindow { w in
            if window !== w {
                window=w
                full=w.styleMask.contains(.fullScreen)
                updateDesktop()
            }
        })
        .onChange(of:showingPC) { _ in updateDesktop() }
        .onReceive(NotificationCenter.default.publisher(for:NSWindow.didEndSheetNotification)) { note in
            guard note.object as? NSWindow === window,showingPC,!full else {return}
            DispatchQueue.main.async {updateDesktop()}
        }
        .onReceive(NotificationCenter.default.publisher(for:NSWindow.didEnterFullScreenNotification)){ note in
            guard note.object as? NSWindow === window else {return}
            full=true;entering=false;columns = .detailOnly
            if !showingPC && autoFull { DispatchQueue.main.async {updateDesktop()} }
        }
        .onReceive(NotificationCenter.default.publisher(for:NSWindow.willExitFullScreenNotification)){ note in
            if note.object as? NSWindow === window {chromeFree(false)}
        }
        .onReceive(NotificationCenter.default.publisher(for:NSWindow.didExitFullScreenNotification)){ note in
            guard note.object as? NSWindow === window else {return}
            full=false;entering=false
            columns=autoFull ? savedColumns : .all
            autoFull=false
        }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)){ _ in phone.stop();laptop.stop() }
    }
    private var navigation:some View {
        NavigationSplitView(columnVisibility:$columns) {
            List(selection:Binding<String?>(get:{s.device},set:{ value in
                if let d=value, d != s.device {
                    selected=d; shell=false;logs=false;input=""
                }
            })) {
                Section("HarmonyOS 7") {
                    row(laptop)
                    row(phone)
                }

            }.listStyle(.sidebar).navigationTitle("Macmony")
            .navigationSplitViewColumnWidth(min:180,ideal:205,max:250)
            .safeAreaInset(edge:.bottom) {
                Button {
                    try? FileManager.default.createDirectory(at:home,withIntermediateDirectories:true)
                    NSWorkspace.shared.open(home)
                } label:{Label("设备文件",systemImage:"folder").frame(maxWidth:.infinity,alignment:.leading)}
                .buttonStyle(.plain).foregroundStyle(.secondary).padding()
            }
        } detail:{
            Group {
                if s.displaying && s.pc && whole != nil {Color.black}
                else if s.displaying && s.pc {ComputerDisplay(session:s,settings:$settings,full:full)}
                else if s.displaying {PhoneDisplay(session:s,settings:$settings)}
                else if shell { terminal }
                else { dashboard }
            }.navigationTitle(s.model)
            .toolbar {
                if !s.displaying {
                    Button {settings=true} label:{Image(systemName:"gearshape")}.help("虚拟机设置")
                }
                if s.pc && !s.displaying {
                    Button { events=""; keys=true } label:{ Image(systemName:"keyboard") }.help("键盘映射测试")
                }
                Button { logs=true } label:{Image(systemName:"text.alignleft")}.help("查看日志")
                Button {toggleFull()} label:{
                    Image(systemName:full ? "arrow.down.right.and.arrow.up.left":"arrow.up.left.and.arrow.down.right")
                }.help("切换全屏")
            }
        }
    }
    var dashboard:some View {
        ScrollView {
            VStack(spacing:12) {
                Hardware(pc:s.pc)
                Text(s.model).font(.system(size:27,weight:.semibold))
                Text(s.pc ? "HarmonyOS 7.0.0.105   ·   HAD-W24" : "HarmonyOS 7.0.0.107   ·   HBN-AL10").foregroundStyle(.secondary)
                VStack(spacing:0) {
                    HStack(spacing:12) {
                        Image(systemName:"internaldrive").font(.title2).foregroundStyle(.blue).frame(width:30)
                        VStack(alignment:.leading,spacing:5) {
                            Text("系统固件").font(.headline)
                            Text(s.installed ? L("已安装") : (s.cached ? L("已下载，待安装") : L("华为更新服务器  ·  ")+(s.pc ? "11.96 GB":"7.05 GB"))).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !s.running {
                            if s.installed { Button("启动 HarmonyOS"){s.start("boot")}.buttonStyle(.borderedProminent) }
                            else {
                                Button(s.cached ? L("安装并尝试启动") : (s.partial>0 ? L("继续下载"):L("下载并安装"))){confirm=true}.buttonStyle(.borderedProminent)
                                Menu {
                                    Button("从本地 ZIP 安装并尝试启动…"){
                                        let p=NSOpenPanel();p.allowedContentTypes=[.zip]
                                        if p.runModal() == .OK, let url=p.url {s.start("install",zip:url)}
                                    }
                                } label:{ Image(systemName:"ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
                            }
                        }
                    }.padding(16)
                    if s.running || !s.status.isEmpty || (!s.cached && s.partial>0) {
                        VStack(alignment:.leading,spacing:8) {
                            if let progress=s.progress {
                                ProgressView(value:progress)
                                HStack {
                                    Text(s.speedLabel)
                                    Spacer()
                                    Text(String(format:"%.1f%%",progress*100))
                                }.monospacedDigit().foregroundStyle(.secondary).font(.callout)
                            }
                            else if !s.running && !s.cached && s.partial>0 { ProgressView(value:s.partial) }
                            HStack {
                                if s.running && s.progress==nil { ProgressView().controlSize(.small) }
                                Text(s.status.isEmpty ? String(format:L("已下载 %.1f%%"),s.partial*100):s.status).font(.callout).lineLimit(3)
                                Spacer()
                                if s.running && !s.backgroundDownload { Button(s.progress==nil ? L("停止"):L("暂停")){s.stop()} }
                                else if !s.log.isEmpty { Button("查看日志"){logs=true}.buttonStyle(.link) }
                            }
                        }.padding([.horizontal,.bottom],16)
                    }
                    Divider().padding(.leading,56)
                    HStack(spacing:12) {
                        Image(systemName:"terminal").font(.title2).foregroundStyle(.secondary).frame(width:30)
                        VStack(alignment:.leading,spacing:5) {
                            Text("恢复工具").font(.headline)
                            Text(s.ready ? L("原版 Shell 已就绪") : L("仅提取恢复环境")).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if s.ready {
                            if s.hasImage {
                                Button("启动系统恢复"){s.start("preview")}.disabled(!s.kernel)
                            } else {
                                Button("测试 init"){s.start("probe")}
                            }
                            Button("打开 Shell"){shell=true;s.start("run",command:"echo 'HarmonyOS · \(s.model)'");typing=true}
                        } else { Button("在线准备"){s.start("prepare")} }
                    }.disabled(s.running).padding(16)
                }.background(Color(nsColor:.controlBackgroundColor),in:RoundedRectangle(cornerRadius:13))
                .overlay(RoundedRectangle(cornerRadius:13).stroke(.quaternary))
                .padding(.top,12)
                if !s.kernel {
                    Text("只有「启动系统恢复」需要单独提供内核和 dtc。正常启动只需安装 QEMU。").foregroundStyle(.secondary)
                }
                Label(s.network ? L("虚拟机允许联网") : L("虚拟机处于离线模式，可在设置中开启网络"),systemImage:s.network ? "network":"wifi.slash")
                    .font(.callout).foregroundStyle(.secondary).frame(maxWidth:.infinity,alignment:.leading)
                Label("原版固件 · 使用 iDroidmony 兼容组件。首次开机需要准备系统应用。",systemImage:"info.circle")
                    .font(.callout).foregroundStyle(.secondary).frame(maxWidth:.infinity,alignment:.leading)
            }.frame(maxWidth:630).padding(32).frame(maxWidth:.infinity)
        }.background(Color(nsColor:.windowBackgroundColor))
    }
    func console(_ text:String)->some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(text).font(.body.monospaced()).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading).padding()
                Color.clear.frame(height:1).id("end")
            }.background(Color(nsColor:.textBackgroundColor),in:RoundedRectangle(cornerRadius:10))
            .onChange(of:s.log){ _ in proxy.scrollTo("end") }
        }
    }
    var terminal:some View {
        VStack {
            HStack {
                Button("返回设备"){shell=false;s.status=""}.disabled(s.running)
                Spacer()
                Text(s.status).foregroundStyle(.secondary)
                if s.running {Button("停止"){s.stop()}}
            }
            console(s.log.components(separatedBy:"\n").filter{ !$0.hasPrefix("msh: /lib/ld-musl") && !$0.hasPrefix("HiLogAdapter_init:") }.joined(separator:"\n"))
            TextField("输入单条命令，每次执行会新建进程",text:$input).focused($typing).textFieldStyle(.roundedBorder).controlSize(.large)
                .onSubmit { if !input.isEmpty && !s.running {s.start("run",command:input);input=""} }
        }.padding()
    }
}

private struct LauncherWindow:NSViewRepresentable {
    let found:(NSWindow)->Void
    func makeNSView(context:Context)->NSView {NSView()}
    func updateNSView(_ view:NSView,context:Context) {
        DispatchQueue.main.async {if let window=view.window {found(window)}}
    }
}
