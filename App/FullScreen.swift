import AppKit
import SwiftUI

/// Covers the whole screen, including the strips beside the notch. macOS keeps
/// those black in its own full screen, so this is an ordinary window without a
/// frame. The Mac's menu bar and Dock come back at the edges.
final class FullDisplay:NSWindow {
    private var leave:()->Void={}
    private var observer:NSObjectProtocol?
    static func fits(_ screen:NSScreen?)->Bool { (screen?.safeAreaInsets.top ?? 0)>0 }
    convenience init(on screen:NSScreen,_ content:some View,leave:@escaping ()->Void) {
        self.init(contentRect:screen.frame,styleMask:[.borderless],backing:.buffered,defer:false)
        self.leave=leave
        isReleasedWhenClosed=false
        backgroundColor = .black
        collectionBehavior=[.managed,.fullScreenNone]
        title="Macmony"
        contentView=NSHostingView(rootView:content.background(Color.black).ignoresSafeArea())
        setFrame(screen.frame,display:true)
        observer=NotificationCenter.default.addObserver(forName:NSApplication.didChangeScreenParametersNotification,
                                                        object:nil,queue:.main) { [weak self] _ in
            guard let self,let now=self.screen ?? NSScreen.main else {return}
            self.setFrame(now.frame,display:true)
        }
    }
    override var canBecomeKey:Bool {true}
    override var canBecomeMain:Bool {true}
    override func constrainFrameRect(_ frame:NSRect,to screen:NSScreen?)->NSRect {frame}
    // The menu's "Exit Full Screen" and its shortcut.
    override func toggleFullScreen(_ sender:Any?) {leave()}
    override func validateUserInterfaceItem(_ item:NSValidatedUserInterfaceItem)->Bool {
        item.action==#selector(toggleFullScreen(_:)) || super.validateUserInterfaceItem(item)
    }
    func open() {
        NSApp.presentationOptions=[.autoHideMenuBar,.autoHideDock]
        makeKeyAndOrderFront(nil)
    }
    func finish() {
        if let observer {NotificationCenter.default.removeObserver(observer)}
        observer=nil
        NSApp.presentationOptions=[]
        orderOut(nil)
        contentView=nil
    }
}
