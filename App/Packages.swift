import AppKit
import SwiftUI

/// Installs HarmonyOS packages in a running virtual machine. The worker signs
/// them and hands them over, see sideload.py.
final class Packages:NSObject,ObservableObject,NSOpenSavePanelDelegate {
    static let shared=Packages()
    /// The virtual machines that take packages, for the menu.
    @Published private(set) var sessions:[Session]=[]
    @Published fileprivate var step=""
    @Published fileprivate var fraction:Double?
    @Published fileprivate var problem:String?
    @Published fileprivate var detail=""
    @Published fileprivate var finished=false
    @Published fileprivate(set) var busy=false
    private var task:Process?
    private weak var target:Session?
    private var panel:NSPanel?

    func connect(_ session:Session) {
        if !sessions.contains(where:{$0 === session}) {sessions.append(session)}
    }
    func disconnect(_ session:Session) {
        sessions.removeAll {$0 === session}
        if target === session {task?.terminate()}
    }

    func choose(for session:Session) {
        guard !busy,session.packages != nil else {return}
        let open=NSOpenPanel()
        open.allowsMultipleSelection=true
        open.canChooseDirectories=false
        open.treatsFilePackagesAsDirectories=true
        open.message=L("选择 .hap、.hsp 或 .app 文件")
        open.delegate=self
        guard open.runModal() == .OK,!open.urls.isEmpty else {return}
        install(open.urls,in:session)
    }
    // A HarmonyOS .app is a single file, unlike a Mac's.
    func panel(_ sender:Any,shouldEnable url:URL)->Bool {
        var folder:ObjCBool=false
        FileManager.default.fileExists(atPath:url.path,isDirectory:&folder)
        return folder.boolValue || ["hap","hsp","app"].contains(url.pathExtension.lowercased())
    }

    private func install(_ files:[URL],in session:Session) {
        guard let path=session.packages else {return}
        busy=true;finished=false;problem=nil;detail="";fraction=nil
        step=L("正在签名…")
        target=session
        show()
        let task=Process(),pipe=Pipe()
        task.executableURL=assets.appendingPathComponent("worker/worker")
        task.currentDirectoryURL=home
        task.arguments=["package",session.device,path]+files.map(\.path)
        task.standardInput=FileHandle.nullDevice
        task.standardOutput=pipe
        task.standardError=pipe
        do {try task.run()} catch {
            fail("refused",error.localizedDescription)
            busy=false
            return
        }
        self.task=task
        DispatchQueue.global(qos:.userInitiated).async {
            var rest=Data()
            while true {
                let data=pipe.fileHandleForReading.availableData
                if data.isEmpty {break}
                rest.append(data)
                while let end=rest.firstIndex(of:10) {
                    let line=String(decoding:rest[rest.startIndex..<end],as:UTF8.self)
                    rest.removeSubrange(rest.startIndex...end)
                    DispatchQueue.main.async {self.take(line,session)}
                }
            }
            task.waitUntilExit()
            DispatchQueue.main.async {
                if !self.finished && self.problem==nil {self.fail("no-answer","")}
                self.busy=false
                self.task=nil
            }
        }
    }

    private func take(_ line:String,_ session:Session) {
        let parts=line.split(separator:" ",maxSplits:2).map(String.init)
        guard parts.first=="@package",parts.count>1 else {
            session.logs.append(line+"\n")
            return
        }
        let value=parts.count>2 ? parts[2]:""
        switch parts[1] {
        case "sign","send":
            step=parts[1]=="sign" ? L("正在签名…"):L("正在传送到 HarmonyOS…")
            fraction=Double(value).map {$0/100}
        case "install":
            step=L("HarmonyOS 正在安装…")
            fraction=nil
        case "done":
            finished=true
            step=L("已安装")
            detail=value
        case "error":
            let words=value.split(separator:" ",maxSplits:1).map(String.init)
            fail(words.first ?? "",words.count>1 ? words[1]:"")
        default:break
        }
    }

    private func fail(_ code:String,_ said:String) {
        detail=""
        switch code {
        case "not-a-package","damaged","encrypted": problem=L("这不是 HarmonyOS 应用包，或文件已损坏。")
        case "wrong-device": problem=L("此应用不支持这台设备，仅支持：%@",said)
        case "several-apps": problem=L("请一次只安装一个应用的文件。")
        case "not-started": problem=L("HarmonyOS 尚未启动完成，请稍后再试。")
        case "no-answer": problem=L("HarmonyOS 没有响应，请重试。")
        case "other-signature": problem=L("已安装此应用的另一个签名版本，请先在 HarmonyOS 中卸载它。")
        case "untrusted": problem=L("HarmonyOS 不信任此应用的原有签名。");detail=said
        default: problem=L("HarmonyOS 未能安装此应用。");detail=said
        }
    }

    private func show() {
        if panel==nil {
            let p=NSPanel(contentRect:.zero,styleMask:[.titled,.closable,.utilityWindow],backing:.buffered,defer:false)
            p.isReleasedWhenClosed=false
            p.isFloatingPanel=true
            p.hidesOnDeactivate=false
            p.collectionBehavior=[.moveToActiveSpace,.fullScreenAuxiliary]
            p.title=L("安装 .hap")
            p.contentViewController=NSHostingController(rootView:PackageProgress(packages:self){[weak p] in p?.close()})
            panel=p
        }
        panel?.center()
        panel?.makeKeyAndOrderFront(nil)
    }
}

private struct PackageProgress:View {
    @ObservedObject var packages:Packages
    let close:()->Void
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            if let problem=packages.problem {
                Label {Text(problem).fixedSize(horizontal:false,vertical:true)} icon:{
                    Image(systemName:"xmark.circle.fill").foregroundStyle(.red)
                }
            } else if packages.finished {
                Label {Text(packages.step)} icon:{
                    Image(systemName:"checkmark.circle.fill").foregroundStyle(.green)
                }
            } else {
                Text(packages.step)
                if let fraction=packages.fraction {ProgressView(value:fraction)}
                else {ProgressView().progressViewStyle(.linear)}
            }
            if !packages.detail.isEmpty {
                Text(packages.detail).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                    .lineLimit(6).fixedSize(horizontal:false,vertical:true)
            }
            if packages.finished || packages.problem != nil {
                HStack {Spacer();Button("完成",action:close).keyboardShortcut(.defaultAction)}
            }
        }.padding(20).frame(width:340,alignment:.leading)
    }
}

struct PackageButton:View {
    @ObservedObject var session:Session
    @ObservedObject private var packages=Packages.shared
    var body:some View {
        if session.action != "preview" {
            Button("安装 .hap…"){packages.choose(for:session)}
                .disabled(session.packages==nil || !session.desktopReady || packages.busy)
        }
    }
}

struct PackageCommands:Commands {
    @ObservedObject private var packages=Packages.shared
    var body:some Commands {
        CommandGroup(after:.newItem) {
            if packages.sessions.count<2 {
                Button("安装 .hap…"){packages.sessions.first.map(packages.choose)}
                    .disabled(packages.sessions.isEmpty || packages.busy)
            } else {
                ForEach(packages.sessions,id:\.device) { session in
                    Button(L("安装 .hap…")+"  "+session.model){packages.choose(for:session)}.disabled(packages.busy)
                }
            }
        }
    }
}
