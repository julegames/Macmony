import SwiftUI

struct VMSettings: View {
    @ObservedObject var session:Session
    @Environment(\.dismiss) private var dismiss
    @State private var cores:Int
    @State private var ram:Int
    @State private var quality:String
    @State private var lite:Bool
    @State private var network:Bool
    @State private var gpu:Bool
    @State private var notch:Bool
    init(session:Session){
        self.session=session
        _cores=State(initialValue:session.cpus)
        _quality=State(initialValue:session.quality)
        _lite=State(initialValue:session.lite)
        _network=State(initialValue:session.network)
        _gpu=State(initialValue:session.gpu)
        _notch=State(initialValue:session.notch)
        _ram=State(initialValue:session.memory)
    }
    var body:some View {
        VStack(alignment:.leading,spacing:14){
            Label("虚拟机设置",systemImage:"gearshape").font(.title2.bold())
            Text(session.model).foregroundStyle(.secondary)
            Form {
                Picker("处理器",selection:$cores){
                    ForEach([2,4,6,8],id:\.self){ Text(L("%d 核",$0)).tag($0) }
                }
                Picker("内存",selection:$ram){
                    ForEach(Session.memoryChoices,id:\.self){ Text("\($0/1024) GiB").tag($0) }
                }
                if session.pc {
                    Picker("显示清晰度",selection:$quality) {
                        Text("原生 · 与 Mac 屏幕一致").tag("native")
                        Text("流畅 · 最高 1440 × 720").tag("lite")
                        Text("均衡 · 最高 1600 × 1000").tag("balanced")
                        Text("高清 · 最高 2560 × 1600").tag("sharp")
                    }
                }
                if !session.pc { Toggle("流畅模式（480 × 1080）",isOn:$lite) }
                Toggle("GPU 加速",isOn:$gpu)
                if session.pc && NSScreen.screens.contains(where:FullDisplay.fits) {
                    Toggle("使用刘海两侧的屏幕",isOn:$notch)
                }
                Toggle("允许 HarmonyOS 通过 Mac 联网",isOn:$network)
            }
            if session.displaying && session.action != "preview" {
                Text(session.sessionNetwork ? L("本次启动允许联网。") : L("本次启动处于离线模式，无法连接激活服务。"))
                    .font(.callout)
            }
            Text("设置仅适用于这台虚拟机，停止后再次启动生效。").font(.callout).foregroundStyle(.secondary)
            Divider()
            HStack {
                Button("恢复默认"){cores=Session.defaultCores(for:session.device);ram=Session.defaultMemory(for:session.device);network=false;lite=true;quality="native";gpu=true;notch=true}
                Spacer()
                Button("取消"){dismiss()}.keyboardShortcut(.cancelAction)
                Button("保存"){session.saveSettings(cores,ram,network,lite,quality,gpu,notch);dismiss()}.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width:410)
    }
}

struct SideKeys: View {
    @ObservedObject var session:Session
    @Binding var settings:Bool
    @State private var hover=""
    private func key(_ title:String,_ icon:String,enabled:Bool=true,help:String="",action:@escaping ()->Void)->some View {
        Button(action:action){
            VStack(spacing:4){
                Image(systemName:icon).font(.system(size:17,weight:.medium)).frame(height:20)
                Text(title).font(.system(size:11))
            }.frame(width:56,height:49)
             .contentShape(Rectangle())
             .background(hover==title && enabled ? Color.primary.opacity(0.08):Color.clear,in:RoundedRectangle(cornerRadius:9))
        }.buttonStyle(.plain).disabled(!enabled)
        .opacity(enabled ? 1:0.35)
        .onHover { hover=$0 ? title:"" }
        .accessibilityLabel(title).help(help.isEmpty ? title:help)
    }
    var body:some View {
        let live=session.acceptsInput
        let system=live && session.action != "preview"
        VStack(spacing:3){
            key(L("音量＋"),"speaker.wave.3",enabled:live){session.send("volumeUp")}
            key(L("音量－"),"speaker.wave.1",enabled:live){session.send("volumeDown")}
            key(L("电源"),"power",enabled:live,help:session.action=="preview" ? L("确认当前选项"):L("短按电源键")){session.send("power")}
            Divider().padding(.horizontal,7)
            key("Home","house",enabled:system,help:system ? L("发送主页键"):L("恢复模式没有桌面")){session.send("home")}
            key(L("后台"),"square.on.square",enabled:system,help:system ? L("切换应用"):L("恢复模式没有后台任务")){session.send("recent")}
            key(L("上一页"),"chevron.backward",enabled:live){session.back()}
            Divider().padding(.horizontal,7)
            key(L("设置"),"gearshape",help:L("虚拟机设置")){settings=true}
        }.padding(6).frame(width:68)
         .background(.regularMaterial,in:RoundedRectangle(cornerRadius:18))
         .overlay(RoundedRectangle(cornerRadius:18).stroke(.quaternary))
    }
}

struct NetworkStatus: View {
    @ObservedObject var session:Session
    @Binding var settings:Bool
    var body:some View {
        if session.action != "preview" {
            let online=session.sessionNetwork
            Button {settings=true} label:{
                Label(online ? L("允许联网"):L("离线"),systemImage:online ? "network":"wifi.slash")
                    .font(.callout)
            }.buttonStyle(.plain)
             .foregroundStyle(online ? Color.secondary:Color.orange)
             .help(online ? L("已允许虚拟机联网，实际连接状态请在系统中查看") : L("离线时无法访问激活服务。点击打开虚拟机设置，修改后重启生效。"))
        }
    }
}
