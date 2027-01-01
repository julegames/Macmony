// Sets HarmonyOS's screen brightness: macmony_light LEVEL, 1 to 255. Runs inside
// HarmonyOS with its C library. None of its own tools can do this, so it calls the
// client library that the settings and the control panel use.
#include <dlfcn.h>
#include <stdlib.h>
#define CLIENT "_ZN4OHOS15DisplayPowerMgr21DisplayPowerMgrClient"

int main(int argc,char **argv) {
    const int level=argc>1?atoi(argv[1]):0;
    if(level<1 || level>255)return 2;
    void *lib=dlopen("/system/lib64/platformsdk/libdisplaymgr.z.so",RTLD_NOW);
    if(!lib)return 3;
    void (*create)(void *)=(void (*)(void *))dlsym(lib,CLIENT "C1Ev");
    // level, display, whether more will follow at once
    _Bool (*set)(void *,unsigned,unsigned,_Bool)=
        (_Bool (*)(void *,unsigned,unsigned,_Bool))dlsym(lib,CLIENT "13SetBrightnessEjjb");
    // The object is about 200 bytes long.
    void *client=calloc(1,4096);
    if(!create || !set || !client)return 4;
    create(client);
    return set(client,(unsigned)level,0,0)?0:5;
}
