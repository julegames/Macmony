// Macmony adaptation for the PC product. Compiled in iDroidmony's guest
// preparation translation unit. Everything written here is in its generated
// overlay; Huawei's mounted images remain read-only.
#include <cmath>
#include "front.inc"
#include "composer.inc"
#include "light.inc"
#include "volume.inc"

static int macmony_pc_w = 720, macmony_pc_h = 1560, macmony_pc_dpi = 160;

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
        const std::string pred="\"pointerPredictInsertionSwitch\" value=\"";
        s=replace_all(s,pred+"true",pred+"false");
        const std::string cons="\"inputDeviceConsumerSwitch\" value=\"";
        return replace_all(s,cons+"true",cons+"false");
    });
    // Start from /g/files (which carries the flat 1.0x MouseDynamic curve) rather
    // than /fw (which has Huawei's non-linear acceleration curve) and set
    // standard_ppi to the exact physical PPI from composer.cc's truncated phyw/phyh
    // so 1 EV_REL count equals exactly 1.0000 guest pixel across the screen.
    const std::string ppi_rel="system/etc/multimodalinput/pointer_motion_acceleration_config.json";
    std::string ppi_json=read_file("/g/files/"+ppi_rel);
    if(!ppi_json.empty()) {
        size_t key=ppi_json.find("\"standard_ppi\"");
        size_t colon=key==ppi_json.npos ? ppi_json.npos : ppi_json.find(':',key);
        size_t start=colon==ppi_json.npos ? ppi_json.npos : ppi_json.find_first_of("0123456789",colon+1);
        if(start!=ppi_json.npos) {
            size_t end=ppi_json.find_first_not_of("0123456789.",start);
            if(end==ppi_json.npos)end=ppi_json.size();
            const uint32_t phyw=(uint32_t)(macmony_pc_w*254/(macmony_pc_dpi*10));
            const uint32_t phyh=(uint32_t)(macmony_pc_h*254/(macmony_pc_dpi*10));
            const double actual_ppi=(phyw && phyh)
                ? (std::hypot((double)macmony_pc_w,(double)macmony_pc_h)*25.4/std::hypot((double)phyw,(double)phyh))
                : (double)macmony_pc_dpi;
            char buf[32];
            snprintf(buf,sizeof buf,"%.4f",actual_ppi);
            ppi_json.replace(start,end-start,buf);
            if(!write_file(gen(ppi_rel),ppi_json,0644))
                say("%s: %s",ppi_rel.c_str(),strerror(errno));
        }
    }
}

// HarmonyOS PC graphics & frame-pacing policy adjustments:
// 1. Setting id="2" (120 Hz mode) omits <Category name="performance_config">,
//    leaving HgmCore::isDelayMode_=1 so RSRenderComposer holds every finished
//    frame in PostDelayTask for 6-12 ms. Adding piplineDelayModeEnable=0
//    matches Setting id="-1" and id="1" and removes that artificial sleep.
// 2. Keep stock SpocEnabled=false (stencil pixel occlusion culling causes
//    flickering on self-drawing web surfaces), raise the UniRender window limit
//    above 10, and default frame-aware scheduling to 120 Hz.
static void macmony_graphics() {
    amend("sys_prod/etc/graphic/hgm_policy_config.xml",[](std::string s) {
        const std::string tag="<Setting id=\"2\" strategy=\"12\">";
        size_t pos=s.find(tag);
        if(pos==s.npos)return s;
        size_t end=s.find("</Setting>",pos);
        if(end==s.npos || s.find("performance_config",pos)<end)return s;
        s.insert(pos+tag.size(),
            "\n      <Category name=\"performance_config\">"
            "\n        <Config name=\"pluseNum\" value=\"0\"/>"
            "\n        <Config name=\"piplineDelayModeEnable\" value=\"0\"/>"
            "\n      </Category>");
        return s;
    });
    amend("sys_prod/etc/window/resources/window_manager_config.xml",[](std::string s) {
        return between(s,"<maxUniRenderAppWindowNumber>","</maxUniRenderAppWindowNumber>","24");
    });
    amend("sys_prod/etc/frame_aware_sched/hwrme.xml",[](std::string s) {
        return between(s,"<default_fps>","</default_fps>","120");
    });
}

// Huawei corrects all sound for the laptop's own speakers ("histen"). On the Mac that
// took 17 to 20 dB off everything above 2 kHz, cut the bass and mixed left into right.
// The Mac corrects its speakers itself, so the speaker gets the plain sound, the way
// HarmonyOS treats a wired headset in games. Calls keep their noise reduction.
static void macmony_sound() {
    const std::string path="sys_prod/etc/audio/audio_effect_config.xml";
    // iDroidmony has changed this file already, amend() would start from Huawei's.
    std::string s=read_file(gen(path));
    if(s.empty())s=read_file("/fw/"+path);
    if(s.empty())return;
    const std::string port="<devicePort type=\"DEVICE_TYPE_SPEAKER\" effectChain=\"EFFECTCHAIN_";
    std::string plain=replace_all(s,port+"SPK_MUSIC\"/>","");
    plain=replace_all(plain,port+"SPK_HISTEN\"/>","");
    plain=replace_all(plain,port+"VOIP_DOWN_HANDFREE\"/>",port+"VOIP_DOWN_HEADPHONE\"/>");
    if(plain==s)say("Macmony PC: no speaker correction to remove");
    else if(!write_file(gen(path),plain,0644))say("%s: %s",path.c_str(),strerror(errno));
}

// The Mac turns the sound down, see App/Volume.swift: media plays at full level here.
static std::string macmony_full_level(std::string s) {
    const size_t a=s.find("<volume_type type=\"MUSIC\"");
    if(a==s.npos)return s;
    static const std::string key="decibel=\"";
    for(size_t i=a;(i=s.find(key,i))!=s.npos && i<s.find("</volume_type>",a);) {
        i+=key.size();
        const size_t e=s.find('"',i);
        if(e==s.npos)break;
        s.replace(i,e-i,"-0");
    }
    return s;
}

static void macmony_pc_drivers() {
    using std::string;
    macmony_wallpapers();
    macmony_pointer();
    macmony_graphics();
    macmony_sound();
    write_file(gen("system/bin/macmony_light"),string((const char*)macmony_light,macmony_light_len),0755);
    write_file(gen("system/bin/macmony_volume"),string((const char*)macmony_volume,macmony_volume_len),0755);
    amend("sys_prod/etc/audio/audio_volume_config.xml",macmony_full_level);
    // Replace the HDI display composer VDI so multi-layer/translucent frames
    // composite on the host GPU via Venus (instead of guest CPU blending) and
    // vertical dirty regions reach screen.cc.
    write_file(gen("vendor/lib64/libdisplay_composer_vdi_impl.z.so"),
               string((const char*)composer_vdi_so,composer_vdi_so_len),0755);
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
