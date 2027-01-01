// Macmony adaptation for the PC product. Compiled in iDroidmony's guest
// preparation translation unit. Everything written here is in its generated
// overlay; Huawei's mounted images remain read-only.
#include "front.inc"

// Nearly all of the PC's themes, the default one included, show a video that only
// the laptop's own decoder can play. Without it the wallpaper stays black. Each
// theme has a still picture as well, so describe it the way the still themes are.
static std::string macmony_still(std::string s) {
    s=replace_all(s,"\"longTake\"","\"image\"");
    auto key=s.find("\"supportedModes\"");
    if(key==s.npos)return s;
    auto first=s.find('[',key),last=s.find(']',key);
    if(first==s.npos || last==s.npos || first>last)return s;
    return s.erase(first+1,last-first-1);
}

static void macmony_wallpapers() {
    using std::string;
    static const char *const files[]={"/description.json","/home/manifest.json","/lock/manifest.json"};
    const string themes="sys_prod/resource/themes/theme";
    for(auto &name:list_dir("/fw/"+themes))
        for(auto file:files)amend(themes+"/"+name+file,macmony_still);
    // The theme in use is a copy that HarmonyOS made when it was chosen.
    const string used=ROOT "/data/service/el1/public/themes";
    for(auto &user:list_dir(used))
        for(auto side:{"/a/system","/b/system"})
            for(auto file:files) {
                const string path=used+"/"+user+side+file,text=read_file(path),still=macmony_still(text);
                struct stat info;
                if(text==still || stat(path.c_str(),&info))continue;
                if(!write_file(path,still,info.st_mode&0777) || chown(path.c_str(),info.st_uid,info.st_gid))
                    say("%s: %s",path.c_str(),strerror(errno));
            }
}

// Huawei adds movements between a mouse's reports, to make up for slow mice. They
// made the way of the pointer unpredictable, and it left the Mac's behind.
static void macmony_pointer() {
    amend("sys_prod/etc/multimodalinput/plugin_info.xml",[](std::string s) {
        const std::string on="\"pointerPredictInsertionSwitch\" value=\"";
        return replace_all(s,on+"true",on+"false");
    });
}

static void macmony_pc_drivers() {
    using std::string;
    macmony_wallpapers();
    macmony_pointer();
    // The PC has a sound policy of its own, which goes before the one that
    // iDroidmony adapts. Its fast pipes need Huawei's sound chip.
    amend("chip_prod/etc/audio/audio_policy_config.xml",adjust_sound);
    const string directory = "vendor/etc/vulkan/icd.d";
    const auto icd=read_file("/g/files/"+directory+"/vulkan_driver_v200.json");
    if(!icd.empty()) {
        empty_dir(directory);
        write_file(gen(directory+"/vulkan_driver_v210.json"),replace_all(icd,"vulkan.msh.so","vulkan.mac.so"));
        // See front.c.
        write_file(gen("vendor/lib64/passthrough/vulkan.mac.so"),string((const char*)vulkan_mac_so,vulkan_mac_so_len),0755);
    }
    const string hosts = "vendor/etc/init.msh.cfg";
    string cfg=read_file("/g/files/"+hosts);
    string firmware=read_file("/fw/chip_prod/etc/init/hdf_devhost.cfg");
    auto imports=array_of(firmware,"import");
    if(imports!=string::npos) {
        size_t end;
        string paths=firmware;
        for(auto [a,b]:pieces(paths,imports,end)) {
            auto name=paths.substr(a,b-a);
            auto first=name.find("/chip_prod/etc/init/");
            auto last=name.rfind(".cfg");
            if(first==string::npos || last==string::npos || first>=last || name.find("..")!=string::npos) continue;
            firmware+="\n"+read_file("/fw"+name.substr(first,last+4-first));
        }
    }
    // Take only the numeric device ID from each matching vendor entry.
    // Do not import credentials, capabilities, identities or extra programs.
    auto numbers=[](const string &s) {
        std::map<string,std::pair<size_t,size_t>> result;
        size_t pos=0;
        while((pos=array_of(s,"path",pos))!=string::npos) {
            size_t end;
            auto args=pieces(s,pos++,end);
            if(end==string::npos || args.size()<5)continue;
            auto value=[&](int index){
                auto [a,b]=args[index];
                return s.substr(a,b-a);
            };
            if(value(0).find("/hdf_devhost")==string::npos || value(1).find("\"-i\"")==string::npos ||
               value(3).find("\"-n\"")==string::npos)continue;
            auto strip=[](string text){
                size_t start=text.find_first_not_of(" \t\r\n\"");
                return start==string::npos ? string{} : text.substr(start,text.find_last_not_of(" \t\r\n\"")-start+1);
            };
            auto name=strip(value(4)),id=strip(value(2));
            if(name.empty() || id.empty() || id.find_first_not_of("0123456789")!=string::npos)continue;
            auto at=s.find(id,args[2].first);
            if(at<args[2].second)result[name]={at,id.size()};
        }
        return result;
    };
    auto original=numbers(firmware);
    std::map<size_t,std::pair<size_t,string>,std::greater<size_t>> changes;
    for(auto &[name,range]:numbers(cfg)){
        auto it=original.find(name);
        if(it==original.end())continue;
        changes[range.first]={range.second,firmware.substr(it->second.first,it->second.second)};
    }
    for(auto &[at,r]:changes)cfg.replace(at,r.first,r.second);
    if(!cfg.empty())write_file(gen(hosts),cfg);
    say("Macmony PC: %zu driver mappings",changes.size());
}
