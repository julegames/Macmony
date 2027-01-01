"""Take text that was copied on the Mac and put it on HarmonyOS's clipboard.

It comes over a port of its own, which can only do this. The Mac sends text when
something is about to be pasted, and nothing is ever sent back but the answer:

    TEXT number size    and then the bytes      -> OK number, or ERROR number why
"""
from pathlib import Path

p=Path('ios/guest/prepare.cc')
s=p.read_text()
for old,new in (
    ('library(); macmony_trust();','library(); macmony_trust(); macmony_clipboard();'),
    ('static void macmony_trust() {','''#include "clip.inc"
static void macmony_clipboard() {
    write_file(gen("system/bin/macmony_clip"),std::string((const char*)macmony_clip,macmony_clip_len),0755);
}
static void macmony_trust() {''')):
    assert s.count(old)==1,old
    s=s.replace(old,new)
p.write_text(s)

p=Path('ios/guest/host.cc')
s=p.read_text()
listen='static void listen_app(){'
assert s.count(listen)==1
s=s.replace(listen,r'''static std::string to_clipboard(const std::string &text) {
    if(!up)return "HarmonyOS has not started";
    const int f=memfd_create("text",MFD_CLOEXEC);
    if(f<0)return strerror(errno);
    bool good=true;
    for(size_t i=0;i<text.size() && good;) {
        const ssize_t n=write(f,text.data()+i,text.size()-i);
        if(n>0)i+=(size_t)n; else good=n<0 && errno==EINTR;
    }
    int code=-1;
    if(good) {
        const pid_t k=start({RT,token()+ROOT,"/system/bin/macmony_clip","macmony_clip"},nullptr,f);
        if(!over(k,3000,&code))kill(-k,SIGKILL);
    }
    close(f);
    return code ? "code "+std::to_string(code) : "";
}
static void clipboard() {
    const int f=port("moe.n4tsu.droidmony.clip");
    if(f<0)return;
    std::string have;
    std::vector<char> b(1<<16);
    auto more=[&]{
        const ssize_t n=read(f,b.data(),b.size());
        if(n>0){have.append(b.data(),(size_t)n); return true;}
        return n<0 && (errno==EINTR || errno==EAGAIN);
    };
    for(;;) {
        const size_t e=have.find('\n');
        unsigned id=0,size=0;
        if(e==have.npos) {
            if(have.size()<64 && more())continue;
        } else if(sscanf(have.c_str(),"TEXT %u %u\n",&id,&size)==2 && size>0 && size<=1u<<20) {
            have.erase(0,e+1);
            bool here=true;
            while(have.size()<size && (here=more()));
            if(here) {
                const std::string bad=to_clipboard(have.substr(0,size));
                have.erase(0,size);
                const std::string t=(bad.empty()?"OK ":"ERROR ")+std::to_string(id)+(bad.empty()?"":" "+bad)+"\n";
                if(write(f,t.data(),t.size())<0 && errno!=EINTR)usleep(200000);
                continue;
            }
        }
        // The Mac has gone, or does not speak this.
        have.clear();
        usleep(200000);
    }
}
'''+listen)
ready='std::thread(listen_app).detach();'
assert s.count(ready)==1
s=s.replace(ready,ready+' std::thread(clipboard).detach();')
if '<sys/mman.h>' not in s:s='#include <sys/mman.h>\n'+s
p.write_text(s)
