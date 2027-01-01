"""Tell the Mac how bright HarmonyOS wants its screen, and let the Mac set it."""
from pathlib import Path

def change(path,*pairs):
    p=Path(path)
    s=p.read_text()
    for old,new in pairs:
        assert s.count(old)==1,(path,old)
        s=s.replace(old,new)
    p.write_text(s)

# D_LIGHT n: HarmonyOS's display driver was told this brightness, 0 to 57825
change('protocol/disp.h',('D_MIC, D_PLAIN };','D_MIC, D_PLAIN, D_LIGHT };'))
change('drivers/display/composer.cc',(
    'EXPORT int SetDisplayBacklight(u32 dev,u32 v){ DEV; light=v; return OK; }',
    'EXPORT int SetDisplayBacklight(u32 dev,u32 v){ DEV; if(light!=v){ light=v; DMsg m; memset(&m,0,D_HEAD);'
    ' m.type=D_LIGHT; m.n=v; d_send(X.s,m,D_HEAD,nullptr,0); } return OK; }'))
# The app and the control panel count from 1 to 255.
change('ios/guest/screen.cc',(
    'case D_POWER:asleep=m->n!=0;',
    'case D_LIGHT:{ static int told=-1; const int level=(int)((std::min(m->n,57825u)*255ull+28912)/57825);'
    ' if(level!=told){ told=level; app_event("light %d",level); } break; } case D_POWER:asleep=m->n!=0;'))
change('ios/guest/host.cc',(
    "case 'B':if(",
    "case 'L':if(sscanf(r,\"%d\",&a)==1&&a>0&&a<256)"
    "start({RT,token()+ROOT,\"/system/bin/macmony_light\",\"macmony_light\",std::to_string(a)},nullptr); return; case 'B':if("))
