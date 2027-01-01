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
        DispatchQueue.main.async {v.window?.makeFirstResponder(v)}
        return v
    }
    func updateNSView(_ panel:Panel, context:Context) {
        panel.session=session
        session.cursorChanged={[weak panel] in panel?.shape()}
        panel.useMouse=session.mouseAvailable && session.desktopReady && !session.waitingForDisplay && session.acceptsInput
    }
    static func dismantleNSView(_ view:Panel, coordinator:()) { view.releaseHeld() }
    final class Panel:NSView {
        weak var session:Session?
        private var pressed=Set<UInt16>()
        private var active=false
        private var lastScroll:TimeInterval=0
        private var area:NSTrackingArea?
        private var buttons=Set<Int>()
        private var localMode=false
        private var guestMouse:Bool {useMouse && !localMode}
        override func performKeyEquivalent(with event:NSEvent)->Bool {
            if event.keyCode==46 && event.modifierFlags.intersection(.deviceIndependentFlagsMask)==[.command,.shift] {
                releaseHeld()
                localMode.toggle()
                window?.invalidateCursorRects(for:self)
                cursor.set()
                return true
            }
            return super.performKeyEquivalent(with:event)
        }
        // Where HarmonyOS has its pointer, in its own pixels. Unknown until placed.
        private var pointer:CGPoint?
        private var scrolled=CGPoint.zero
        // The Mac draws the pointer, which is ahead of any picture. It looks as in
        // HarmonyOS, which draws only the few shapes that it didn't send.
        private var cursor:NSCursor {
            guard guestMouse else {return .arrow}
            if let shape=session?.guestCursor,let own=session?.guestCursors[shape] {return own}
            switch session?.guestCursor {
            case 0: return .arrow
            case 1,2,5,22: return .resizeLeftRight
            case 3,4,6,23: return .resizeUpDown
            case 7,10,11: return Self.diagonal(.topRight)
            case 8,9,12: return Self.diagonal(.topLeft)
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
            default: return Self.invisible
            }
        }
        private enum Corner {case topLeft,topRight}
        private static func diagonal(_ corner:Corner)->NSCursor {
            if #available(macOS 15.0,*) {return .frameResize(position:corner == .topLeft ? .topLeft : .topRight,directions:.all)}
            return .crosshair
        }
        private var inside=false
        func shape() {if inside {cursor.set()}}
        private static let invisible=NSCursor(image:NSImage(size:NSSize(width:16,height:16)),hotSpot:.zero)
        var useMouse=false { didSet {
            if oldValue != useMouse {
                releaseHeld()
                pointer=nil
                window?.invalidateCursorRects(for:self)
                cursor.set()
            }
        }}
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let area { removeTrackingArea(area) }
            let tracking=NSTrackingArea(rect:.zero,options:[.activeInKeyWindow,.inVisibleRect,.mouseMoved,.mouseEnteredAndExited,.cursorUpdate],owner:self)
            area=tracking
            addTrackingArea(tracking)
        }
        override func cursorUpdate(with event:NSEvent) {
            inside=true
            cursor.set()
        }
        override func mouseExited(with event:NSEvent) {
            releaseHeld()
            inside=false
            NSCursor.arrow.set()
        }
        override func mouseMoved(with event:NSEvent) {
            guard guestMouse,window?.isKeyWindow==true else {return}
            inside=true
            cursor.set()
            follow(event)
        }
        // Keep the pointer in HarmonyOS under the Mac's own.
        private func follow(_ event:NSEvent) {
            guard bounds.width>0,bounds.height>0,let screen=session?.screenSize else {return}
            let p=convert(event.locationInWindow,from:nil)
            let end=CGPoint(x:screen.width-1,y:screen.height-1)
            let to=CGPoint(x:min(end.x,(max(0,p.x/bounds.width)*screen.width).rounded(.down)),
                           y:min(end.y,(max(0,p.y/bounds.height)*screen.height).rounded(.down)))
            // It follows exactly, so it is placed only once. That takes it through a
            // corner. Pushing past an edge that the Mac's pointer has reached costs
            // nothing, as HarmonyOS stops it there.
            if let from=pointer {
                func past(_ at:CGFloat,_ end:CGFloat)->Int { at<=0 ? -64 : at>=end ? 64 : 0 }
                var x=Int(to.x-from.x),y=Int(to.y-from.y)
                if x != 0 || y != 0 {
                    x+=past(to.x,end.x);y+=past(to.y,end.y)
                    session?.send("mouse 0 \(x) \(y)")
                }
            } else {
                session?.send("mouse 3 \(Int(to.x)) \(Int(to.y))")
            }
            pointer=to
        }
        private func button(_ i:Int,_ down:Bool) {
            if down { buttons.insert(i) } else if buttons.remove(i)==nil {return}
            session?.send("mouse 1 \(i) \(down ? 1:0)")
        }
        override func rightMouseDown(with event:NSEvent){if guestMouse {follow(event);button(1,true)}}
        override func rightMouseUp(with event:NSEvent){button(1,false)}
        override func rightMouseDragged(with event:NSEvent){mouseMoved(with:event)}
        override var acceptsFirstResponder:Bool {true}
        override var isFlipped:Bool {true}
        override func viewDidMoveToWindow() {
            NotificationCenter.default.removeObserver(self)
            if let window {
                NotificationCenter.default.addObserver(self,selector:#selector(releaseHeld),
                    name:NSWindow.didResignKeyNotification,object:window)
            }
        }
        @objc func releaseHeld(){
            for i in Array(buttons) {button(i,false)}
            if useMouse {NSCursor.arrow.set()}
            for code in pressed {
                if let key=evKeys[code]{ session?.send("key \(key) 0") }
            }
            pressed.removeAll()
            if active { session?.send("lift"); active=false }
        }
        override func resignFirstResponder()->Bool {releaseHeld();return true}
        func deliver(_ event:NSEvent,_ down:Bool){
            let code=event.keyCode
            guard let k=evKeys[code], k<249 else{return}
            if down {pressed.insert(code)} else {pressed.remove(code)}
            session?.send("key \(k) \(down ? 1:0)")
        }
        override func keyDown(with event:NSEvent){if !event.isARepeat {deliver(event,true)}}
        override func keyUp(with event:NSEvent){deliver(event,false)}
        override func flagsChanged(with event:NSEvent){deliver(event,!pressed.contains(event.keyCode))}
        private func contact(_ event:NSEvent){
            let p=convert(event.locationInWindow,from:nil)
            guard bounds.width>0,bounds.height>0 else{return}
            func unit(_ pos:CGFloat,_ size:CGFloat)->Int { Int(max(0,min(1,pos/size))*32767) }
            session?.send("point \(unit(p.x,bounds.width)) \(unit(p.y,bounds.height))")
        }
        override func mouseDown(with event:NSEvent){
            window?.makeFirstResponder(self)
            if guestMouse {
                follow(event)
                button(0,true)
                return
            }
            active=true
            contact(event)
        }
        override func mouseDragged(with event:NSEvent){if guestMouse {mouseMoved(with:event)} else if active {contact(event)}}
        override func mouseUp(with event:NSEvent){button(0,false);if active {session?.send("lift");active=false}}
        override func scrollWheel(with event:NSEvent){
            if guestMouse {
                // HarmonyOS scrolls half a point per step. macOS sends the momentum
                // after the fingers have left the trackpad, too.
                let unit:CGFloat=event.hasPreciseScrollingDeltas ? 1.9 : 40
                scrolled.x-=event.scrollingDeltaX*unit
                scrolled.y+=event.scrollingDeltaY*unit
                // It rounds very small steps away.
                let last=event.phase == .ended || event.momentumPhase == .ended
                let y=abs(scrolled.y)>=3 || last ? Int(max(-2400,min(2400,scrolled.y))) : 0
                let x=abs(scrolled.x)>=3 || last ? Int(max(-2400,min(2400,scrolled.x))) : 0
                scrolled.y-=CGFloat(y);scrolled.x-=CGFloat(x)
                if x != 0 || y != 0 {session?.send("mouse 2 \(y) \(x)")}
                return
            }
            guard !active,abs(event.scrollingDeltaY)>0, event.timestamp-lastScroll>0.17,
                  bounds.width>0,bounds.height>0 else{return}
            lastScroll=event.timestamp
            let p=convert(event.locationInWindow,from:nil)
            let x=max(0.02,min(0.98,p.x/bounds.width))
            let y=max(0.15,min(0.85,p.y/bounds.height))
            let delta:CGFloat=event.scrollingDeltaY>0 ? 0.12 : -0.12
            session?.swipe(from:CGPoint(x:x,y:y),to:CGPoint(x:x,y:y+delta),duration:0.12)
        }
    }
}
