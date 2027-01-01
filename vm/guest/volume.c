// Keeps HarmonyOS's media volume together with the Mac's. Runs inside HarmonyOS with
// its C library for as long as it is up, as starting a program for each step of a
// slider would be too slow. Its output is a socket that works both ways: it writes
// "LEVEL MUTED" when something has changed, 0 to 100 and 0 or 1, and sets what it reads.
// HarmonyOS's own slider has all 100 levels, but others may only choose one of 15 steps.
#include <dlfcn.h>
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#define MANAGER "OHOS13AudioStandard18AudioSystemManager"
#define STREAM "ENS0_15AudioStreamTypeE"
enum { music=1,steps=15 };

static int step(int level) {
    const int n=(level*steps+50)/100;
    return level>0 && n<1 ? 1 : n;
}

int main(void) {
    void *lib=dlopen("/system/lib64/platformsdk/libaudio_client.z.so",RTLD_NOW);
    if(!lib)return 3;
    void *(*instance)(void)=(void *(*)(void))dlsym(lib,"_ZN4" MANAGER "11GetInstanceEv");
    int (*get)(void *,int,int)=(int (*)(void *,int,int))dlsym(lib,"_ZN4" MANAGER "15GetVolumeDegree" STREAM "i");
    int (*set)(void *,int,int,int)=(int (*)(void *,int,int,int))dlsym(lib,"_ZN4" MANAGER "9SetVolume" STREAM "ii");
    _Bool (*muted)(const void *,int)=(_Bool (*)(const void *,int))dlsym(lib,"_ZNK4" MANAGER "12IsStreamMute" STREAM);
    int (*mute)(void *,int,_Bool,const int *)=(int (*)(void *,int,_Bool,const int *))dlsym(lib,"_ZN4" MANAGER "7SetMute" STREAM "bRKNS0_10DeviceTypeE");
    if(!instance || !get || !set || !muted || !mute)return 4;
    void *audio=instance();
    if(!audio)return 5;
    const int any=-1; // whatever plays now
    int level=-1,off=-1;
    for(;;) {
        struct pollfd p={1,POLLIN,0};
        const int ready=poll(&p,1,200);
        if(ready<0 && errno!=EINTR)return 6;
        if(ready>0) {
            char b[256];
            const ssize_t n=read(1,b,sizeof b-1);
            if(n<=0)return 0;
            b[n]=0;
            // Only the last of several counts.
            b[n-1]=0;
            const char *last=strrchr(b,'\n');
            int to,quiet;
            if(sscanf(last?last+1:b,"%d %d",&to,&quiet)==2 && to>=0 && to<=100) {
                if(muted(audio,music)!=(quiet!=0))mute(audio,music,quiet!=0,&any);
                if(!quiet && step(get(audio,music,0))!=step(to))set(audio,music,step(to),0);
            }
        }
        const int now=get(audio,music,0),quiet=muted(audio,music);
        if(now<0 || now>100)return 7; // the audio service is not there
        if(now==level && quiet==off)continue;
        level=now; off=quiet;
        char t[32];
        const int n=snprintf(t,sizeof t,"%d %d\n",level,off);
        if(write(1,t,(size_t)n)!=n)return 0;
    }
}
