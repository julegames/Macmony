"""Connect the desktop guest's fourth virtual input slot to the local display."""
from pathlib import Path
p=Path('ios/guest/host.cc')
s=p.read_text()
marker="switch(k){ case 'T':"
assert s.count(marker)==1
p.write_text(s.replace(marker,r'''switch(k){
    case 'M': {
        std::lock_guard<std::mutex> guard(im);
        if(conf.get("device.model")!="HAD-W24") return;
        if(input[3]<0) {
            input[3]=input_device(3,"msh mouse","PROP=0\nEV=7\nKEY=70000 0 0 0 0\nREL=143\n");
            if(input[3]>=0) { usleep(1200000); app_event("pointer ready"); }
        }
        if(input[3]<0 || sscanf(r,"%d %d %d",&a,&b,&c)!=3) return;
        // How HarmonyOS turns mouse steps into pixels, measured: a step that comes
        // behind two others moves dpi*0.00379 pixels, or 1.75 times that when they
        // were small. So each movement has two small ones in front, to and fro.
        static const double jump=conf.num("dpi",160)*0.00379, step=jump*1.75;
        static double restx, resty;
        std::vector<Ev> e; timespec t; clock_gettime(CLOCK_MONOTONIC,&t);
        auto move=[&](int x,int y){
            if(x)e.push_back({t.tv_sec,t.tv_nsec/1000,EV_REL,REL_X,x});
            if(y)e.push_back({t.tv_sec,t.tv_nsec/1000,EV_REL,REL_Y,y});
            e.push_back({t.tv_sec,t.tv_nsec/1000,0,0,0});
        };
        if(a==0 && b>=-8192 && b<=8192 && c>=-8192 && c<=8192) { // by b, c pixels
            restx+=b/step; resty+=c/step;
            const int x=(int)restx, y=(int)resty;
            restx-=x; resty-=y;
            if(x || y) { move(1,0); move(-1,0); move(x,y); }
        }
        if(a==3 && b>=0 && b<=8192 && c>=0 && c<=8192) { // to pixel b, c
            restx=resty=0;
            move(-16384,-16384); move(-16384,-16384);
            move((int)(b/jump+.5),(int)(c/jump+.5));
        }
        if(!e.empty())(void)!write(input[3],e.data(),e.size()*sizeof(Ev));
        if(a==1 && b>=0 && b<3 && (c==0 || c==1))tell(3,{{EV_KEY,BTN_LEFT+b,c}});
        // Scroll by b up and c to the right, in half pixels at 160 dpi. 120 are a
        // wheel's click. See the quirk below.
        if(a==2 && b>=-2400 && b<=2400 && c>=-2400 && c<=2400)
            tell(3,{{EV_REL,b?REL_WHEEL:REL_HWHEEL,b?b:c},{EV_REL,REL_HWHEEL,b?c:0}});
        return;
    }
    case 'T':'''))

# HarmonyOS opens a new device as soon as its file appears, and the file's last
# permission bits tell it the kind. Setting them afterwards lost the mouse at times.
p=Path('ios/guest/prepare.cc')
s=p.read_text()
late='mkfifo(p.c_str(),0600); chmod(p.c_str(),(mode_t)(01660|n));'
assert s.count(late)==1
p.write_text(s.replace(late,'mkfifo(p.c_str(),(mode_t)(01660|n)); chmod(p.c_str(),(mode_t)(01660|n));'))

# libinput holds back the first half click of a wheel, which is felt on a
# trackpad. A "scroll point" sends its wheel steps as continuous movement, and
# MOUSE_DPI makes one step an eighth of a degree.
p=Path('ios/guest/prepare.cc')
s=p.read_text()
node='"\\nDEVNAME=input/event"+N+"\\n"'
assert s.count(node)==1
p.write_text(s.replace(node,node+'+(n==3?"MOUSE_DPI=8000@1000\\n":"")'))
p=Path('ios/guest/desktop.inc')
s=p.read_text()
start='static void macmony_pc_drivers() {\n'
assert s.count(start)==1
p.write_text(s.replace(start,start+'''    write_file(gen("sys_prod/etc/libinput/quirks/local-overrides.quirks"),
        "[Macmony mouse]\\nMatchName=msh mouse\\nModelLenovoScrollPoint=1\\n");
'''))
