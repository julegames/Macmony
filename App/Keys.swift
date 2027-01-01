import AppKit
import SwiftUI

// macOS virtual key code -> Linux EV_KEY. Physical positions, independent of IME.
let evKeys: [UInt16:Int] = [
 0:30,1:31,2:32,3:33,4:35,5:34,6:44,7:45,8:46,9:47,10:86,11:48,12:16,13:17,14:18,15:19,
 16:21,17:20,18:2,19:3,20:4,21:5,22:7,23:6,24:13,25:10,26:8,27:12,28:9,29:11,30:27,31:24,
 32:22,33:26,34:23,35:25,36:28,37:38,38:36,39:40,40:37,41:39,42:43,43:51,44:53,45:49,46:50,
 47:52,48:15,49:57,50:41,51:14,53:1,54:126,55:125,56:42,57:58,58:56,59:29,60:54,61:100,62:97,
 63:464,64:187,65:83,67:55,69:78,71:69,75:98,76:96,78:74,79:188,80:189,81:117,82:82,83:79,
 84:80,85:81,86:75,87:76,88:77,89:71,90:190,91:72,92:73,93:124,94:89,95:121,96:63,97:64,
 98:65,99:61,100:66,101:67,102:123,103:87,104:122,105:183,106:186,107:184,109:68,111:88,
 113:185,114:110,115:102,116:104,117:111,118:62,119:107,120:60,121:109,122:59,123:105,124:106,125:108,126:103
]

struct KeyProbe: NSViewRepresentable {
    let report: (String)->Void
    func makeNSView(context: Context) -> Pad {
        let pad = Pad()
        pad.report = report
        DispatchQueue.main.async { pad.window?.makeFirstResponder(pad) }
        return pad
    }
    func updateNSView(_ view: Pad, context: Context) {}
    class Pad: NSView {
        var report: ((String)->Void)?
        var held = Set<UInt16>()
        override var acceptsFirstResponder: Bool { true }
        override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self) }
        override func keyDown(with event: NSEvent) { send(event, true) }
        override func keyUp(with event: NSEvent) { send(event, false) }
        override func flagsChanged(with event: NSEvent) { send(event, !held.contains(event.keyCode)) }
        override func resignFirstResponder() -> Bool { held.removeAll(); return true }
        func send(_ event:NSEvent, _ down:Bool) {
            let code = event.keyCode
            if down { held.insert(code) } else { held.remove(code) }
            let state = down ? (event.type == .keyDown && event.isARepeat ? L("重复") : L("按下")) : L("松开")
            report?("\(state)   macOS \(code)   →   EV_KEY \(evKeys[code].map(String.init) ?? L("未映射"))")
        }
    }
}

// Focus belongs to the guest display only. No global event tap or keyboard monitor.
struct DesktopPanel: NSViewRepresentable {
    @ObservedObject var session:Session
    func makeNSView(context:Context)->Panel {
        let v=Panel()
        v.session=session
        v.attach(feed:session.feed)
        v.onVsyncPhase={ [weak session] phase,period in
            session?.inputChannel.sendVsyncPhase(
                phaseNs:UInt32(truncatingIfNeeded:phase),
                periodNs:UInt32(truncatingIfNeeded:period)
            )
        }
        DispatchQueue.main.async {v.window?.makeFirstResponder(v)}
        return v
    }
    func updateNSView(_ panel:Panel, context:Context) {
        panel.session=session
        session.cursorChanged={[weak panel] in panel?.shape()}
        panel.useMouse=session.mouseAvailable && session.desktopReady && !session.waitingForDisplay && session.acceptsInput
    }
    static func dismantleNSView(_ view:Panel, coordinator:()) {
        view.releaseHeld()
        view.detachFeed()
    }

    final class Panel:MetalScreenView {
        // IOKit device-dependent modifier masks for exact left/right modifier tracking.
        private static let modifierMasks: [(code: UInt16, mask: UInt)] = [
            (59, 0x00000001), // Left Control  (NX_DEVICELCTLKEYMASK)
            (62, 0x00002000), // Right Control (NX_DEVICERCTLKEYMASK)
            (56, 0x00000002), // Left Shift    (NX_DEVICELSHIFTKEYMASK)
            (60, 0x00000004), // Right Shift   (NX_DEVICERSHIFTKEYMASK)
            (55, 0x00000008), // Left Command  (NX_DEVICELCMDKEYMASK)
            (54, 0x00000010), // Right Command (NX_DEVICERCMDKEYMASK)
            (58, 0x00000020), // Left Option   (NX_DEVICELALTKEYMASK)
            (61, 0x00000040), // Right Option  (NX_DEVICERALTKEYMASK)
        ]

        weak var session:Session?
        private var pressed=Set<UInt16>()
        private var cmdPressed=Set<UInt16>()
        private var active=false
        private var lastScroll:TimeInterval=0
        private var area:NSTrackingArea?
        private var buttons=Set<Int>()
        private var localMode=false
        private var guestMouse:Bool {useMouse && !localMode}

        // Exact continuous guest pointer position in pixels, plus sub-1/256 carry.
        private var pointer:CGPoint?
        private var lastScreenSize:CGSize = .zero
        private var pointerCarryX:Double=0
        private var pointerCarryY:Double=0

        // Trackpad gesture state.
        private var scrollActive=false
        private var scrollEndWork:DispatchWorkItem?
        private var pinchActive=false
        private var swipeFingers:UInt16=0
        private var swipeLastCentroid:NSPoint?

        // Cursor state and deduplication.
        private var inside=false
        private var appliedCursor:NSCursor?
        private static let invisible=NSCursor(image:NSImage(size:NSSize(width:16,height:16)),hotSpot:.zero)
        private static let diagTopLeft:NSCursor = {
            if #available(macOS 15.0,*) {return .frameResize(position:.topLeft,directions:.all)}
            return .crosshair
        }()
        private static let diagTopRight:NSCursor = {
            if #available(macOS 15.0,*) {return .frameResize(position:.topRight,directions:.all)}
            return .crosshair
        }()

        override init(frame frameRect:NSRect) {
            super.init(frame:frameRect)
            setupPanel()
        }
        required init?(coder:NSCoder) {
            super.init(coder:coder)
            setupPanel()
        }
        private func setupPanel() {
            allowedTouchTypes=[.indirect]
            wantsRestingTouches=false
        }

        private func topDownY(_ p:NSPoint)->CGFloat { isFlipped ? p.y : (bounds.height-p.y) }

        private func refreshInside() {
            guard let window,window.isKeyWindow else {inside=false;return}
            let loc=convert(window.mouseLocationOutsideOfEventStream,from:nil)
            inside=bounds.contains(loc)
        }

        // The Mac draws the pointer, which is ahead of any picture. It looks as in
        // HarmonyOS, which draws only the few shapes that it didn't send.
        private var cursor:NSCursor {
            guard guestMouse else {return .arrow}
            if let shape=session?.guestCursor {
                if shape == -1 { return Self.invisible }
                if let own=session?.guestCursors[shape] { return own }
                switch shape {
                case 0: return .arrow
                case 1,2,5,22: return .resizeLeftRight
                case 3,4,6,23: return .resizeUpDown
                case 7,10,11: return Self.diagTopRight
                case 8,9,12: return Self.diagTopLeft
                case 13,40: return .crosshair
                case 14: return .dragCopy
                case 15: return .operationNotAllowed
                case 17: return .closedHand
                case 18: return .openHand
                case 19: return .pointingHand
                case 26: return .iBeam
                case 27: if #available(macOS 15.0,*) {return .zoomIn}; return .arrow
                case 28: if #available(macOS 15.0,*) {return .zoomOut}; return .arrow
                case 39: return .iBeamCursorForVerticalLayout
                default: return session?.guestCursors[0] ?? .arrow
                }
            }
            // Guest cursor SVGs are blanked on PC; stay visible with default arrow until first shape event arrives.
            return session?.guestCursors[0] ?? .arrow
        }

        private func applyCursor(_ target:NSCursor,force:Bool=false) {
            if !force && appliedCursor === target {return}
            appliedCursor=target
            target.set()
        }

        func shape() {
            if !inside {refreshInside()}
            if inside {applyCursor(cursor)}
        }

        var useMouse=false { didSet {
            if oldValue != useMouse {
                releaseHeld()
                pointer=nil
                pointerCarryX=0
                pointerCarryY=0
                appliedCursor=nil
                window?.invalidateCursorRects(for:self)
                refreshInside()
                if inside {applyCursor(cursor,force:true)}
            }
        }}

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let area { removeTrackingArea(area) }
            let tracking=NSTrackingArea(rect:.zero,options:[.activeInKeyWindow,.inVisibleRect,.mouseMoved,.mouseEnteredAndExited,.cursorUpdate],owner:self)
            area=tracking
            addTrackingArea(tracking)
            refreshInside()
        }

        override func resetCursorRects() {
            super.resetCursorRects()
            addCursorRect(bounds,cursor:cursor)
        }

        override func cursorUpdate(with event:NSEvent) {
            inside=true
            applyCursor(cursor,force:true)
        }

        override func mouseExited(with event:NSEvent) {
            releaseHeld()
            inside=false
            appliedCursor=nil
            NSCursor.arrow.set()
        }

        override func mouseMoved(with event:NSEvent) {
            guard guestMouse,window?.isKeyWindow==true else {return}
            notifyUserInteraction()
            inside=true
            applyCursor(cursor)
            follow(event)
        }

        // Keep the pointer in HarmonyOS under the Mac's own with exact sub-pixel accumulation.
        private func follow(_ event:NSEvent) {
            guard bounds.width>0,bounds.height>0,let screen=session?.screenSize else {return}
            if lastScreenSize != screen {
                lastScreenSize=screen
                pointer=nil
                pointerCarryX=0
                pointerCarryY=0
            }
            let p=convert(event.locationInWindow,from:nil)
            let end=CGPoint(x:max(0,screen.width-1),y:max(0,screen.height-1))
            let to=CGPoint(
                x:min(end.x,max(0,(p.x/bounds.width)*screen.width)),
                y:min(end.y,max(0,(topDownY(p)/bounds.height)*screen.height))
            )
            if let from=pointer {
                let totalX=Double(to.x-from.x)*256.0+pointerCarryX
                let totalY=Double(to.y-from.y)*256.0+pointerCarryY
                let dx256=Int32(totalX.rounded(.towardZero))
                let dy256=Int32(totalY.rounded(.towardZero))
                pointerCarryX=totalX-Double(dx256)
                pointerCarryY=totalY-Double(dy256)
                var flags:UInt32=0
                if (to.x<=0 && dx256<0) || (to.x>=end.x && dx256>0) {
                    flags |= 1
                    pointerCarryX=0
                }
                if (to.y<=0 && dy256<0) || (to.y>=end.y && dy256>0) {
                    flags |= 2
                    pointerCarryY=0
                }
                if dx256 != 0 || dy256 != 0 {
                    session?.inputChannel.sendMouse(action:0,dx:dx256,dy:dy256,flags:flags)
                }
            } else {
                pointerCarryX=0
                pointerCarryY=0
                session?.inputChannel.sendMouse(action:3,dx:Int32(to.x.rounded()),dy:Int32(to.y.rounded()),flags:0)
            }
            pointer=to
        }

        private func button(_ i:Int,_ down:Bool) {
            if down { buttons.insert(i) } else if buttons.remove(i)==nil {return}
            session?.inputChannel.sendButton(button:UInt16(i),down:down)
        }

        override func mouseDown(with event:NSEvent) {
            window?.makeFirstResponder(self)
            notifyUserInteraction()
            if guestMouse {
                inside=true
                applyCursor(cursor)
                follow(event)
                button(0,true)
                return
            }
            active=true
            contact(event)
        }
        override func mouseDragged(with event:NSEvent) {
            if guestMouse { mouseMoved(with:event) }
            else if active { notifyUserInteraction(); contact(event) }
        }
        override func mouseUp(with event:NSEvent) {
            notifyUserInteraction()
            button(0,false)
            if active { session?.send("lift"); active=false }
        }
        override func rightMouseDown(with event:NSEvent) {
            guard guestMouse else {return}
            notifyUserInteraction()
            follow(event)
            button(1,true)
        }
        override func rightMouseUp(with event:NSEvent) {
            notifyUserInteraction()
            button(1,false)
        }
        override func rightMouseDragged(with event:NSEvent) { mouseMoved(with:event) }
        override func otherMouseDown(with event:NSEvent) {
            guard guestMouse,event.buttonNumber==2 else {return}
            notifyUserInteraction()
            follow(event)
            button(2,true)
        }
        override func otherMouseUp(with event:NSEvent) {
            guard event.buttonNumber==2 else {return}
            notifyUserInteraction()
            button(2,false)
        }
        override func otherMouseDragged(with event:NSEvent) {
            if guestMouse,event.buttonNumber==2 { mouseMoved(with:event) }
        }

        override var acceptsFirstResponder:Bool {true}

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            if let window {
                NotificationCenter.default.addObserver(self,selector:#selector(releaseHeld),
                    name:NSWindow.didResignKeyNotification,object:window)
                NotificationCenter.default.addObserver(self,selector:#selector(becameKey),
                    name:NSWindow.didBecomeKeyNotification,object:window)
            }
            refreshInside()
        }

        @objc private func becameKey() {
            refreshInside()
            if inside { applyCursor(cursor,force:true) }
        }

        private func cancelScrollEndTimer() {
            scrollEndWork?.cancel()
            scrollEndWork=nil
        }

        private func scheduleScrollEnd(delayMs:Int) {
            cancelScrollEndTimer()
            let work=DispatchWorkItem { [weak self] in
                guard let self,self.scrollActive else {return}
                self.scrollActive=false
                self.scrollEndWork=nil
                self.session?.inputChannel.sendTouchpadScroll(dx256:0,dy256:0,phase:3)
            }
            scrollEndWork=work
            DispatchQueue.main.asyncAfter(deadline:.now() + .milliseconds(delayMs),execute:work)
        }

        private func endGestures() {
            cancelScrollEndTimer()
            if scrollActive {
                scrollActive=false
                session?.inputChannel.sendTouchpadScroll(dx256:0,dy256:0,phase:4)
            }
            if pinchActive {
                pinchActive=false
                session?.inputChannel.sendTouchpadPinch(scaleDelta10k:0,rotDeg1k:0,phase:4)
            }
            if swipeFingers>0 {
                let n=swipeFingers
                swipeFingers=0
                swipeLastCentroid=nil
                session?.inputChannel.sendTouchpadSwipe(fingers:n,dx256:0,dy256:0,phase:4)
            }
        }

        @objc func releaseHeld() {
            endGestures()
            for i in Array(buttons) { button(i,false) }
            if useMouse {
                appliedCursor=nil
                NSCursor.arrow.set()
            }
            for code in pressed {
                if let key=evKeys[code], key<249 {
                    session?.inputChannel.sendKey(code:UInt16(key),down:false)
                }
            }
            pressed.removeAll()
            cmdPressed.removeAll()
            if active { session?.send("lift"); active=false }
        }

        override func resignFirstResponder()->Bool { releaseHeld(); return true }

        // MARK: - Keyboard

        private func sendEvKey(_ code:UInt16,_ down:Bool) {
            guard let k=evKeys[code], k>0, k<249 else {return}
            if down { pressed.insert(code) } else { pressed.remove(code) }
            session?.inputChannel.sendKey(code:UInt16(k),down:down)
        }

        func deliver(_ event:NSEvent,_ down:Bool) {
            sendEvKey(event.keyCode,down)
        }

        override func performKeyEquivalent(with event:NSEvent)->Bool {
            let mods=event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            // Keep Macmony's own host shortcuts.
            if event.keyCode==46 && mods==[.command,.shift] {
                releaseHeld()
                localMode.toggle()
                appliedCursor=nil
                window?.invalidateCursorRects(for:self)
                applyCursor(cursor,force:true)
                return true
            }
            if (event.keyCode==3 && mods==[.command,.control]) ||
               (event.keyCode==12 && mods==[.command]) ||
               (event.keyCode==4 && mods==[.command]) ||
               (event.keyCode==43 && mods==[.command]) {
                return super.performKeyEquivalent(with:event)
            }
            // Forward all other Cmd+* combinations directly to HarmonyOS while focused.
            guard mods.contains(.command),
                  session?.acceptsInput==true,
                  !localMode,
                  window?.isKeyWindow==true,
                  window?.firstResponder === self else {
                return super.performKeyEquivalent(with:event)
            }
            notifyUserInteraction()
            let code=event.keyCode
            if !event.isARepeat {
                if pressed.contains(code) { sendEvKey(code,false) }
                sendEvKey(code,true)
                cmdPressed.insert(code)
            }
            return true
        }

        override func keyDown(with event:NSEvent) {
            notifyUserInteraction()
            if !event.isARepeat { deliver(event,true) }
        }

        override func keyUp(with event:NSEvent) {
            notifyUserInteraction()
            cmdPressed.remove(event.keyCode)
            deliver(event,false)
        }

        override func flagsChanged(with event:NSEvent) {
            notifyUserInteraction()
            let code=event.keyCode
            // Caps Lock on macOS fires a single flagsChanged on each state toggle.
            if code==57 {
                session?.inputChannel.sendKey(code:58,down:true)
                session?.inputChannel.sendKey(code:58,down:false)
                return
            }
            let raw=event.modifierFlags.rawValue
            var matched=false
            for entry in Self.modifierMasks {
                let isDown=(raw & entry.mask) != 0
                let wasDown=pressed.contains(entry.code)
                if entry.code==code { matched=true }
                if isDown != wasDown {
                    sendEvKey(entry.code,isDown)
                }
            }
            // Release any non-modifier keys pressed while Cmd was held, since AppKit omits keyUp.
            let cmdHeld=(raw & (0x00000008 | 0x00000010)) != 0
            if !cmdHeld && !cmdPressed.isEmpty {
                for keyCode in Array(cmdPressed) {
                    if pressed.contains(keyCode) { sendEvKey(keyCode,false) }
                }
                cmdPressed.removeAll()
            }
            if !matched, evKeys[code] != nil {
                deliver(event,!pressed.contains(code))
            }
        }

        // MARK: - Touch / Scroll / Trackpad Gestures

        private func contact(_ event:NSEvent) {
            let p=convert(event.locationInWindow,from:nil)
            guard bounds.width>0,bounds.height>0 else {return}
            func unit(_ pos:CGFloat,_ size:CGFloat)->Int { Int(max(0,min(1,pos/size))*32767) }
            session?.send("point \(unit(p.x,bounds.width)) \(unit(topDownY(p),bounds.height))")
        }

        private static func gesturePhase(_ phase:NSEvent.Phase)->UInt32 {
            switch phase {
            case .began: return 1
            case .changed: return 2
            case .ended: return 3
            case .cancelled: return 4
            default: return 0
            }
        }

        override func scrollWheel(with event:NSEvent) {
            notifyUserInteraction()
            if guestMouse {
                if event.hasPreciseScrollingDeltas {
                    let fp=event.phase
                    let mp=event.momentumPhase

                    // Ignore macOS momentum events: lifting the virtual touchpad fingers
                    // immediately on phase == .ended lets HarmonyOS run its native 120 Hz
                    // fling and edge-aware elastic overscroll bounce-back spring.
                    if mp != [] {
                        if scrollActive {
                            cancelScrollEndTimer()
                            scrollActive=false
                            session?.inputChannel.sendTouchpadScroll(dx256:0,dy256:0,phase:3)
                        }
                        return
                    }

                    let dx256=Int32(max(-600000,min(600000,(event.scrollingDeltaX*256.0).rounded())))
                    let dy256=Int32(max(-600000,min(600000,(event.scrollingDeltaY*256.0).rounded())))

                    if fp == .mayBegin {
                        return
                    }
                    if fp == .began {
                        cancelScrollEndTimer()
                        scrollActive=true
                        session?.inputChannel.sendTouchpadScroll(dx256:dx256,dy256:dy256,phase:1)
                        return
                    }
                    if fp == .changed {
                        cancelScrollEndTimer()
                        if !scrollActive {
                            scrollActive=true
                            session?.inputChannel.sendTouchpadScroll(dx256:dx256,dy256:dy256,phase:1)
                        } else if dx256 != 0 || dy256 != 0 {
                            session?.inputChannel.sendTouchpadScroll(dx256:dx256,dy256:dy256,phase:2)
                        }
                        return
                    }
                    if fp == .ended {
                        cancelScrollEndTimer()
                        if scrollActive {
                            if dx256 != 0 || dy256 != 0 {
                                session?.inputChannel.sendTouchpadScroll(dx256:dx256,dy256:dy256,phase:2)
                            }
                            scrollActive=false
                            session?.inputChannel.sendTouchpadScroll(dx256:0,dy256:0,phase:3)
                        }
                        return
                    }
                    if fp == .cancelled {
                        cancelScrollEndTimer()
                        if scrollActive {
                            scrollActive=false
                            session?.inputChannel.sendTouchpadScroll(dx256:0,dy256:0,phase:4)
                        }
                        return
                    }
                    // Precise scroll from an external device without phase metadata.
                    if dx256 != 0 || dy256 != 0 {
                        if !scrollActive {
                            scrollActive=true
                            session?.inputChannel.sendTouchpadScroll(dx256:dx256,dy256:dy256,phase:1)
                        } else {
                            session?.inputChannel.sendTouchpadScroll(dx256:dx256,dy256:dy256,phase:2)
                        }
                        scheduleScrollEnd(delayMs:40)
                    }
                    return
                }

                // Physical notched mouse wheel.
                let dx=Int32(max(-2400,min(2400,(-event.scrollingDeltaX*40.0).rounded())))
                let dy=Int32(max(-2400,min(2400,(event.scrollingDeltaY*40.0).rounded())))
                if dx != 0 || dy != 0 {
                    session?.inputChannel.sendWheel(dx:dx,dy:dy)
                }
                return
            }

            guard !active,abs(event.scrollingDeltaY)>0,event.timestamp-lastScroll>0.17,
                  bounds.width>0,bounds.height>0 else {return}
            lastScroll=event.timestamp
            let p=convert(event.locationInWindow,from:nil)
            let x=max(0.02,min(0.98,p.x/bounds.width))
            let y=max(0.15,min(0.85,topDownY(p)/bounds.height))
            let delta:CGFloat=event.scrollingDeltaY>0 ? 0.12 : -0.12
            session?.swipe(from:CGPoint(x:x,y:y),to:CGPoint(x:x,y:y+delta),duration:0.12)
        }

        override func magnify(with event:NSEvent) {
            guard guestMouse else {return}
            let p=Self.gesturePhase(event.phase)
            guard p != 0 else {return}
            notifyUserInteraction()
            let scaleDelta10k=Int32(max(-100000,min(100000,(event.magnification*10000.0).rounded())))
            if p==1 { pinchActive=true }
            else if p==3 || p==4 { pinchActive=false }
            session?.inputChannel.sendTouchpadPinch(scaleDelta10k:scaleDelta10k,rotDeg1k:0,phase:p)
        }

        override func rotate(with event:NSEvent) {
            guard guestMouse else {return}
            let p=Self.gesturePhase(event.phase)
            guard p != 0 else {return}
            notifyUserInteraction()
            let rotDeg1k=Int32(max(-360000,min(360000,(Double(event.rotation)*1000.0).rounded())))
            if p==1 { pinchActive=true }
            else if p==3 || p==4 { pinchActive=false }
            session?.inputChannel.sendTouchpadPinch(scaleDelta10k:0,rotDeg1k:rotDeg1k,phase:p)
        }

        private func centroid(of touches:Set<NSTouch>)->NSPoint {
            var sx:CGFloat=0,sy:CGFloat=0
            for t in touches {
                sx+=t.normalizedPosition.x
                sy+=1.0-t.normalizedPosition.y
            }
            let n=CGFloat(max(1,touches.count))
            return NSPoint(x:sx/n,y:sy/n)
        }

        override func touchesBegan(with event:NSEvent) {
            guard guestMouse else {return}
            let touching=event.touches(matching:.touching,in:self)
            let count=touching.count
            if count==3 || count==4 {
                notifyUserInteraction()
                let n=UInt16(count)
                if swipeFingers != 0 && swipeFingers != n {
                    session?.inputChannel.sendTouchpadSwipe(fingers:swipeFingers,dx256:0,dy256:0,phase:3)
                }
                swipeFingers=n
                swipeLastCentroid=centroid(of:touching)
                session?.inputChannel.sendTouchpadSwipe(fingers:n,dx256:0,dy256:0,phase:1)
            }
        }

        override func touchesMoved(with event:NSEvent) {
            guard guestMouse,swipeFingers>0 else {return}
            let touching=event.touches(matching:.touching,in:self)
            if touching.count != Int(swipeFingers) {
                let n=swipeFingers
                swipeFingers=0
                swipeLastCentroid=nil
                session?.inputChannel.sendTouchpadSwipe(fingers:n,dx256:0,dy256:0,phase:3)
                return
            }
            let cur=centroid(of:touching)
            if let prev=swipeLastCentroid {
                // Convert normalized trackpad travel (~160x100 mm) to point*256 scale.
                let dx256=Int32(max(-600000,min(600000,((cur.x-prev.x)*450.0*256.0).rounded())))
                let dy256=Int32(max(-600000,min(600000,((cur.y-prev.y)*300.0*256.0).rounded())))
                if dx256 != 0 || dy256 != 0 {
                    notifyUserInteraction()
                    session?.inputChannel.sendTouchpadSwipe(fingers:swipeFingers,dx256:dx256,dy256:dy256,phase:2)
                }
            }
            swipeLastCentroid=cur
        }

        override func touchesEnded(with event:NSEvent) {
            guard swipeFingers>0 else {return}
            let touching=event.touches(matching:.touching,in:self)
            if touching.count<Int(swipeFingers) {
                let n=swipeFingers
                swipeFingers=0
                swipeLastCentroid=nil
                session?.inputChannel.sendTouchpadSwipe(fingers:n,dx256:0,dy256:0,phase:3)
            }
        }

        override func touchesCancelled(with event:NSEvent) {
            guard swipeFingers>0 else {return}
            let n=swipeFingers
            swipeFingers=0
            swipeLastCentroid=nil
            session?.inputChannel.sendTouchpadSwipe(fingers:n,dx256:0,dy256:0,phase:4)
        }
    }
}
