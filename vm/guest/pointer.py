"""Connect the desktop guest's pointer, keyboard, and virtual touchpad to the local display."""
from pathlib import Path

# ---- ios/guest/host.cc ----
p = Path('ios/guest/host.cc')
s = p.read_text()

s = (
    '#include <cmath>\n'
    '#include <map>\n'
    '#include <linux/uinput.h>\n'
    '#include <sys/sysmacros.h>\n'
    '#include <sys/uio.h>\n'
    'extern int touchpad_fd;\n'
    'extern "C" void screen_vsync_sync(uint32_t phase_ns, uint32_t period_ns) __attribute__((weak));\n'
    + s
)

# Remove the 1.2 s lazy keyboard creation sleep (keyboard is created eagerly in prepare.cc).
kb_sleep = 'usleep(1200000); /* HarmonyOS has to see it first */'
assert s.count(kb_sleep) == 1
s = s.replace(kb_sleep, '')

# Promote listen_app() to SCHED_RR (urgent) so control/fallback input never waits on CFS ticks.
listen_hdr = 'static void listen_app(){ std::string s;'
assert s.count(listen_hdr) == 1
s = s.replace(listen_hdr, 'static void listen_app(){ urgent((pid_t)syscall(SYS_gettid)); std::string s;')

# Announce pointer ready immediately when the desktop reaches running state.
state_running = 'app_event("state running");'
assert s.count(state_running) == 1
s = s.replace(
    state_running,
    state_running + ' if(conf.get("device.model")=="HAD-W24" && input[3]>=0){ pointer_announced=true; app_event("pointer ready"); shape_poke(); }'
)

order = "static void order(const std::string&l){"
assert s.count(order) == 1
s = s.replace(order, r'''
static std::atomic<int> inp{-1};
static std::atomic<bool> pointer_announced{false};

// The Mac draws the pointer, which is ahead of any picture from here. It gets
// HarmonyOS's own images for that, and HarmonyOS gets empty ones instead. It still
// tells which shape it wants, observed without forking via process_vm_readv.
static std::mutex shape_mu;
static std::condition_variable shape_cv;
static std::atomic<uint64_t> shape_asked{0};
static void shape_poke() {
    shape_asked.store(ms(), std::memory_order_relaxed);
    shape_cv.notify_one();
}

static const std::string shape_none="<svg width=\"40px\" height=\"40px\" viewBox=\"0 0 40 40\" version=\"1.1\" xmlns=\"http://www.w3.org/2000/svg\"></svg>\n";
static std::map<int,std::string> shape_images;
static const struct {const char*name; int id;} shape_names[]={
    {"East",1},{"West",2},{"South",3},{"North",4},{"West_East",5},{"North_South",6},{"North_East",7},
    {"North_West",8},{"South_East",9},{"South_West",10},{"North_East_South_West",11},
    {"North_West_South_East",12},{"Cross",13},{"Copy",14},{"Forbid",15},{"Hand_Grabbing",17},
    {"Hand_Open",18},{"Hand_Pointing",19},{"Help",20},{"Move",21},{"Resize_Left_Right",22},
    {"Resize_Up_Down",23},{"Text_Cursor",26},{"Zoom_In",27},{"Zoom_Out",28},
    {"Horizontal_Text_Cursor",39},{"Cursor_Cross",40},{"Default",0}};
static bool shapes_done=false;
static int shapes_clean_passes=0;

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
    if(shapes_done) return true;
    const std::string at=ROOT "/data/service/el1/public/multimodalinput/mouse_icon/";
    struct stat st;
    if(stat((at+"Default.svg").c_str(),&st)) return false;
    bool pending=false;
    for(auto&[name,id]:shape_names) {
        const std::string file=at+name+".svg";
        if(stat(file.c_str(),&st)) continue;
        if(st.st_size==(off_t)shape_none.size()) continue;
        pending=true;
        const std::string image=read_file(file);
        // Still being unpacked: the next round takes it.
        if(image.find("</svg>")==image.npos) continue;
        shape_images[id]=image;
        if(!write_file(file,shape_none,0644)) return false;
    }
    if(!pending && up) {
        if(++shapes_clean_passes>=3) shapes_done=true;
    } else {
        shapes_clean_passes=0;
    }
    return true;
}

// Verified offsets in HAD-W24 7.0.0.105 (PT_LOAD vaddr 0, ADDR_NO_RANDOMIZE):
//   libcursor_drawing_adapter.z.so:
//     IPointerDrawingManager::GetInstance() guard @ +0x919f0, singleton @ +0x90f60
//     currentMouseStyle {size, color, id}   @ singleton + 0x134..0x13c
//   libmmi-server.z.so:
//     PointerDeviceManager::GetInstance()   guard @ +0x3d4c90, singleton @ +0x3df8f8
//     cursorVisible (uint8_t)               @ singleton + 0x6
static constexpr uintptr_t CDA_GUARD_OFF = 0x919f0;
static constexpr uintptr_t CDA_STYLE_OFF = 0x90f60 + 0x134;
static constexpr uintptr_t MMI_GUARD_OFF = 0x3d4c90;
static constexpr uintptr_t MMI_VIS_OFF   = 0x3df8f8 + 0x6;

static pid_t find_mmi_pid(pid_t cached) {
    if(cached>0 && read_file("/proc/"+std::to_string(cached)+"/comm")=="multimodalinput\n")
        return cached;
    for(auto&p:list_dir("/proc")) {
        if(!isdigit((unsigned char)p[0])) continue;
        if(read_file("/proc/"+p+"/comm")=="multimodalinput\n") return (pid_t)atoi(p.c_str());
    }
    return -1;
}

static bool find_mmi_bases(pid_t pid, uintptr_t& cda_base, uintptr_t& mmi_base) {
    cda_base=0; mmi_base=0;
    std::string maps=read_file("/proc/"+std::to_string(pid)+"/maps");
    for(size_t i=0;i<maps.size();) {
        size_t e=maps.find('\n',i);
        if(e==maps.npos) e=maps.size();
        std::string row=maps.substr(i,e-i);
        i=e+1;
        unsigned long long start=0,end=0,off=0;
        char perms[8]={};
        if(sscanf(row.c_str(),"%llx-%llx %7s %llx",&start,&end,perms,&off)!=4) continue;
        if(off!=0) continue;
        if(!cda_base && row.find("/libcursor_drawing_adapter.z.so")!=row.npos) cda_base=(uintptr_t)start;
        if(!mmi_base && row.find("/libmmi-server.z.so")!=row.npos) mmi_base=(uintptr_t)start;
        if(cda_base && mmi_base) break;
    }
    return cda_base!=0;
}

static bool read_mmi_cursor(int mem_fd, uintptr_t cda_base, uintptr_t mmi_base,
                            int32_t style[3], uint8_t& vis, bool& has_vis, bool& dead, int& out_err) {
    dead=false; has_vis=false; vis=1; out_err=0;
    if(mem_fd<0 || !cda_base) { out_err=EBADF; return false; }
    uint8_t cda_guard=0;
    if(pread(mem_fd,&cda_guard,1,(off_t)(cda_base+CDA_GUARD_OFF))!=1) {
        out_err=errno;
        if(out_err==ESRCH || out_err==EIO || out_err==EFAULT || out_err==EBADF) dead=true;
        return false;
    }
    if(!(cda_guard&1)) { out_err=EAGAIN; return false; }
    if(pread(mem_fd,style,12,(off_t)(cda_base+CDA_STYLE_OFF))!=12) {
        out_err=errno;
        if(out_err==ESRCH || out_err==EIO || out_err==EFAULT || out_err==EBADF) dead=true;
        return false;
    }
    if(mmi_base) {
        uint8_t mmi_guard=0, vis_byte=1;
        if(pread(mem_fd,&mmi_guard,1,(off_t)(mmi_base+MMI_GUARD_OFF))==1 && (mmi_guard&1) &&
           pread(mem_fd,&vis_byte,1,(off_t)(mmi_base+MMI_VIS_OFF))==1) {
            has_vis=true;
            vis=vis_byte&1;
        }
    }
    return true;
}

static bool query_hidumper_cursor(int& out_size, int& out_color, int& out_shape, bool& out_hidden) {
    const std::string d=result("hidumper -s MultimodalInput -a -c 2>/dev/null",true,2000);
    auto at=d.find("currentMouseStyle");
    int size=0,color=0,shape=0,skip=0,pid=0,who=0,seen=1;
    if(at==d.npos || sscanf(d.c_str()+at,"currentMouseStyle | %d | %d | %d",&size,&color,&shape)!=3)
        return false;
    bool hidden=false;
    at=d.find("hasDisplay");
    if(at!=d.npos) at=d.find("\n|",at);
    if(at!=d.npos && sscanf(d.c_str()+at," | %d | %d | %d | %d | %d",&skip,&skip,&skip,&skip,&pid)==5)
        for(auto i=d.find("Visible Info");i!=d.npos;i=d.find("\n|",i+1))
            if(sscanf(d.c_str()+i," | %d | %d",&who,&seen)==2 && who==pid && !seen) hidden=true;
    out_size=size; out_color=color; out_shape=shape; out_hidden=hidden;
    return true;
}

static void shape_watch() {
    // HarmonyOS unpacks the cursor SVGs at startup and keeps the first one it reads.
    while(!stopping && !up) { shape_hide(); usleep(20000); }
    size_t sent=0;
    int told=-2;
    enum { VERIFY=0, DIRECT=1, FALLBACK=2 } mode=VERIFY;
    pid_t mmi_pid=-1;
    int mem_fd=-1;
    uintptr_t cda_base=0, mmi_base=0;
    bool use_direct_vis=false;
    int verify_failures=0;
    uint64_t last_fallback_ms=0;
    auto reset_mem=[&] {
        if(mem_fd>=0) { close(mem_fd); mem_fd=-1; }
        mmi_pid=-1; cda_base=0; mmi_base=0;
    };

    while(!stopping) {
        bool hidden_ok=shape_hide();
        if(sent!=shape_images.size()) { sent=shape_images.size(); shape_send(); }
        // Once guest SVGs are hidden, emit default arrow immediately so host cursor is never invisible.
        if(hidden_ok && told==-2) { app_event("cursor 0"); told=0; }

        const uint64_t now=ms();
        const uint64_t asked=shape_asked.load(std::memory_order_relaxed);
        const bool active=(asked>0 && now-asked<=450);

        if(mode==DIRECT) {
            int32_t style[3]={};
            uint8_t vis=1;
            bool has_vis=false, dead=false;
            int rerr=0;
            if(read_mmi_cursor(mem_fd,cda_base,mmi_base,style,vis,has_vis,dead,rerr)) {
                int cur=(use_direct_vis && has_vis && !vis) ? -1 : style[2];
                if(cur>=-1 && cur<=256 && cur!=told) app_event("cursor %d",told=cur);
            } else if(dead) {
                reset_mem();
                mode=VERIFY; verify_failures=0;
            }
            if(active) {
                usleep(8000);
            } else {
                std::unique_lock<std::mutex> lk(shape_mu);
                shape_cv.wait_for(lk,std::chrono::milliseconds(500),[&]{
                    return stopping.load() || shape_asked.load(std::memory_order_relaxed)!=asked;
                });
            }
            continue;
        }

        if(mode==VERIFY) {
            if(active && hidden_ok) {
                pid_t p=find_mmi_pid(mmi_pid);
                if(p!=mmi_pid) {
                    reset_mem();
                    mmi_pid=p;
                    if(mmi_pid>0) mem_fd=open(("/proc/"+std::to_string(mmi_pid)+"/mem").c_str(),O_RDONLY|O_CLOEXEC);
                }
                int rerr=0;
                bool read_ok=false;
                int32_t style[3]={};
                uint8_t vis=1;
                bool has_vis=false, dead=false;
                if(mmi_pid>0 && mem_fd>=0 && (cda_base || find_mmi_bases(mmi_pid,cda_base,mmi_base))) {
                    read_ok=read_mmi_cursor(mem_fd,cda_base,mmi_base,style,vis,has_vis,dead,rerr);
                    if(dead) reset_mem();
                }
                // Always query hidumper during VERIFY so cursor shape updates work immediately
                // even before direct /proc/<pid>/mem read is verified or if it fails.
                if(now-last_fallback_ms>=200) {
                    last_fallback_ms=now;
                    int hs=0,hc=0,hid=0; bool hhid=false;
                    if(query_hidumper_cursor(hs,hc,hid,hhid)) {
                        int cur=hhid ? -1 : hid;
                        if(cur!=told) app_event("cursor %d",told=cur);
                        if(read_ok) {
                            int32_t style2[3]={}; uint8_t vis2=1; bool hv2=false, d2=false; int rerr2=0;
                            read_mmi_cursor(mem_fd,cda_base,mmi_base,style2,vis2,hv2,d2,rerr2);
                            const bool match=(style2[0]==hs && style2[1]==hc && style2[2]==hid) ||
                                             (style[0]==hs && style[1]==hc && style[2]==hid);
                            if(match) {
                                use_direct_vis=hv2 && ((vis2!=0)==(!hhid));
                                mode=DIRECT;
                                say("Macmony pointer: zero-fork /proc/mem cursor watch active (pid=%d, vis=%d)",
                                    (int)mmi_pid,(int)use_direct_vis);
                                continue;
                            }
                        }
                        if(++verify_failures>=6) {
                            say("Macmony pointer: direct cursor watch unavailable (pid=%d mem_fd=%d cda=%llx err=%d), using throttled hidumper",
                                (int)mmi_pid,mem_fd,(unsigned long long)cda_base,rerr);
                            reset_mem();
                            mode=FALLBACK;
                        }
                    }
                }
            } else if(active) {
                usleep(25000);
                continue;
            }
            std::unique_lock<std::mutex> lk(shape_mu);
            shape_cv.wait_for(lk,std::chrono::milliseconds(active?150:400),[&]{
                return stopping.load() || shape_asked.load(std::memory_order_relaxed)!=asked;
            });
            continue;
        }

        // Throttled hidumper fallback (only if /proc/<pid>/mem or firmware offsets ever fail).
        if(active && now-last_fallback_ms>=250) {
            last_fallback_ms=now;
            int hs=0,hc=0,hid=0; bool hhid=false;
            if(query_hidumper_cursor(hs,hc,hid,hhid)) {
                int cur=hhid ? -1 : hid;
                if(cur!=told) app_event("cursor %d",told=cur);
            }
        }
        std::unique_lock<std::mutex> lk(shape_mu);
        shape_cv.wait_for(lk,std::chrono::milliseconds(active?250:600),[&]{
            return stopping.load() || shape_asked.load(std::memory_order_relaxed)!=asked;
        });
    }
    reset_mem();
}

// ---- Exact 1:1 mouse + virtual touchpad gesture synthesizer (all called under `im`) ----
static int64_t restx256=0, resty256=0;
static double fb_scroll_x=0.0, fb_scroll_y=0.0;

static void ensure_mouse_locked() {
    if(conf.get("device.model")!="HAD-W24") return;
    if(input[3]<0) {
        input[3]=input_device(3,"msh mouse","PROP=0\nEV=7\nKEY=70000 0 0 0 0\nREL=143\n");
    }
    if(input[3]>=0 && !pointer_announced.exchange(true)) {
        app_event("pointer ready");
    }
}

static void mouse_emit_rel_locked(int dx, int dy) {
    if(input[3]<0 || (!dx && !dy)) return;
    std::vector<Ev> e;
    timespec t; clock_gettime(CLOCK_MONOTONIC,&t);
    if(dx) e.push_back({t.tv_sec,t.tv_nsec/1000,EV_REL,REL_X,dx});
    if(dy) e.push_back({t.tv_sec,t.tv_nsec/1000,EV_REL,REL_Y,dy});
    e.push_back({t.tv_sec,t.tv_nsec/1000,0,0,0});
    (void)!write(input[3],e.data(),e.size()*sizeof(Ev));
}

static void mouse_move_256_locked(int32_t dx256, int32_t dy256, uint32_t flags) {
    ensure_mouse_locked();
    if(input[3]<0) return;
    if(dx256<-8192*256 || dx256>8192*256 || dy256<-8192*256 || dy256>8192*256) return;
    // desktop.inc sets standard_ppi == dpi so 1 EV_REL count == 1.0 guest pixel.
    restx256+=dx256;
    resty256+=dy256;
    auto take=[](int64_t& r)->int {
        int s=(int)((r>=0 ? r+128 : r-128)/256);
        r-=(int64_t)s*256;
        return s;
    };
    int sx=take(restx256), sy=take(resty256);
    if((flags&1u) && dx256!=0) { restx256=0; sx+=(dx256<0 ? -64 : 64); }
    if((flags&2u) && dy256!=0) { resty256=0; sy+=(dy256<0 ? -64 : 64); }
    mouse_emit_rel_locked(sx,sy);
    shape_poke();
}

static void mouse_warp_locked(int32_t x, int32_t y) {
    ensure_mouse_locked();
    if(input[3]<0 || x<0 || x>8192 || y<0 || y>8192) return;
    restx256=0; resty256=0;
    std::vector<Ev> e;
    timespec t; clock_gettime(CLOCK_MONOTONIC,&t);
    auto push_move=[&](int mx, int my) {
        if(!mx && !my) return;
        if(mx) e.push_back({t.tv_sec,t.tv_nsec/1000,EV_REL,REL_X,mx});
        if(my) e.push_back({t.tv_sec,t.tv_nsec/1000,EV_REL,REL_Y,my});
        e.push_back({t.tv_sec,t.tv_nsec/1000,0,0,0});
    };
    push_move(-16384,-16384);
    push_move(-16384,-16384);
    push_move(x,y);
    if(!e.empty()) (void)!write(input[3],e.data(),e.size()*sizeof(Ev));
    shape_poke();
}

static void mouse_btn_locked(int btn, int down) {
    ensure_mouse_locked();
    if(input[3]<0 || btn<0 || btn>=3 || (down!=0 && down!=1)) return;
    tell(3,{{EV_KEY,BTN_LEFT+btn,down}});
    shape_poke();
}

static void mouse_wheel_locked(int dx, int dy) {
    ensure_mouse_locked();
    if(input[3]<0 || dx<-2400 || dx>2400 || dy<-2400 || dy>2400 || (!dx && !dy)) return;
    std::vector<Ev> e;
    timespec t; clock_gettime(CLOCK_MONOTONIC,&t);
    if(dy) e.push_back({t.tv_sec,t.tv_nsec/1000,EV_REL,REL_WHEEL,dy});
    if(dx) e.push_back({t.tv_sec,t.tv_nsec/1000,EV_REL,REL_HWHEEL,dx});
    e.push_back({t.tv_sec,t.tv_nsec/1000,0,0,0});
    (void)!write(input[3],e.data(),e.size()*sizeof(Ev));
}

// Virtual /dev/uinput touchpad gesture engine (160mm x 100mm @ 40 units/mm = 0..6400 x 0..4000,
// matching real MacBook Pro 16" / MateBook Pro dimensions for HarmonyOS CalcDynamicTouchpadGain).
static constexpr double TP_CX0 = 3200.0;
static constexpr double TP_CY0 = 2000.0;
static constexpr double TP_GAIN = 1.6 / 256.0;
static int tp_mode=0;       // 0=idle, 1=scroll, 2=pinch, 3=swipe3, 4=swipe4
static int tp_slots=0;
static int tp_track=0;
static double tp_cx=TP_CX0, tp_cy=TP_CY0;
static double tp_pend_x=0.0, tp_pend_y=0.0;
static double tp_r=400.0, tp_ang=0.0;

static void tp_write_locked(const std::vector<Ev>& e) {
    if(touchpad_fd<0 || e.empty()) return;
    (void)!write(touchpad_fd,e.data(),e.size()*sizeof(Ev));
}

static void tp_lift_all_locked() {
    if(touchpad_fd<0 || tp_slots<=0) { tp_mode=0; tp_slots=0; tp_pend_x=0.0; tp_pend_y=0.0; return; }
    std::vector<Ev> e;
    auto push=[&](uint16_t ty, uint16_t c, int32_t v){ e.push_back({0,0,ty,c,v}); };
    for(int s=0;s<tp_slots;s++) {
        push(EV_ABS,ABS_MT_SLOT,s);
        push(EV_ABS,ABS_MT_TRACKING_ID,-1);
    }
    push(EV_KEY,BTN_TOUCH,0);
    if(tp_slots==2) push(EV_KEY,BTN_TOOL_DOUBLETAP,0);
    else if(tp_slots==3) push(EV_KEY,BTN_TOOL_TRIPLETAP,0);
    else if(tp_slots==4) push(EV_KEY,BTN_TOOL_QUADTAP,0);
    push(EV_SYN,SYN_REPORT,0);
    tp_write_locked(e);
    tp_mode=0; tp_slots=0; tp_pend_x=0.0; tp_pend_y=0.0;
}

static void tp_begin_fingers_locked(int count, const int xs[4], const int ys[4], int new_mode) {
    if(tp_mode!=0) tp_lift_all_locked();
    std::vector<Ev> e;
    auto push=[&](uint16_t ty, uint16_t c, int32_t v){ e.push_back({0,0,ty,c,v}); };
    for(int s=0;s<count;s++) {
        push(EV_ABS,ABS_MT_SLOT,s);
        push(EV_ABS,ABS_MT_TRACKING_ID,(++tp_track)&0xffff);
        push(EV_ABS,ABS_MT_POSITION_X,xs[s]);
        push(EV_ABS,ABS_MT_POSITION_Y,ys[s]);
    }
    push(EV_ABS,ABS_X,xs[0]);
    push(EV_ABS,ABS_Y,ys[0]);
    push(EV_KEY,BTN_TOUCH,1);
    if(count==2) push(EV_KEY,BTN_TOOL_DOUBLETAP,1);
    else if(count==3) push(EV_KEY,BTN_TOOL_TRIPLETAP,1);
    else if(count==4) push(EV_KEY,BTN_TOOL_QUADTAP,1);
    push(EV_SYN,SYN_REPORT,0);
    tp_write_locked(e);
    tp_mode=new_mode; tp_slots=count;
}

static void tp_move_fingers_locked(int count, const int xs[4], const int ys[4]) {
    std::vector<Ev> e;
    auto push=[&](uint16_t ty, uint16_t c, int32_t v){ e.push_back({0,0,ty,c,v}); };
    for(int s=0;s<count;s++) {
        push(EV_ABS,ABS_MT_SLOT,s);
        push(EV_ABS,ABS_MT_POSITION_X,xs[s]);
        push(EV_ABS,ABS_MT_POSITION_Y,ys[s]);
    }
    push(EV_ABS,ABS_X,xs[0]);
    push(EV_ABS,ABS_Y,ys[0]);
    push(EV_SYN,SYN_REPORT,0);
    tp_write_locked(e);
}

static void tp_scroll_locked(int32_t dx256, int32_t dy256, uint32_t flags) {
    const uint32_t phase=flags&7u;
    if(touchpad_fd<0) {
        if(phase==3 || phase==4) { fb_scroll_x=0.0; fb_scroll_y=0.0; return; }
        const double scale=1.9/256.0;
        fb_scroll_x-=(double)dx256*scale;
        fb_scroll_y+=(double)dy256*scale;
        int sx=(int)std::clamp(std::trunc(fb_scroll_x),-2400.0,2400.0);
        int sy=(int)std::clamp(std::trunc(fb_scroll_y),-2400.0,2400.0);
        fb_scroll_x-=sx; fb_scroll_y-=sy;
        mouse_wheel_locked(sx,sy);
        return;
    }
    if(phase==3 || phase==4) {
        if(tp_mode==1) tp_lift_all_locked();
        return;
    }
    if(phase==1 || tp_mode!=1) {
        tp_cx=TP_CX0; tp_cy=TP_CY0;
        tp_pend_x=(double)dx256*TP_GAIN;
        tp_pend_y=(double)dy256*TP_GAIN;
        int xs[4]={(int)TP_CX0-320,(int)TP_CX0+320,0,0};
        int ys[4]={(int)TP_CY0,(int)TP_CY0,0,0};
        // Only place fingers down on phase 1 (defer initial delta to the first real-dt
        // phase 2 frame so libinput never computes a dt=2us velocity spike).
        tp_begin_fingers_locked(2,xs,ys,1);
        return;
    }
    // libinput throws away a jump, so what is too much for one frame waits for the next.
    tp_pend_x+=(double)dx256*TP_GAIN;
    tp_pend_y+=(double)dy256*TP_GAIN;
    const double step_x=std::clamp(tp_pend_x,-400.0,400.0);
    const double step_y=std::clamp(tp_pend_y,-400.0,400.0);
    tp_pend_x-=step_x; tp_pend_y-=step_y;
    if(step_x==0.0 && step_y==0.0) return;
    // The fingers may leave the pad. Only their movement counts, and one long swipe on
    // the Mac is longer than this pad: stopping at its edge would stop the page under
    // the user's fingers and leave no speed to fling it with.
    tp_cx+=step_x;
    tp_cy+=step_y;
    int cx=(int)std::lround(tp_cx), cy=(int)std::lround(tp_cy);
    int xs[4]={cx-320,cx+320,0,0};
    int ys[4]={cy,cy,0,0};
    tp_move_fingers_locked(2,xs,ys);
}

static void tp_pinch_locked(int32_t scale10k, int32_t rot1k, uint32_t flags) {
    if(touchpad_fd<0) return;
    const uint32_t phase=flags&7u;
    if(phase==3 || phase==4) {
        if(tp_mode==2) tp_lift_all_locked();
        return;
    }
    if(phase==1 || tp_mode!=2) {
        tp_r=400.0; tp_ang=0.0;
        int xs[4]={(int)TP_CX0-400,(int)TP_CX0+400,0,0};
        int ys[4]={(int)TP_CY0,(int)TP_CY0,0,0};
        tp_begin_fingers_locked(2,xs,ys,2);
        return;
    }
    if(scale10k==0 && rot1k==0) return;
    if(scale10k) tp_r=std::clamp(tp_r*(1.0+(double)scale10k/10000.0),120.0,1800.0);
    if(rot1k) tp_ang-=((double)rot1k/1000.0)*(3.14159265358979323846/180.0);
    double dx=tp_r*std::cos(tp_ang), dy=tp_r*std::sin(tp_ang);
    int xs[4]={(int)std::lround(TP_CX0-dx),(int)std::lround(TP_CX0+dx),0,0};
    int ys[4]={(int)std::lround(TP_CY0-dy),(int)std::lround(TP_CY0+dy),0,0};
    tp_move_fingers_locked(2,xs,ys);
}

static void tp_swipe_locked(uint16_t fingers, int32_t dx256, int32_t dy256, uint32_t flags) {
    if(touchpad_fd<0 || (fingers!=3 && fingers!=4)) return;
    const uint32_t phase=flags&7u;
    const int want=(fingers==3)?3:4;
    if(phase==3 || phase==4) {
        if(tp_mode==want) tp_lift_all_locked();
        return;
    }
    auto layout=[&](int cx, int cy, int xs[4], int ys[4]) {
        if(fingers==3) {
            xs[0]=cx-320; xs[1]=cx; xs[2]=cx+320;
            ys[0]=cy; ys[1]=cy; ys[2]=cy;
        } else {
            xs[0]=cx-420; xs[1]=cx-140; xs[2]=cx+140; xs[3]=cx+420;
            ys[0]=cy; ys[1]=cy; ys[2]=cy; ys[3]=cy;
        }
    };
    if(phase==1 || tp_mode!=want) {
        tp_cx=TP_CX0; tp_cy=TP_CY0;
        int xs[4]={}, ys[4]={};
        layout((int)TP_CX0,(int)TP_CY0,xs,ys);
        tp_begin_fingers_locked((int)fingers,xs,ys,want);
        return;
    }
    if(dx256==0 && dy256==0) return;
    tp_cx=std::clamp(tp_cx+std::clamp((double)dx256*TP_GAIN,-400.0,400.0),520.0,5880.0);
    tp_cy=std::clamp(tp_cy+std::clamp((double)dy256*TP_GAIN,-400.0,400.0),200.0,3800.0);
    int xs[4]={}, ys[4]={};
    layout((int)std::lround(tp_cx),(int)std::lround(tp_cy),xs,ys);
    tp_move_fingers_locked((int)fingers,xs,ys);
}

// ---- Dedicated binary virtserialport (`moe.n4tsu.droidmony.inp`) ----
struct InpPacket {
    uint32_t magic;
    uint16_t type;
    uint16_t code;
    int32_t  a;
    int32_t  b;
    uint32_t flags;
    uint32_t seq;
};
static_assert(sizeof(InpPacket)==24,"InpPacket must be 24 bytes");

static void dispatch_inp(const InpPacket& pkt) {
    switch(pkt.type) {
    case 1: {
        std::lock_guard<std::mutex> guard(im);
        if(pkt.code==3) mouse_warp_locked(pkt.a,pkt.b);
        else mouse_move_256_locked(pkt.a,pkt.b,pkt.flags);
        return;
    }
    case 2: {
        std::lock_guard<std::mutex> guard(im);
        mouse_btn_locked((int)pkt.code,pkt.flags?1:0);
        return;
    }
    case 3: {
        std::lock_guard<std::mutex> guard(im);
        mouse_wheel_locked(pkt.a,pkt.b);
        return;
    }
    case 4: {
        key((int)pkt.code,pkt.flags?1:0);
        shape_poke();
        return;
    }
    case 5: {
        std::lock_guard<std::mutex> guard(im);
        tp_scroll_locked(pkt.a,pkt.b,pkt.flags);
        return;
    }
    case 6: {
        std::lock_guard<std::mutex> guard(im);
        tp_pinch_locked(pkt.a,pkt.b,pkt.flags);
        return;
    }
    case 7: {
        std::lock_guard<std::mutex> guard(im);
        tp_swipe_locked(pkt.code,pkt.a,pkt.b,pkt.flags);
        return;
    }
    case 8: {
        if(screen_vsync_sync) screen_vsync_sync((uint32_t)pkt.a,(uint32_t)pkt.b);
        return;
    }
    }
}

static int port(const std::string&name);
static void inp_watch() {
    urgent((pid_t)syscall(SYS_gettid));
    while(!stopping && inp<0) {
        int fd=port("moe.n4tsu.droidmony.inp");
        if(fd>=0) inp=fd;
        else usleep(50000);
    }
    uint8_t buf[4096];
    size_t have=0;
    while(!stopping) {
        int f=inp;
        if(f<0) { usleep(50000); continue; }
        ssize_t n=read(f,buf+have,sizeof(buf)-have);
        if(n<=0) {
            if(n<0 && errno==EINTR) continue;
            have=0;
            usleep(50000);
            continue;
        }
        have+=(size_t)n;
        size_t pos=0;
        while(have-pos>=sizeof(InpPacket)) {
            uint32_t magic=0;
            memcpy(&magic,buf+pos,4);
            if(magic!=0x4D494E50u) { pos++; continue; }
            InpPacket pkt;
            memcpy(&pkt,buf+pos,sizeof(pkt));
            pos+=sizeof(pkt);
            dispatch_inp(pkt);
        }
        if(pos>0) {
            if(pos<have) memmove(buf,buf+pos,have-pos);
            have-=pos;
        }
    }
}
''' + order)

marker = "switch(k){ case 'T':"
assert s.count(marker) == 1
s = s.replace(marker, r'''switch(k){
    case 'M': {
        std::lock_guard<std::mutex> guard(im);
        ensure_mouse_locked();
        if(input[3]<0 || sscanf(r,"%d %d %d",&a,&b,&c)!=3) return;
        if(a==0) mouse_move_256_locked(b*256,c*256,0);
        else if(a==3) mouse_warp_locked(b,c);
        else if(a==1) mouse_btn_locked(b,c);
        else if(a==2) mouse_wheel_locked(c,b); // legacy text order: M 2 <y> <x>
        return;
    }
    case 'T':''')

# Start shape_watch and inp_watch, and reset per-boot input state when once() finishes.
hello = 'app_event("hello 1");'
assert s.count(hello) == 1
s = s.replace(hello, hello + ' if(conf.get("device.model")=="HAD-W24")std::thread(shape_watch).detach();')

listen_spawn = 'std::thread(listen_app).detach();'
assert s.count(listen_spawn) == 1
s = s.replace(listen_spawn, listen_spawn + ' std::thread(inp_watch).detach();')

once_end = 'down=0; screen_forget();'
assert s.count(once_end) == 1
s = s.replace(
    once_end,
    'down=0; { std::lock_guard<std::mutex> guard(im); restx256=0; resty256=0; tp_mode=0; tp_slots=0; } '
    'pointer_announced=false; shapes_done=false; shapes_clean_passes=0; screen_forget();'
)

p.write_text(s)

# ---- ios/guest/prepare.cc ----
p = Path('ios/guest/prepare.cc')
s = p.read_text()

s = (
    '#include <linux/uinput.h>\n'
    '#include <sys/ioctl.h>\n'
    '#include <sys/sysmacros.h>\n'
    'int touchpad_fd = -1;\n'
    + s
)

# HarmonyOS opens a new device as soon as its file appears, and the file's last
# permission bits tell it the kind. Setting them afterwards lost the mouse at times.
late = 'mkfifo(p.c_str(),0600); chmod(p.c_str(),(mode_t)(01660|n));'
assert s.count(late) == 1
s = s.replace(late, 'mkfifo(p.c_str(),(mode_t)(01660|n)); chmod(p.c_str(),(mode_t)(01660|n));')

# libinput holds back the first half click of a wheel, which is felt on a
# trackpad. A "scroll point" sends its wheel steps as continuous movement, and
# MOUSE_DPI makes one step an eighth of a degree (kept for mouse wheel fallback).
node = '"\\nDEVNAME=input/event"+N+"\\n"'
assert s.count(node) == 1
s = s.replace(node, node + '+(n==3?"MOUSE_DPI=8000@1000\\n":"")')

# Create keyboard, PC mouse, and kernel /dev/uinput virtual touchpad eagerly at boot.
inputs_end = 'input[1]=input_device(1,"msh keys","PROP=0\\nEV=3\\nKEY=40000000 1e000000000000 0\\n"); }'
assert s.count(inputs_end) == 1
s = s.replace(inputs_end, r'''input[1]=input_device(1,"msh keys","PROP=0\nEV=3\nKEY=40000000 1e000000000000 0\n");
  input[2]=input_device(2,"msh keyboard","PROP=0\nEV=100003\nKEY=1ffffffffffffff ffffffffffffffff ffffffffffffffff fffffffffffffffe\n");
  if(touchpad_fd>=0) { ioctl(touchpad_fd,UI_DEV_DESTROY); close(touchpad_fd); touchpad_fd=-1; }
  if(c.get("device.model")=="HAD-W24") {
    input[3]=input_device(3,"msh mouse","PROP=0\nEV=7\nKEY=70000 0 0 0 0\nREL=143\n");
    // Create a real kernel /dev/uinput multi-touch clickpad at minor >= 68 so it never
    // collides with msh's fake 13:64..67 symlinks in ROOT/sys/dev/char/.
    auto uinput_event_dev=[](int ufd, std::string& sysname, int& maj, int& min)->bool {
      char nm[64]={};
      if(ioctl(ufd,UI_GET_SYSNAME(sizeof(nm)),nm)<0) return false;
      sysname=nm;
      std::string dir="/sys/devices/virtual/input/"+sysname;
      for(int t=0;t<25;t++) {
        for(auto& ent:list_dir(dir)) {
          if(ent.rfind("event",0)==0) {
            std::string dev=read_file(dir+"/"+ent+"/dev");
            if(sscanf(dev.c_str(),"%d:%d",&maj,&min)==2) return true;
          }
        }
        usleep(4000);
      }
      return false;
    };
    std::vector<int> hold;
    int tp=open("/dev/uinput",O_WRONLY|O_NONBLOCK|O_CLOEXEC);
    if(tp>=0) {
      // Reserve kernel evdev minors < 68 briefly so the touchpad lands on >= 68 (event4+).
      for(int tries=0;tries<4;tries++) {
        int probe=open("/dev/uinput",O_WRONLY|O_NONBLOCK|O_CLOEXEC);
        if(probe<0) break;
        ioctl(probe,UI_SET_EVBIT,EV_KEY);
        ioctl(probe,UI_SET_KEYBIT,BTN_0);
        uinput_setup ps{};
        ps.id={BUS_VIRTUAL,1,0x7f00,1};
        snprintf(ps.name,UINPUT_MAX_NAME_SIZE,"msh reserve");
        if(ioctl(probe,UI_DEV_SETUP,&ps)<0 || ioctl(probe,UI_DEV_CREATE)<0) { close(probe); break; }
        std::string sn; int pmaj=0, pmin=0;
        bool ok=uinput_event_dev(probe,sn,pmaj,pmin);
        if(ok && pmin>=68) {
          ioctl(probe,UI_DEV_DESTROY); close(probe);
          break;
        }
        hold.push_back(probe);
        if(ok && pmin==67) break;
      }
      auto set_abs=[&](uint16_t code, int32_t mn, int32_t mx, int32_t res)->bool {
        if(ioctl(tp,UI_SET_ABSBIT,code)<0) return false;
        uinput_abs_setup a{};
        a.code=code;
        a.absinfo.minimum=mn;
        a.absinfo.maximum=mx;
        a.absinfo.resolution=res;
        return ioctl(tp,UI_ABS_SETUP,&a)==0;
      };
      bool ok=ioctl(tp,UI_SET_EVBIT,EV_SYN)==0 &&
              ioctl(tp,UI_SET_EVBIT,EV_KEY)==0 &&
              ioctl(tp,UI_SET_EVBIT,EV_ABS)==0 &&
              ioctl(tp,UI_SET_PROPBIT,INPUT_PROP_POINTER)==0 &&
              ioctl(tp,UI_SET_PROPBIT,INPUT_PROP_BUTTONPAD)==0 &&
              ioctl(tp,UI_SET_KEYBIT,BTN_LEFT)==0 &&
              ioctl(tp,UI_SET_KEYBIT,BTN_TOUCH)==0 &&
              ioctl(tp,UI_SET_KEYBIT,BTN_TOOL_FINGER)==0 &&
              ioctl(tp,UI_SET_KEYBIT,BTN_TOOL_DOUBLETAP)==0 &&
              ioctl(tp,UI_SET_KEYBIT,BTN_TOOL_TRIPLETAP)==0 &&
              ioctl(tp,UI_SET_KEYBIT,BTN_TOOL_QUADTAP)==0 &&
              set_abs(ABS_X,0,6400,40) &&
              set_abs(ABS_Y,0,4000,40) &&
              set_abs(ABS_MT_SLOT,0,4,0) &&
              set_abs(ABS_MT_TRACKING_ID,0,65535,0) &&
              set_abs(ABS_MT_POSITION_X,0,6400,40) &&
              set_abs(ABS_MT_POSITION_Y,0,4000,40);
      uinput_setup us{};
      us.id={BUS_VIRTUAL,1,4,1};
      snprintf(us.name,UINPUT_MAX_NAME_SIZE,"msh touchpad");
      ok=ok && ioctl(tp,UI_DEV_SETUP,&us)==0 && ioctl(tp,UI_DEV_CREATE)==0;
      std::string sysname; int maj=0, min=0;
      if(ok && uinput_event_dev(tp,sysname,maj,min) && maj==13 && min>=68) {
        std::string dev=ROOT "/sys/devices/virtual/input/input4";
        std::string ev=dev+"/event4";
        std::string ms=std::to_string(min);
        mkdirs(ev);
        write_file(dev+"/name","msh touchpad\n");
        std::string kuev=read_file("/sys/devices/virtual/input/"+sysname+"/uevent");
        if(kuev.empty()) kuev="PRODUCT=6/1/4/1\nNAME=\"msh touchpad\"\nPHYS=\"msh/input4\"\nPROP=5\nEV=b\n";
        write_file(dev+"/uevent",kuev);
        write_file(ev+"/uevent","MAJOR=13\nMINOR="+ms+"\nDEVNAME=input/event4\nID_INPUT=1\nID_INPUT_TOUCHPAD=1\n");
        write_file(ev+"/dev","13:"+ms+"\n");
        link_to(dev+"/subsystem","../../../../../class/input");
        link_to(ev+"/subsystem","../../../../../../class/input");
        link_to(ROOT "/sys/class/input/input4","../../devices/virtual/input/input4");
        link_to(ROOT "/sys/class/input/event4","../../devices/virtual/input/input4/event4");
        link_to(ROOT "/sys/dev/char/13:"+ms,"../../devices/virtual/input/input4/event4");
        std::string node_path=ROOT "/dev/input/event4";
        unlink(node_path.c_str());
        if(mknod(node_path.c_str(),S_IFCHR|0660,makedev((unsigned)maj,(unsigned)min))==0) {
          chmod(node_path.c_str(),0660);
          touchpad_fd=tp;
          say("Macmony PC: virtual touchpad ready (/dev/input/event4, 13:%d)",min);
        } else {
          say("Macmony PC: mknod touchpad failed: %s",strerror(errno));
          ioctl(tp,UI_DEV_DESTROY); close(tp);
        }
      } else {
        say("Macmony PC: uinput touchpad setup failed (ok=%d, dev=%d:%d, err=%s)",(int)ok,maj,min,strerror(errno));
        ioctl(tp,UI_DEV_DESTROY); close(tp);
      }
      for(int h:hold) { ioctl(h,UI_DEV_DESTROY); close(h); }
    } else {
      say("Macmony PC: /dev/uinput unavailable: %s",strerror(errno));
    }
  }
}''')

p.write_text(s)

# ---- ios/guest/desktop.inc ----
p = Path('ios/guest/desktop.inc')
s = p.read_text()
start = 'static void macmony_pc_drivers() {\n'
assert s.count(start) == 1
s = s.replace(start, start + '''    write_file(gen("sys_prod/etc/libinput/quirks/local-overrides.quirks"),
        "[Macmony mouse]\\n"
        "MatchName=msh mouse\\n"
        "ModelLenovoScrollPoint=1\\n\\n"
        "[Macmony touchpad]\\n"
        "MatchName=msh touchpad\\n"
        "AttrTouchpadFrequency=120\\n"
        "AttrTouchpadFourFingerEnable=1\\n"
        "AttrTouchpadAxisSpeedGain=1.0\\n"
        "AttrTouchpadTwoFingerScrollDistanceThreshold=0.1\\n"
        "AttrTouchpadTwoFingerEdgeInhibitDistance=0\\n"
        "AttrTouchpadTwoFingerScrollEdgeThreshold=0\\n"
        "AttrTouchpadTwoFingerPinchEdgeThreshold=0\\n"
        "AttrDwtPointerUnlockTimeThreshold=0\\n");
''')
p.write_text(s)
