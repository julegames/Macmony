"""Bring the Mac's microphone to HarmonyOS. Upstream only sends sound out."""
from pathlib import Path

# The port for sound works both ways. Each part starts with the same five numbers:
#   "MPCM", stream, rate, channels | format<<8, bytes     and then the samples
# HarmonyOS's driver asks for a microphone by opening a stream. The Mac is told
# with "MMIC" and no samples, rate 0 when it ends, and answers with "MPCM" parts.
p=Path('ios/guest/host.cc')
s=p.read_text()
out='void app_sound(const void*p,size_t n){'
assert s.count(out)==1
s=s.replace(out,'''bool app_heard(void*p,size_t n){ // waits for exactly n bytes from the Mac
    for(size_t k=0;k<n;) {
        const int f=snd;
        const ssize_t r=f<0?-1:read(f,(char*)p+k,n-k);
        if(r>0){k+=(size_t)r; continue;}
        usleep(100000); // nobody is connected yet
        if(r<0 && errno!=EINTR && errno!=EAGAIN)return false;
    }
    return true;
}
'''+'void app_sound(const void*p,size_t n,int wait){')
ready='if(poll(&q,1,0)<=0||!(q.revents&POLLOUT))return; /* nobody takes it'
assert s.count(ready)==1
s=s.replace(ready,ready.replace('&q,1,0','&q,1,wait'))
p.write_text(s)
p=Path('ios/guest/host.h')
s=p.read_text()
known='void app_sound(const void*p,size_t n);'
assert s.count(known)==1
p.write_text(s.replace(known,'void app_sound(const void*p,size_t n,int wait=0); bool app_heard(void*p,size_t n);'))

p=Path('ios/guest/screen.cc')
s=p.read_text()
start='static void sound_end(Snd*q){'
assert s.count(start)==1
s=s.replace(start,'''static std::mutex mic_lock;
static Snd*mic_now;
static void mic_tell(Snd*q,bool on) {
    uint32_t head[5]={0x43494d4du,q->id,on?q->rate:0,q->ch|q->fmt<<8,0};
    app_sound(head,sizeof head,2000); // this may not get lost, unlike a bit of sound
}
static void mic_read() { // one for all streams: takes what comes, keeps what is wanted
    std::vector<uint8_t> b;
    uint32_t head[5];
    while(app_heard(head,sizeof head)) {
        if(head[0]!=0x4d43504du || head[4]>1<<20){say("sound: the Mac sent something else"); return;}
        b.resize(head[4]);
        if(!app_heard(b.data(),b.size()))return;
        std::lock_guard<std::mutex> guard(mic_lock);
        Snd*q=mic_now;
        if(!q || q->id!=head[1] || head[4]%q->fb)continue;
        DRing*r=q->r;
        uint8_t*d=(uint8_t*)r+4096;
        uint32_t n=head[4]/q->fb,wr=r->wr,done=0;
        // HarmonyOS fell behind: rather a gap than a delay
        if(wr-__atomic_load_n(&r->rd,__ATOMIC_ACQUIRE)+n>r->cap)continue;
        while(done<n) {
            const uint32_t at=wr%r->cap,c=std::min(n-done,r->cap-at);
            memcpy(d+(size_t)at*q->fb,&b[(size_t)done*q->fb],(size_t)c*q->fb);
            done+=c; wr+=c;
        }
        __atomic_store_n(&r->wr,wr,__ATOMIC_RELEASE);
        __atomic_add_fetch(&r->tick,1,__ATOMIC_RELEASE);
        syscall(SYS_futex,&r->tick,FUTEX_WAKE,1,nullptr,nullptr,0);
    }
}
static void mic_start(Snd*q) {
    static std::once_flag once;
    std::call_once(once,[]{std::thread(mic_read).detach();});
    {std::lock_guard<std::mutex> guard(mic_lock); mic_now=q;}
    mic_tell(q,true);
}
static void mic_end(Snd*q) {
    {std::lock_guard<std::mutex> guard(mic_lock); if(mic_now!=q)return; mic_now=nullptr;}
    mic_tell(q,false);
}
'''+start+' if(q)mic_end(q);')
kind='if(m.type==D_AUDIO&&m.w>=8000'
assert s.count(kind)==1
s=s.replace(kind,'if((m.type==D_AUDIO||m.type==D_MIC)&&m.w>=8000')
feed='q->t=std::thread(feed,q);'
assert s.count(feed)==1
s=s.replace(feed,'if(m.type==D_MIC)mic_start(q); else '+feed)
p.write_text(s)
