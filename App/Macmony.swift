import SwiftUI
import Vision
import UniformTypeIdentifiers
import os

/// Holds worker log output outside Session's @Published properties so live
/// display sessions never trigger SwiftUI view invalidations on stdout traffic.
final class LogStore: ObservableObject {
    @Published private(set) var text = ""

    private struct State {
        var raw = ""
        var observers = 0
        var flushScheduled = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private static let maxBytes = 48_000

    var isEmpty: Bool {
        state.withLock { $0.raw.isEmpty }
    }

    func snapshot() -> String {
        state.withLock { $0.raw }
    }

    func lastLine() -> String? {
        let current = state.withLock { $0.raw }
        return current.split(separator: "\n").last.map(String.init)
    }

    func reset(_ initial: String = "") {
        let notify: Bool = state.withLock { s in
            s.raw = initial
            s.flushScheduled = false
            return s.observers > 0
        }
        if notify {
            DispatchQueue.main.async { self.text = initial }
        } else {
            DispatchQueue.main.async {
                if !self.text.isEmpty { self.text = "" }
            }
        }
    }

    func append(_ chunk: String) {
        guard !chunk.isEmpty else { return }
        let scheduleFlush: Bool = state.withLock { s in
            s.raw.append(chunk)
            if s.raw.utf8.count > Self.maxBytes {
                let utf8 = s.raw.utf8
                var start = utf8.index(utf8.endIndex, offsetBy: -Self.maxBytes)
                while start < utf8.endIndex && (utf8[start] & 0xC0) == 0x80 {
                    start = utf8.index(after: start)
                }
                s.raw = String(decoding: utf8[start...], as: UTF8.self)
            }
            if s.observers > 0 && !s.flushScheduled {
                s.flushScheduled = true
                return true
            }
            return false
        }
        if scheduleFlush {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self else { return }
                let latest: String? = self.state.withLock { s in
                    s.flushScheduled = false
                    return s.observers > 0 ? s.raw : nil
                }
                if let latest { self.text = latest }
            }
        }
    }

    func beginObserving() {
        let current = state.withLock { s -> String in
            s.observers += 1
            return s.raw
        }
        text = current
    }

    func endObserving() {
        state.withLock { s in
            s.observers = max(0, s.observers - 1)
        }
    }
}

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
        .commands {PackageCommands()}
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
    var guestCursor:Int? { didSet {if guestCursor != oldValue {notifyCursorChanged()}} }
    var cursorChanged:(()->Void)?
    var fullScreenCursorChanged:(()->Void)?
    func notifyCursorChanged() {
        fullScreenCursorChanged?()
        cursorChanged?()
    }
    // HarmonyOS's own images for its pointer, by shape.
    private(set) var guestCursors:[Int:NSCursor]=[:]
    private var sound:GuestSound?
    private var brightness:Brightness?
    private var volume:Volume?
    private(set) var clipboard:MacClipboard?
    private var sharedDisplay:SharedDisplay?
    private var activityToken:NSObjectProtocol?
    lazy var inputChannel:InputChannel = InputChannel { [weak self] command in
        self?.send(command)
    }
    @Published var desktopReady=false
    // Where the virtual machine takes packages to install.
    @Published private(set) var packages:String?
    @Published var lite=true
    @Published var network=false
    @Published var gpu=true
    @Published var notch=true
    // Whether this start has the size of the whole screen.
    private(set) var fillsNotch=false
    @Published private(set) var sessionNetwork=false
    @Published var cpus=2
    @Published var memory=4096
    @Published var controlsReady=false { didSet { syncPipeAccess() } }
    @Published var guestKeys=false { didSet { syncPipeAccess() } }
    @Published var feedback=""
    private var findingBack=false
    private var controlPipe:Pipe? { didSet { syncPipeAccess() } }
    private let pipeQueue = DispatchQueue(label: "org.macmony.controlpipe", qos: .userInteractive)
    private struct PipeState {
        var pipe: Pipe?
        var active = false
        var activeTask: Process?
    }
    private let pipeState = OSAllocatedUnfairLock(initialState: PipeState())
    private let inputSentState = OSAllocatedUnfairLock(initialState: false)
    private func syncPipeAccess() {
        let ready = acceptsInput && process?.isRunning == true
        let pipe = controlPipe
        pipeState.withLock { s in
            s.pipe = pipe
            s.active = ready
        }
    }
    private func beginVMActivity() {
        endVMActivity()
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical],
            reason: "Macmony VM active"
        )
    }
    private func endVMActivity() {
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
    }
    deinit {
        sharedDisplay?.stop()
        inputChannel.disconnect()
        endVMActivity()
    }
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
    private var inputSent:Bool {
        get { inputSentState.withLock { $0 } }
        set { inputSentState.withLock { $0 = newValue } }
    }
    private var firstSetup=false
    private var retryAfterShutdown=false
    private var retryUsed=false
    func send(_ command:String,byUser:Bool=true) {
        let pipe: Pipe? = pipeState.withLock { s in s.active ? s.pipe : nil }
        guard let pipe else { return }
        if byUser { inputSent = true }
        let payload = Data((command + "\n").utf8)
        pipeQueue.async { [weak self] in
            do { try pipe.fileHandleForWriting.write(contentsOf: payload) }
            catch {
                DispatchQueue.main.async { self?.hint(L("按键通道已断开")) }
            }
        }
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
    private func connectInput(_ path:String,task:Process) {
        guard path.hasPrefix("/tmp/macmony-"),path.hasSuffix("/inp"),!path.contains(".."),
              pipeState.withLock({ $0.activeTask === task }) else {return}
        inputChannel.connect(socketPath:path)
    }
    private func connectPackages(_ path:String,task:Process) {
        guard path.hasPrefix("/tmp/macmony-"),path.hasSuffix("/hap"),!path.contains(".."),process===task else {return}
        packages=path
        Packages.shared.connect(self)
    }
    @MainActor private func volumeChanged(_ now:Volume.Setting) {
        if volume==nil {
            volume=Volume(send:{[weak self] in self?.send("volume \($0.level) \($0.muted ? 1 : 0)",byUser:false)},
                          gain:{[weak self] in self?.sound?.loudness($0)})
        }
        volume?.changed(now)
    }
    private func connectClipboard(_ path:String,task:Process) {
        guard path.hasPrefix("/tmp/macmony-"),path.hasSuffix("/clip"),!path.contains(".."),process===task else {return}
        clipboard=MacClipboard(path:path)
    }
    /// Before something is pasted in HarmonyOS: gives it what was copied on the Mac.
    func offerClipboard(_ done:@escaping ()->Void) {
        guard let clipboard else {return done()}
        clipboard.offer {[weak self] sent in
            if !sent {self?.hint(L("未能将 Mac 剪贴板中的文字传入 HarmonyOS"))}
            done()
        }
    }
    private func keepCursor(_ shape:Int,_ path:String) {
        guard path.hasPrefix("/tmp/macmony-"),path.hasSuffix(".svg"),!path.contains(".."),
              let image=NSImage(contentsOfFile:path) else {return}
        // Some of the files give another size, all are drawn on 40 by 40.
        // The arrow is a little smaller than HarmonyOS's own, alone and with a badge.
        let arrow=[0,14,15,20].contains(shape),side:CGFloat=arrow ? 38 : 40
        image.size=NSSize(width:side,height:side)
        let tip:NSPoint
        switch shape {
        case _ where arrow: tip = .zero
        case 19: tip=NSPoint(x:5.5,y:0)
        default: tip=NSPoint(x:20,y:20)
        }
        guestCursors[shape]=NSCursor(image:image,hotSpot:tip)
        if shape==guestCursor || (guestCursor==nil && shape==0) {notifyCursorChanged()}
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
        if path.hasSuffix("/frames") {
            let display = SharedDisplay(path: path)
            let feed = self.feed
            sharedDisplay = display
            DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                display.run(
                    feed: feed,
                    shouldContinue: { [weak self] in
                        guard let self else { return false }
                        return task.isRunning && self.pipeState.withLock { $0.activeTask === task }
                    },
                    onSize: { [weak self] size in
                        DispatchQueue.main.async {
                            guard let self, self.process === task else { return }
                            if self.screenSize != size { self.screenSize = size }
                        }
                    },
                    onVisibility: { [weak self] visible in
                        DispatchQueue.main.async {
                            guard let self, self.process === task else { return }
                            if !self.hasPixels && visible {
                                self.hasPixels = true
                                if self.action != "preview" { self.status = L("已收到系统画面") }
                            }
                            self.trackScreen(visible, task: task)
                        }
                    }
                )
            }
        } else {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                var lastSize = CGSize.zero
                var lastVisible: Bool?
                do {
                    try LocalDisplay(path: path, harmonyScanout: normal).receive { image, visible in
                        let size = CGSize(width: image.width, height: image.height)
                        self.feed.show(image)
                        let sizeChanged = (size != lastSize)
                        let visChanged = (visible != lastVisible)
                        if sizeChanged { lastSize = size }
                        if visChanged { lastVisible = visible }
                        if !normal || sizeChanged || visChanged {
                            DispatchQueue.main.async {
                                guard self.process === task else { return }
                                if !normal { self.screen = image }
                                if sizeChanged && self.screenSize != size { self.screenSize = size }
                                if visChanged {
                                    if !self.hasPixels && visible {
                                        self.hasPixels = true
                                        if self.action != "preview" { self.status = L("已收到系统画面") }
                                    }
                                    self.trackScreen(visible, task: task)
                                }
                            }
                        }
                    }
                } catch {
                    DispatchQueue.main.async {
                        if self.process === task && task.isRunning { self.status = L("显示连接已中断") }
                    }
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
    let logs = LogStore()
    @Published var action = "" { didSet { syncPipeAccess() } }
    @Published var status = ""
    @Published var progress: Double?
    var process: Process? { didSet { syncPipeAccess() } }
    @Published private(set) var backgroundDownload=false
    private var samples=[(time:TimeInterval,bytes:Double)]()
    private var installingSince:TimeInterval?
    private let transferChecking = OSAllocatedUnfairLock(initialState: false)
    var running:Bool { !action.isEmpty || backgroundDownload }
    // Show transfers owned by another worker without opening a second writer.
    func refreshTransfer() {
        guard action.isEmpty, !displaying else {return}
        let acquired = transferChecking.withLock { busy -> Bool in
            if busy { return false }
            busy = true
            return true
        }
        guard acquired else { return }
        let lockPath = base.appendingPathComponent("downloads/.lock").path
        let wasBackground = backgroundDownload
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer { self?.transferChecking.withLock { $0 = false } }
            let fd = open(lockPath, O_RDONLY)
            guard fd >= 0 else { return }
            let locked = flock(fd, LOCK_SH | LOCK_NB) != 0 && errno == EWOULDBLOCK
            close(fd)
            guard locked || wasBackground else { return }
            DispatchQueue.main.async {
                guard let self, self.action.isEmpty else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if !locked {
                    guard self.backgroundDownload else { return }
                    if self.cached && !self.installed {
                        if self.installingSince == nil { self.installingSince = now }
                        if now - (self.installingSince ?? now) < 180 {
                            if self.progress != nil { self.progress = nil; self.status = L("正在等待后台安装完成…") }
                            return
                        }
                    }
                    self.installingSince = nil
                    self.backgroundDownload = false
                    self.samples.removeAll()
                    self.progress = nil
                    self.rate = -1
                    self.status = self.installed ? L("安装完成") : (self.cached ? L("已下载") : L("下载已暂停"))
                    return
                }
                if !self.backgroundDownload { self.backgroundDownload = true }
                let fraction = self.partial
                let bytes = fraction * Double(self.size)
                if let last = self.samples.last, bytes < last.bytes { self.samples.removeAll() }
                self.samples.append((now, bytes))
                while self.samples.count > 1, now - self.samples[1].time >= 60 { self.samples.removeFirst() }
                if let first = self.samples.first, now > first.time, bytes > first.bytes || now - first.time >= 60 {
                    self.rate = (bytes - first.bytes) / (now - first.time)
                }
                self.progress = fraction
                self.status = String(format: L("后台下载  %.2f / %.2f GB"), bytes / 1e9, Double(self.size) / 1e9)
            }
        }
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
            logs.append("$ " + command + "\n")
        } else {
            logs.reset()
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
        pipeState.withLock { $0.activeTask = task }
        action = mode
        if ["boot", "install", "preview"].contains(mode) {
            beginVMActivity()
        }
        DispatchQueue.global(qos: .userInteractive).async {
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

                var logAppend = ""
                var latestCursor: Int?
                var hasCursorUpdate = false
                var mainLines: [String] = []

                for sub in chunk.split(separator: "\n", omittingEmptySubsequences: false) {
                    guard !sub.isEmpty else { continue }
                    // Filter high-frequency control lines out of LogStore so they never churn UI or buffers.
                    if sub.hasPrefix("@guest cursor ") {
                        if let parsed = Int(sub.dropFirst(14).trimmingCharacters(in: .whitespacesAndNewlines)) {
                            latestCursor = parsed
                            hasCursorUpdate = true
                        }
                        continue
                    }
                    if sub.hasPrefix("@guest frames ") {
                        continue
                    }
                    if sub.hasPrefix("@input ") {
                        self.connectInput(String(sub.dropFirst(7)), task: task)
                        continue
                    }
                    logAppend.append(contentsOf: sub)
                    logAppend.append("\n")

                    if sub.hasPrefix("@") || sub.hasPrefix("正在") ||
                       sub.contains("Macmony:") || sub.contains("SAMGR: insert SA:") ||
                       sub.contains("ProcessCriticalProcessFault") {
                        mainLines.append(String(sub))
                    }
                }

                if !logAppend.isEmpty {
                    self.logs.append(logAppend)
                }

                if hasCursorUpdate || !mainLines.isEmpty {
                    let cursorValue = latestCursor
                    let sendCursor = hasCursorUpdate
                    let linesToHandle = mainLines
                    DispatchQueue.main.async {
                        guard self.process === task else { return }
                        if sendCursor {
                            self.guestCursor = cursorValue
                        }
                        for line in linesToHandle {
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
                            } else if line.hasPrefix("@packages ") {
                                self.connectPackages(String(line.dropFirst(10)),task:task)
                            } else if line.hasPrefix("@clipboard ") {
                                self.connectClipboard(String(line.dropFirst(11)),task:task)
                            } else if line.hasPrefix("@shape "), parts.count==3, let shape=Int(parts[1]) {
                                self.keepCursor(shape,String(parts[2]))
                            } else if line.hasPrefix("@guest ") {
                                let phase = String(line.dropFirst(7))
                                if phase=="pointer ready" {self.mouseAvailable=true}
                                if phase=="state preparing" {self.status=L("正在挂载华为固件…")}
                                if phase=="state starting" {self.status=L("正在启动 HarmonyOS…")}
                                if phase.hasPrefix("volume ") {
                                    let n=phase.split(separator:" ").dropFirst().compactMap {Int($0)}
                                    if n.count==2 {self.volumeChanged(.init(level:n[0],muted:n[1] != 0))}
                                }
                                if phase.hasPrefix("light "), let level=Int(phase.dropFirst(6)) {self.brightness?.changed(level)}
                                if phase.hasPrefix("asleep ") {self.brightness?.sleeping(phase=="asleep 1")}
                                if phase=="state running" {
                                    self.desktopReady=true
                                    self.brightness?.close()
                                    self.brightness=self.pc ? Brightness { [weak self] level in
                                        self?.send("light \(level)",byUser:false)
                                    } : nil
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
                }
                if data.isEmpty { break }
            }
            task.waitUntilExit()
            DispatchQueue.main.async {
                if task.terminationReason == .uncaughtSignal { self.status = L("已停止") }
                else if task.terminationStatus == 75 { self.status = L("init 已退出，未收到系统画面") }
                else if task.terminationStatus != 0 {
                    self.status = self.logs.lastLine() ?? L("操作失败")
                } else { self.status = mode == "prepare" ? L("恢复环境已就绪") : (mode=="run" ? L("执行完成"):L("虚拟机已停止")) }
                self.pipeState.withLock { s in
                    if s.activeTask === task { s.activeTask = nil }
                }
                self.sharedDisplay?.stop()
                self.sharedDisplay = nil
                self.inputChannel.disconnect()
                self.endVMActivity()
                self.controlPipe=nil
                self.controlsReady=false
                self.guestKeys=false
                self.displaying=false
                self.screen=nil
                self.packages=nil
                self.clipboard=nil
                Packages.shared.disconnect(self)
                self.brightness?.close()
                self.brightness=nil
                self.volume?.close()
                self.volume=nil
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
        let display=FullDisplay(on:screen,session:laptop) {uncover()}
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
            guard !laptop.displaying && !phone.displaying else {return}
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
                LogConsoleView(logs:s.logs,emptyText:L("暂无日志"),filter:nil)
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
                                else if !s.logs.isEmpty { Button("查看日志"){logs=true}.buttonStyle(.link) }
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
    var terminal:some View {
        VStack {
            HStack {
                Button("返回设备"){shell=false;s.status=""}.disabled(s.running)
                Spacer()
                Text(s.status).foregroundStyle(.secondary)
                if s.running {Button("停止"){s.stop()}}
            }
            LogConsoleView(logs:s.logs,emptyText:"") { text in
                text.components(separatedBy:"\n").filter{ !$0.hasPrefix("msh: /lib/ld-musl") && !$0.hasPrefix("HiLogAdapter_init:") }.joined(separator:"\n")
            }
            TextField("输入单条命令，每次执行会新建进程",text:$input).focused($typing).textFieldStyle(.roundedBorder).controlSize(.large)
                .onSubmit { if !input.isEmpty && !s.running {s.start("run",command:input);input=""} }
        }.padding()
    }
}

private struct LogConsoleView: View {
    @ObservedObject var logs: LogStore
    let emptyText: String
    let filter: ((String) -> String)?
    var body: some View {
        let raw = logs.text
        let displayed = raw.isEmpty ? emptyText : (filter?(raw) ?? raw)
        ScrollViewReader { proxy in
            ScrollView {
                Text(displayed).font(.body.monospaced()).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading).padding()
                Color.clear.frame(height:1).id("end")
            }.background(Color(nsColor:.textBackgroundColor),in:RoundedRectangle(cornerRadius:10))
            .onChange(of:logs.text){ _ in proxy.scrollTo("end") }
        }
        .onAppear { logs.beginObserving() }
        .onDisappear { logs.endObserving() }
    }
}

private struct LauncherWindow:NSViewRepresentable {
    let found:(NSWindow)->Void
    func makeNSView(context:Context)->NSView {NSView()}
    func updateNSView(_ view:NSView,context:Context) {
        DispatchQueue.main.async {if let window=view.window {found(window)}}
    }
}
