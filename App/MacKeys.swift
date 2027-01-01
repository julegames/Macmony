import Foundation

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

/// Turns the shortcuts of a Mac into those of HarmonyOS, which follows Windows:
/// ⌘C is Ctrl+C there, ⌘← is Home and ⌥← is Ctrl+←. ⌃⌘ and a key is for
/// HarmonyOS's own shortcuts with the system key, and so is ⌘ alone.
///
/// ⌘ and ⌥ only reach HarmonyOS once it is clear what they are for, as letting go
/// of them alone means something there. Keys go in by macOS's codes and out by Linux's.
struct MacKeys {
    enum Output:Equatable {
        case key(Int,Bool)
        /// HarmonyOS is about to paste.
        case paste
        /// HarmonyOS has copied something of its own.
        case copied
    }
    static let control=29,shift=42,option=56,system=125
    private static let controls:Set=[29,97],shifts:Set=[42,54],options:Set=[56,100],commands:Set=[125,126]
    private static let home=102,end=107,left=105,right=106,tab=15,redo=21

    /// What is held on the Mac, and what HarmonyOS believes is held.
    private var held=Set<Int>()
    private var sent=Set<Int>()
    private var pressed=[UInt16:Int]()
    /// ⌘ as Ctrl, and ⌥ as Alt, until they are let go.
    private var asControl=false,asAlt=false
    private var aloneSince:TimeInterval?

    private var command:Bool {!held.isDisjoint(with:Self.commands)}
    private var alt:Bool {!held.isDisjoint(with:Self.options)}
    private var wanted:Set<Int> {
        var s=held.intersection(Self.controls.union(Self.shifts))
        if asControl {s.insert(Self.control)}
        if asAlt {s.formUnion(held.intersection(Self.options))}
        return s
    }

    private mutating func hold(_ keys:Set<Int>)->[Output] {
        let up=sent.subtracting(keys).sorted(),down=keys.subtracting(sent).sorted()
        sent=keys
        return up.map {.key($0,false)}+down.map {.key($0,true)}
    }

    /// The modifiers that are held now, by their Linux codes.
    mutating func modifiers(_ now:Set<Int>,at time:TimeInterval)->[Output] {
        guard now != held else {return []}
        let before=command
        held=now
        if command && !before {aloneSince=now.isSubset(of:Self.commands) ? time : nil}
        else if command {aloneSince=nil}
        if !command {asControl=false}
        if !alt {asAlt=false}
        var out=hold(wanted)
        if before && !command {
            if let since=aloneSince,time-since<0.3 {out+=[.key(Self.system,true),.key(Self.system,false)]}
            aloneSince=nil
        }
        return out
    }

    mutating func down(_ code:UInt16,repeated:Bool=false)->[Output] {
        aloneSince=nil
        guard let key=evKeys[code],key>0,key<249 else {return []}
        if command {
            // macOS does not tell when a key is let go while ⌘ is held.
            let (with,use)=shortcut(code,key)
            asControl=with.contains(Self.control)
            var out=hold(with)
            let ctrl=with.subtracting(Self.shifts)==[Self.control]
            if ctrl && code==9 {out.append(.paste)}
            out+=[.key(use,true),.key(use,false)]
            if ctrl && (code==8 || code==7) {out.append(.copied)}
            return out
        }
        // HarmonyOS repeats keys by itself.
        guard !repeated,pressed[code]==nil else {return []}
        var out:[Output]
        if alt && [123,124,51,117].contains(code) {
            // By word: move, and delete.
            out=hold(held.intersection(Self.shifts).union([Self.control]))
        } else {
            if alt {asAlt=true}
            out=hold(wanted)
            let ctrl = !sent.isDisjoint(with:Self.controls) && !alt
            if ctrl && code==9 {out.append(.paste)}
            if ctrl && (code==8 || code==7) {
                pressed[code]=key
                return out+[.key(key,true),.copied]
            }
        }
        pressed[code]=key
        return out+[.key(key,true)]
    }

    mutating func up(_ code:UInt16)->[Output] {
        pressed.removeValue(forKey:code).map {[.key($0,false)]} ?? []
    }

    /// A click. ⌘ adds to a selection or opens a link in a new tab.
    mutating func click()->[Output] {
        aloneSince=nil
        if command {asControl=true}
        if alt {asAlt=true}
        return hold(wanted)
    }

    /// One of Macmony's own shortcuts was used.
    mutating func ignore() {aloneSince=nil}

    mutating func reset()->[Output] {
        let out=pressed.values.sorted().map {Output.key($0,false)}+hold([])
        self=MacKeys()
        return out
    }

    private func shortcut(_ code:UInt16,_ key:Int)->(Set<Int>,Int) {
        let shift=held.intersection(Self.shifts),extra=shift.union(held.intersection(Self.options))
        if !held.isDisjoint(with:Self.controls) {return (extra.union([Self.system]),key)}
        switch code {
        case 123:return (shift,Self.home)
        case 124:return (shift,Self.end)
        case 126:return (shift.union([Self.control]),Self.home)
        case 125:return (shift.union([Self.control]),Self.end)
        // ⌘[ and ⌘] go back and forward, with ⇧ through the tabs.
        case 33:return shift.isEmpty ? ([Self.option],Self.left) : (shift.union([Self.control]),Self.tab)
        case 30:return shift.isEmpty ? ([Self.option],Self.right) : ([Self.control],Self.tab)
        // Ctrl+Shift+Z undoes once more in some of HarmonyOS's own apps.
        case 6 where !shift.isEmpty:return ([Self.control],Self.redo)
        default:return (extra.union([Self.control]),key)
        }
    }
}
