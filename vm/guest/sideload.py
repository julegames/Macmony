"""Take HarmonyOS packages from the Mac and have HarmonyOS install them.

The Mac signs them (hapsign.py). The guest gets Macmony's certificate with the
boot image, see macmony_trust() below, and the packages over a port of
their own. The port is for this alone, it can neither read files nor run commands:

    HELLO number        the Mac is there        -> READY number
    PUT n.hap size      and then the bytes      -> OK
    INSTALL             all that were put       -> DONE and what bm said
"""
from pathlib import Path

p=Path('ios/guest/prepare.cc')
s=p.read_text()
start='library(); texts(c);'
assert s.count(start)==1
s=s.replace(start,'library(); macmony_trust(); texts(c);')
entry='bool prepare(const Conf&c)'
assert s.count(entry)==1
p.write_text(s.replace(entry,r'''// Trust the packages that the Mac has signed, see hapsign.py. Each Mac has its own
// key. Everything HarmonyOS trusts already stays, and so does its check.
static void macmony_trust() {
    const std::string ours=read_file("/sideload");
    const size_t e=ours.find('\n');
    if(e==ours.npos)return;
    const std::string root=ours.substr(0,e),source=ours.substr(e+1);
    auto first=[](std::string s,size_t at,const std::string &entry) {
        return at==s.npos ? s : s.insert(at+1,"\n"+entry+",");
    };
    amend("system/etc/security/trusted_root_ca.json",[&](const std::string &s) {
        return first(s,s.find('{'),root);
    });
    amend("system/etc/security/trusted_apps_sources.json",[&](const std::string &s) {
        const size_t list=s.find("\"trust-app-source\"");
        return first(s,list==s.npos ? list : s.find('[',list),source);
    });
}

'''+entry))

p=Path('ios/guest/host.cc')
s=p.read_text()
listen='static void listen_app(){'
assert s.count(listen)==1
s=s.replace(listen,r'''#define SIDELOAD "/data/local/tmp/macmony-sideload"
static void sideload() {
    const int f=port("moe.n4tsu.droidmony.hap");
    if(f<0)return;
    std::string have; // what has been read and not been used
    std::vector<char> b(1<<18);
    auto more=[&]{
        const ssize_t n=read(f,b.data(),b.size());
        if(n>0){have.append(b.data(),(size_t)n); return true;}
        return n<0 && (errno==EINTR || errno==EAGAIN);
    };
    auto answer=[&](std::string t) {
        t+='\n';
        for(size_t i=0;i<t.size();) {
            const ssize_t n=write(f,t.data()+i,t.size()-i);
            if(n<=0)return;
            i+=(size_t)n;
        }
    };
    const std::string dir=ROOT SIDELOAD;
    int files=0;
    auto clear=[&]{wipe(dir); rmdir(dir.c_str()); files=0;};
    for(;;) {
        const size_t e=have.find('\n');
        if(e==have.npos) {
            if(have.size()<4096 && more())continue;
            // The Mac has gone, or does not speak this.
            have.clear();
            if(files)clear();
            usleep(200000);
            continue;
        }
        const std::string l=have.substr(0,e);
        have.erase(0,e+1);
        unsigned n=0;
        unsigned long long size=0;
        char kind[4]={};
        if(l.rfind("HELLO ",0)==0) {
            clear();
            answer((up?"READY ":"WAIT ")+l.substr(6));
        } else if(sscanf(l.c_str(),"PUT %u.%3[a-z] %llu",&n,kind,&size)==3 && n<200 && size<=4ull<<30 &&
                  (!strcmp(kind,"hap") || !strcmp(kind,"hsp"))) {
            mkdirs(dir);
            chmod(dir.c_str(),0755);
            const std::string path=dir+"/"+std::to_string(n)+"."+kind;
            int out=open(path.c_str(),O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0644),bad=out<0?errno:0;
            files++;
            bool gone=false;
            while(size) {
                if(have.empty()){if(!more()){gone=true; break;} continue;}
                const size_t k=(size_t)std::min<unsigned long long>(size,have.size());
                for(size_t i=0;i<k && !bad;) {
                    const ssize_t w=write(out,have.data()+i,k-i);
                    if(w<0){if(errno!=EINTR)bad=errno;} else i+=(size_t)w;
                }
                have.erase(0,k);
                size-=k;
            }
            if(out>=0)close(out);
            if(!gone)answer(bad?std::string("ERROR ")+strerror(bad):"OK");
        } else if(l=="INSTALL" && files) {
            auto all=list_dir(dir);
            const std::string what=all.size()==1?SIDELOAD "/"+all[0]:SIDELOAD;
            const std::string said=result("bm install -r -p "+what,true,300000);
            clear();
            answer("DONE "+escape(said));
        } else answer("ERROR unknown");
    }
}
'''+listen)
ready='std::thread(listen_app).detach();'
assert s.count(ready)==1
s=s.replace(ready,ready+' std::thread(sideload).detach();')
p.write_text(s)
