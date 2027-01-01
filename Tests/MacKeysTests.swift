import Foundation

@main struct MacKeysTests {
    static var failed=0
    static func text(_ out:[MacKeys.Output])->String {
        let names=[29:"ctrl",97:"rctrl",42:"shift",54:"rshift",56:"alt",125:"sys",102:"home",107:"end",105:"left",106:"right",15:"tab",14:"back",46:"c",47:"v",45:"x",44:"z",21:"y",30:"a",32:"d"]
        return out.map { o in
            switch o {
            case .key(let k,let down):return (down ? "+" : "-")+(names[k] ?? String(k))
            case .paste:return "paste"
            case .copied:return "copied"
            }
        }.joined(separator:" ")
    }
    static func check(_ what:String,_ out:[MacKeys.Output],_ want:String) {
        let got=text(out)
        if got != want {failed+=1; print("FAILED \(what): \(got), expected \(want)")}
    }
    static func main() {
        var k=MacKeys()
        check("command waits",k.modifiers([125],at:0),"")
        check("copy",k.down(8),"+ctrl +c -c copied")
        check("then paste",k.down(9),"paste +v -v")
        check("held paste repeats",k.down(9,repeated:true),"paste +v -v")
        check("line start",k.down(123),"-ctrl +home -home")
        check("release after use",k.modifiers([],at:5),"")
        check("select to line end",k.modifiers([125,42],at:6)+k.down(124),"+shift +end -end")
        check("redo",k.down(6),"-shift +ctrl +y -y")
        check("release both",k.modifiers([],at:7),"-ctrl")
        check("right command",k.modifiers([126],at:8)+k.down(0)+k.modifiers([],at:9),"+ctrl +a -a -ctrl")
        check("command alone",k.modifiers([125],at:10)+k.modifiers([],at:10.1),"+sys -sys")
        check("command held alone",k.modifiers([125],at:11)+k.modifiers([],at:12),"")
        check("macOS took the key",k.modifiers([125],at:13)+k.modifiers([125,42],at:13.1)+k.modifiers([125],at:13.15)+k.modifiers([],at:13.2),"+shift -shift")
        check("system shortcut",k.modifiers([29],at:14)+k.modifiers([29,125],at:14.1)+k.down(2)+k.modifiers([],at:15),"+ctrl -ctrl +sys +d -d -sys")
        check("word left",k.modifiers([56],at:16)+k.down(123)+k.up(123)+k.modifiers([],at:17),"+ctrl +left -left -ctrl")
        check("option and a letter",k.modifiers([56],at:18)+k.down(0)+k.up(0)+k.modifiers([],at:19),"+alt +a -a -alt")
        check("option alone",k.modifiers([56],at:20)+k.modifiers([],at:20.1),"")
        check("command click",k.modifiers([125],at:21)+k.click()+k.modifiers([],at:21.1),"+ctrl -ctrl")
        check("back",k.modifiers([125],at:22)+k.down(33)+k.modifiers([],at:23),"+alt +left -left -alt")
        check("previous tab",k.modifiers([125,42],at:24)+k.down(33)+k.modifiers([],at:25),"+shift +ctrl +tab -tab -ctrl -shift")
        check("next tab",k.modifiers([125,42],at:26)+k.down(30)+k.modifiers([],at:27),"+shift -shift +ctrl +tab -tab -ctrl")
        check("control still works",k.modifiers([29],at:28)+k.down(9)+k.up(9)+k.modifiers([],at:29),"+ctrl paste +v -v -ctrl")
        check("plain key",k.down(0)+k.down(0,repeated:true)+k.up(0),"+a -a")
        check("lost focus",k.modifiers([42],at:30)+k.down(0)+k.reset(),"+shift +a -a -shift")
        check("nothing left",k.reset(),"")
        if failed>0 {exit(1)}
        print("Mac shortcuts: all passed")
    }
}
