"""Connect the desktop guest's fourth virtual input slot to the local display."""
from pathlib import Path
p=Path('ios/guest/host.cc')
s=p.read_text()
s='#include <cmath>\n#include <map>\n#define MACMONY_STEP 0.00379 // pixels for a step at one dot per inch, measured\n'+s
order="static void order(const std::string&l){"
assert s.count(order)==1
s=s.replace(order,r'''
// The Mac draws the pointer, which is ahead of any picture from here. It gets
// HarmonyOS's own images for that, and HarmonyOS gets empty ones instead. It still
// tells which shape it wants.
static std::atomic<uint64_t> shape_asked{0};
static const std::string shape_none="<svg width=\"40px\" height=\"40px\" viewBox=\"0 0 40 40\" version=\"1.1\" xmlns=\"http://www.w3.org/2000/svg\"></svg>\n";
static std::map<int,std::string> shape_images;
static const struct {const char*name; int id;} shape_names[]={
    {"East",1},{"West",2},{"South",3},{"North",4},{"West_East",5},{"North_South",6},{"North_East",7},
    {"North_West",8},{"South_East",9},{"South_West",10},{"North_East_South_West",11},
    {"North_West_South_East",12},{"Cross",13},{"Copy",14},{"Forbid",15},{"Hand_Grabbing",17},
    {"Hand_Open",18},{"Hand_Pointing",19},{"Help",20},{"Move",21},{"Resize_Left_Right",22},
    {"Resize_Up_Down",23},{"Text_Cursor",26},{"Zoom_In",27},{"Zoom_Out",28},
    {"Horizontal_Text_Cursor",39},{"Cursor_Cross",40},{"Default",0}};
static void shape_send() {
    static const char digits[]="ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    for(auto&[id,image]:shape_images) {
        std::string text="shape "+std::to_string(id)+" ";
        for(size_t i=0;i<image.size();i+=3) {
            uint32_t v=0;
            for(size_t j=0;j<3;j++)v=v<<8|(i+j<image.size()?(uint8_t)image[i+j]:0);
            for(size_t j=0;j<4;j++)text+=i+j<=image.size()?digits[v>>(18-6*j)&63]:'=';
        }
        line(text+"\n");
    }
}
static bool shape_hide() {
    const std::string at=ROOT "/data/service/el1/public/multimodalinput/mouse_icon/";
    struct stat s;
    if(stat((at+"Default.svg").c_str(),&s))return false;
    for(auto&[name,id]:shape_names) {
        const std::string file=at+name+".svg";
        if(stat(file.c_str(),&s) || s.st_size==(off_t)shape_none.size())continue;
        const std::string image=read_file(file);
        // Still being unpacked: the next round takes it.
        if(image.find("</svg>")==image.npos)continue;
        shape_images[id]=image;
        if(!write_file(file,shape_none,0644))return false;
    }
    return true;
}
static void shape_watch() {
    // HarmonyOS unpacks the images when it starts and keeps the first one it reads.
    while(input[3]<0) {shape_hide(); usleep(20000);}
    size_t sent=0;
    int told=-2;
    for(;;usleep(60000)) {
        if(sent!=shape_images.size()) {sent=shape_images.size(); shape_send();}
        if(ms()-shape_asked>600 || stopping || !shape_hide())continue;
        const std::string d=result("hidumper -s MultimodalInput -a -c 2>/dev/null",true,2000);
        auto at=d.find("currentMouseStyle");
        int size,color,shape,skip,pid,who,seen;
        if(at==d.npos || sscanf(d.c_str()+at,"currentMouseStyle | %d | %d | %d",&size,&color,&shape)!=3)continue;
        // An app may hide it, a game or a film for example.
        at=d.find("hasDisplay");
        if(at!=d.npos)at=d.find("\n|",at);
        if(at!=d.npos && sscanf(d.c_str()+at," | %d | %d | %d | %d | %d",&skip,&skip,&skip,&skip,&pid)==5)
            for(auto i=d.find("Visible Info");i!=d.npos;i=d.find("\n|",i+1))
                if(sscanf(d.c_str()+i," | %d | %d",&who,&seen)==2 && who==pid && !seen)shape=-1;
        if(shape!=told)app_event("cursor %d",told=shape);
    }
}
'''+order)
marker="switch(k){ case 'T':"
assert s.count(marker)==1
p.write_text(s.replace(marker,r'''switch(k){
    case 'M': {
        std::lock_guard<std::mutex> guard(im);
        if(conf.get("device.model")!="HAD-W24") return;
        shape_asked=ms();
        if(input[3]<0) {
            input[3]=input_device(3,"msh mouse","PROP=0\nEV=7\nKEY=70000 0 0 0 0\nREL=143\n");
            if(input[3]>=0) { usleep(1200000); app_event("pointer ready"); }
        }
        if(input[3]<0 || sscanf(r,"%d %d %d",&a,&b,&c)!=3) return;
        // desktop.inc makes a step move the pointer by the same distance at any speed.
        // Keep what is less than a step, so that nothing is ever lost.
        static const double step=conf.num("dpi",160)*MACMONY_STEP;
        static double restx, resty;
        std::vector<Ev> e; timespec t; clock_gettime(CLOCK_MONOTONIC,&t);
        auto move=[&](int x,int y){
            if(!x && !y)return;
            if(x)e.push_back({t.tv_sec,t.tv_nsec/1000,EV_REL,REL_X,x});
            if(y)e.push_back({t.tv_sec,t.tv_nsec/1000,EV_REL,REL_Y,y});
            e.push_back({t.tv_sec,t.tv_nsec/1000,0,0,0});
        };
        auto by=[&](double x,double y){
            restx+=x/step; resty+=y/step;
            const int stepsx=(int)std::lround(restx), stepsy=(int)std::lround(resty);
            restx-=stepsx; resty-=stepsy;
            move(stepsx,stepsy);
        };
        if(a==0 && b>=-8192 && b<=8192 && c>=-8192 && c<=8192)by(b,c); // by b, c pixels
        if(a==3 && b>=0 && b<=8192 && c>=0 && c<=8192) { // to pixel b, c, by way of the corner
            restx=resty=0;
            move(-16384,-16384); move(-16384,-16384);
            by(b,c);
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

p=Path('ios/guest/host.cc')
s=p.read_text()
hello='app_event("hello 1");'
assert s.count(hello)==1
p.write_text(s.replace(hello,hello+' if(conf.get("device.model")=="HAD-W24")std::thread(shape_watch).detach();'))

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
