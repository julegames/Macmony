"""Tell the Mac how loud HarmonyOS is set, and let the Mac set it."""
from pathlib import Path

p=Path('ios/guest/host.cc')
s=p.read_text()
def change(old,new):
    global s
    assert s.count(old)==1,old
    s=s.replace(old,new)
change('static void order(const std::string&l){','''static std::mutex volume_lock;
static int volume_end=-1;
static void volume() {
    for(;;) {
        int s[2];
        if(!up){usleep(500000); continue;}
        if(access(ROOT "/system/bin/macmony_volume",X_OK))return; // only the PC has it
        if(socketpair(AF_UNIX,SOCK_STREAM|SOCK_CLOEXEC,0,s)){usleep(500000); continue;}
        const pid_t k=start({RT,token()+ROOT,"/system/bin/macmony_volume","macmony_volume"},nullptr,s[1]);
        close(s[1]);
        {std::lock_guard<std::mutex> guard(volume_lock); volume_end=s[0];}
        std::string have;
        char b[256];
        for(;;) {
            const ssize_t n=read(s[0],b,sizeof b);
            if(n<0 && errno==EINTR)continue;
            if(n<=0)break;
            have.append(b,(size_t)n);
            for(size_t e;(e=have.find('\\n'))!=have.npos;have.erase(0,e+1)) {
                int level,off;
                if(sscanf(have.c_str(),"%d %d",&level,&off)==2)app_event("volume %d %d",level,off);
            }
            if(have.size()>256)break;
        }
        {std::lock_guard<std::mutex> guard(volume_lock); volume_end=-1;}
        close(s[0]);
        if(!over(k,1000))kill(-k,SIGKILL);
        // The audio service starts later than the desktop, or has started anew.
        sleep(2);
    }
}
static void set_volume(int level,int off) {
    std::lock_guard<std::mutex> guard(volume_lock);
    const std::string t=std::to_string(level)+" "+std::to_string(off)+"\\n";
    if(volume_end>=0)(void)!send(volume_end,t.data(),t.size(),MSG_DONTWAIT|MSG_NOSIGNAL);
}
static void order(const std::string&l){''')
change("case 'B':if(",'''case 'V':if(sscanf(r,"%d %d",&a,&b)==2&&a>=0&&a<=100&&b>=0&&b<=1)set_volume(a,b); return; case 'B':if(''')
change('std::thread(listen_app).detach();','std::thread(listen_app).detach(); std::thread(volume).detach();')
if '<sys/socket.h>' not in s:s='#include <sys/socket.h>\n'+s
p.write_text(s)
