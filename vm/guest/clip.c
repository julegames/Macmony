// Puts text on HarmonyOS's clipboard. Runs inside HarmonyOS with its C library and
// its public clipboard interface. The text is in the file that is open as output, which
// is only in memory.
#include <dlfcn.h>
#include <stdlib.h>
#include <unistd.h>
#define GET(lib,type,name,...) type (*name)(__VA_ARGS__)=(type (*)(__VA_ARGS__))dlsym(lib,#name); if(!name)return 4

int main(void) {
    const off_t size=lseek(1,0,SEEK_END);
    char *text=size>0 ? calloc(1,(size_t)size+1) : 0;
    if(!text)return 2;
    for(off_t at=0;at<size;) {
        const ssize_t n=pread(1,text+at,(size_t)(size-at),at);
        if(n<=0)return 2;
        at+=n;
    }
    void *board=dlopen("/system/lib64/ndk/libpasteboard.so",RTLD_NOW),*udmf=dlopen("/system/lib64/ndk/libudmf.so",RTLD_NOW);
    if(!board || !udmf)return 3;
    GET(udmf,void *,OH_UdsPlainText_Create,void);
    GET(udmf,int,OH_UdsPlainText_SetContent,void *,const char *);
    GET(udmf,void *,OH_UdmfRecord_Create,void);
    GET(udmf,int,OH_UdmfRecord_AddPlainText,void *,void *);
    GET(udmf,void *,OH_UdmfData_Create,void);
    GET(udmf,int,OH_UdmfData_AddRecord,void *,void *);
    GET(board,void *,OH_Pasteboard_Create,void);
    GET(board,int,OH_Pasteboard_SetData,void *,void *);
    void *plain=OH_UdsPlainText_Create(),*record=OH_UdmfRecord_Create(),*data=OH_UdmfData_Create(),*clip=OH_Pasteboard_Create();
    if(!plain || !record || !data || !clip)return 5;
    if(OH_UdsPlainText_SetContent(plain,text) || OH_UdmfRecord_AddPlainText(record,plain) || OH_UdmfData_AddRecord(data,record))return 6;
    // Skip the libraries' own clean-up, the program ends here.
    _exit(OH_Pasteboard_SetData(clip,data) ? 7 : 0);
}
