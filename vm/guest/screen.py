"""Zero-copy HOST3D scanout, double-buffered fallback, buffer pool, and host VSync lock."""
from pathlib import Path

# 1. Patch drivers/display/composer.cc:
#    - Force GPU (CLIENT) composition in render_service whenever a frame is not
#      a single fullscreen opaque RGBA/RGBX layer, preventing guest CPU blending.
#    - Propagate vertical dirty bounds [dy0, dy1] from SetDisplayClientDamage /
#      SetLayerDirtyRegion in DMsg::hz / DMsg::dpi (unused on D_SHOW).
p = Path('drivers/display/composer.cc')
s = p.read_text()

layer_old = 'struct Layer { bool used,wanted_client,told; int type; Rect dst,crop; u32 z; int fence; NB nb; bool has; int last; u32 alpha,blend,color; int tr; float over; };'
assert s.count(layer_old) == 1
s = s.replace(layer_old,
    'struct Layer { bool used,wanted_client,told; int type; Rect dst,crop; u32 z; int fence; NB nb; bool has; int last; u32 alpha,blend,color; int tr; float over; int dy0,dy1; bool has_dirty; };')

frame_old = 'enum { MAXL=12 }; struct Frame { NB nb; int fence; u64 seq; u32 n; PL l[MAXL]; int fences[MAXL]; float over[MAXL]; }; // over: disp.h'
assert s.count(frame_old) == 1
s = s.replace(frame_old,
    'enum { MAXL=12 }; struct Frame { NB nb; int fence; u64 seq; u32 n; PL l[MAXL]; int fences[MAXL]; float over[MAXL]; int dy0,dy1; }; // over: disp.h')

state_old = 'static Layer L[65]; static NB fb; static int fbfence=-1; static bool hasfb,use_layer;'
assert s.count(state_old) == 1
s = s.replace(state_old,
    state_old + ' static int client_dy0,client_dy1; static bool has_client_dirty;')

show_old = 'DMsg m; memset(&m,0,D_HEAD); m.type=D_SHOW; m.seq=f.seq; int fds[D_MAXL+1],nf=0;'
assert s.count(show_old) == 1
s = s.replace(show_old,
    'DMsg m; memset(&m,0,D_HEAD); m.type=D_SHOW; m.seq=f.seq; m.hz=f.dy0; m.dpi=f.dy1; int fds[D_MAXL+1],nf=0;')

dmg_old = 'EXPORT int SetDisplayClientDamage(u32 dev,const void*){ DEV; return OK; }'
assert s.count(dmg_old) == 1
s = s.replace(dmg_old, '''static bool rect_band(const Vec<Rect>&r,int off_y,int&y0,int&y1){
  if(!r.b||r.e<=r.b)return false;
  int a=SH,b=0;
  for(const Rect*p=r.b;p<r.e;p++){
    if(p->w<=0||p->h<=0)continue;
    int t=p->y+off_y,bt=t+p->h;
    if(t<0)t=0; if(bt>SH)bt=SH;
    if(t<bt){ if(t<a)a=t; if(bt>b)b=bt; }
  }
  if(a>=b)return false;
  y0=a; y1=b; return true;
}
EXPORT int SetDisplayClientDamage(u32 dev,const Vec<Rect>&r){ DEV; Guard g; has_client_dirty=rect_band(r,0,client_dy0,client_dy1); return OK; }''')

dirty_old = 'ACCEPT(SetLayerDirtyRegion)'
assert s.count(dirty_old) == 1
s = s.replace(dirty_old,
    'EXPORT int SetLayerDirtyRegion(u32 dev,u32 i,const Vec<Rect>&r){ Guard g; LAY(i); int oy=(l.dst.y>0&&l.dst.h<SH)?l.dst.y:0; l.has_dirty=rect_band(r,oy,l.dy0,l.dy1); return OK; }')

prep_old = '  use_layer=ok; shown=0; if(ok&&nstack==1){ Layer&l=L[stack[0]]; if(l.type!=7&&full(l)&&l.alpha==255&&(l.nb.fmt<24||l.nb.fmt==34||l.nb.fmt==39)){ shown=stack[0]; nstack=0; } } for(u32 i=1;i<=64;i++)L[i].wanted_client=L[i].used&&!ok&&L[i].type!=CLIENT; flush=!ok; return OK; }'
assert s.count(prep_old) == 1
s = s.replace(prep_old,
    '  use_layer=ok; shown=0; if(ok&&nstack==1){ Layer&l=L[stack[0]]; if(l.type!=7&&full(l)&&l.alpha==255&&(l.nb.fmt==11||l.nb.fmt==12)){ shown=stack[0]; nstack=0; } } if(ok&&!shown){ ok=false; use_layer=false; nstack=0; } for(u32 i=1;i<=64;i++)L[i].wanted_client=L[i].used&&!ok&&L[i].type!=CLIENT; flush=!ok; return OK; }')

commit_old = '  else if(use_layer&&shown&&L[shown].used&&L[shown].has){ f.nb=L[shown].nb; f.over[0]=L[shown].over; f.fence=L[shown].fence; L[shown].fence=-1; } else if(hasfb){ f.nb=fb; for(u32 i=1;i<=64;i++)if(L[i].used&&L[i].over>f.over[0])f.over[0]=L[i].over; f.fence=fbfence; fbfence=-1; } else { pthread_mutex_unlock(&M); return OK; }'
assert s.count(commit_old) == 1
s = s.replace(commit_old,
    '  else if(use_layer&&shown&&L[shown].used&&L[shown].has){ f.nb=L[shown].nb; f.over[0]=L[shown].over; f.fence=L[shown].fence; L[shown].fence=-1; if(L[shown].has_dirty){ f.dy0=L[shown].dy0; f.dy1=L[shown].dy1; L[shown].has_dirty=false; } } else if(hasfb){ f.nb=fb; for(u32 i=1;i<=64;i++)if(L[i].used&&L[i].over>f.over[0])f.over[0]=L[i].over; f.fence=fbfence; fbfence=-1; if(has_client_dirty){ f.dy0=client_dy0; f.dy1=client_dy1; has_client_dirty=false; } } else { pthread_mutex_unlock(&M); return OK; }')

p.write_text(s)

# 2. Declare screen_vsync_sync in ios/guest/host.h for pointer.py's input channel.
h = Path('ios/guest/host.h')
hs = h.read_text()
anchor = 'bool screen_listen(uint64_t magic);'
assert hs.count(anchor) == 1
h.write_text(hs.replace(anchor, anchor + '\nextern "C" void screen_vsync_sync(uint32_t phase_ns,uint32_t period_ns);'))

# 3. Patch ios/guest/screen.cc:
#    - Zero-copy KMS SET_SCANOUT_BLOB for fullscreen HOST3D blobs (XR24 fourcc).
#    - Double-buffered dumb-FB fallback with per-buffer non-blocking fence +
#      dirty-band [dy0, dy1] partial flush.
#    - LRU HOST3D buffer pool (up to 16 entries / 192 MiB) avoiding MAP/UNMAP churn.
#    - Host VSync phase-lock (screen_vsync_sync) with gentle slew in beats().
p = Path('ios/guest/screen.cc')
s = p.read_text()

# Replace panel + screen_open + flush + Pic (lines 35-48)
panel_old = '''static struct Panel{ int fd=-1; uint32_t fb=0; uint32_t*p=nullptr; size_t row=0; } panel; static std::mutex pm;
static int xioctl(int f,unsigned long r,void*a){ int k; do k=ioctl(f,(int)r,a); while(k<0&&(errno==EINTR||errno==EAGAIN)); return k; }
bool screen_open(int w,int h,int hz,int dpi){ W=w; H=h; HZ=hz; DPI=dpi; int f=-1; for(int i=0;i<50&&f<0;i++){ f=open("/dev/dri/card0",O_RDWR|O_CLOEXEC); if(f<0)usleep(100000); } if(f<0){ say("no display: %s",strerror(errno)); return false; }
  uint32_t crtcs[8],conns[8],encs[8]; drm_mode_card_res r{}; r.crtc_id_ptr=(uint64_t)crtcs; r.connector_id_ptr=(uint64_t)conns; r.encoder_id_ptr=(uint64_t)encs; r.count_crtcs=r.count_connectors=r.count_encoders=8; if(xioctl(f,DRM_IOCTL_MODE_GETRESOURCES,&r)||!r.count_crtcs||!r.count_connectors){ say("display: no resources"); return false; }
  drm_mode_get_connector c{}; c.connector_id=conns[0]; xioctl(f,DRM_IOCTL_MODE_GETCONNECTOR,&c); std::vector<drm_mode_modeinfo> modes(c.count_modes+1); drm_mode_get_connector d{}; d.connector_id=conns[0]; d.modes_ptr=(uint64_t)modes.data(); d.count_modes=c.count_modes; if(xioctl(f,DRM_IOCTL_MODE_GETCONNECTOR,&d)||!d.count_modes){ say("display: no picture sizes"); return false; }
  const drm_mode_modeinfo*m=nullptr; for(uint32_t i=0;i<d.count_modes;i++)if(modes[i].hdisplay==w&&modes[i].vdisplay==h){ m=&modes[i]; break; } if(!m){ m=&modes[0]; W=m->hdisplay; H=m->vdisplay; say("display: %dx%d is not possible, %dx%d instead",w,h,W,H); }
  drm_mode_create_dumb b{}; b.width=(uint32_t)W; b.height=(uint32_t)H; b.bpp=32; if(xioctl(f,DRM_IOCTL_MODE_CREATE_DUMB,&b)){ say("display: memory: %s",strerror(errno)); return false; } drm_mode_fb_cmd2 a{}; a.width=b.width; a.height=b.height; a.pixel_format=0x34325258; /* XR24 */ a.handles[0]=b.handle; a.pitches[0]=b.pitch; if(xioctl(f,DRM_IOCTL_MODE_ADDFB2,&a)){ say("display: picture: %s",strerror(errno)); return false; }
  drm_mode_map_dumb q{}; q.handle=b.handle; if(xioctl(f,DRM_IOCTL_MODE_MAP_DUMB,&q))return false; void*p=mmap(nullptr,b.size,PROT_READ|PROT_WRITE,MAP_SHARED,f,(off_t)q.offset); if(p==MAP_FAILED)return false; memset(p,0,b.size);
  drm_mode_crtc s{}; s.crtc_id=crtcs[0]; s.fb_id=a.fb_id; s.set_connectors_ptr=(uint64_t)&conns[0]; s.count_connectors=1; s.mode=*m; s.mode_valid=1; if(xioctl(f,DRM_IOCTL_MODE_SETCRTC,&s)){ say("display: %s",strerror(errno)); return false; } panel.fd=f; panel.fb=a.fb_id; panel.p=(uint32_t*)p; panel.row=b.pitch/4; say("display: %dx%d",W,H); return true; }
static void flush(int y0,int y1){ if(panel.fd<0||y0>=y1)return; drm_clip_rect c{0,(unsigned short)y0,(unsigned short)W,(unsigned short)y1}; drm_mode_fb_dirty_cmd d{}; d.fb_id=panel.fb; d.num_clips=1; d.clips_ptr=(uint64_t)&c; xioctl(panel.fd,DRM_IOCTL_MODE_DIRTYFB,&d); }

// ---- pictures ---- a dma-buf is known everywhere by the number of its file
struct Pic{ uint8_t*p; size_t n; uint32_t id=0; /* the engine's number for it, 0: it does not see it */ ~Pic(){ munmap(p,n); } }; typedef std::shared_ptr<Pic> P; static std::map<uint64_t,P> pics; static std::mutex bm;'''

assert s.count(panel_old) == 1
panel_new = '''static int xioctl(int f,unsigned long r,void*a){ int k; do k=ioctl(f,(int)r,a); while(k<0&&(errno==EINTR||errno==EAGAIN)); return k; }
struct Pic; typedef std::shared_ptr<Pic> P;
static struct Panel{
  int fd=-1; uint32_t crtc=0,conn=0; drm_mode_modeinfo mode{};
  uint32_t fb[2]={0,0}; uint32_t*p[2]={nullptr,nullptr}; size_t row=0;
  int cur=0; int fence[2]={-1,-1}; uint32_t cur_fb=0; bool gpu=false;
  P active_pic;
} panel; static std::mutex pm;
struct Pic{
  uint8_t*p=nullptr; size_t n=0; uint32_t id=0;
  int dmabuf_fd=-1; uint32_t fb_id=0,fb_stride=0;
  ~Pic(){
    if(fb_id&&panel.fd>=0){ uint32_t fid=fb_id; xioctl(panel.fd,DRM_IOCTL_MODE_RMFB,&fid); }
    if(dmabuf_fd>=0)close(dmabuf_fd);
    if(p)munmap(p,n);
  }
};
static std::map<uint64_t,P> pics; static std::mutex bm;
static bool make_dumb(int f,uint32_t&out_fb,uint32_t*&out_p,size_t&out_row){
  drm_mode_create_dumb b{}; b.width=(uint32_t)W; b.height=(uint32_t)H; b.bpp=32;
  if(xioctl(f,DRM_IOCTL_MODE_CREATE_DUMB,&b))return false;
  drm_mode_fb_cmd2 a{}; a.width=b.width; a.height=b.height; a.pixel_format=0x34325258; /* XR24 */
  a.handles[0]=b.handle; a.pitches[0]=b.pitch;
  if(xioctl(f,DRM_IOCTL_MODE_ADDFB2,&a))return false;
  drm_mode_map_dumb q{}; q.handle=b.handle;
  if(xioctl(f,DRM_IOCTL_MODE_MAP_DUMB,&q))return false;
  void*p=mmap(nullptr,b.size,PROT_READ|PROT_WRITE,MAP_SHARED,f,(off_t)q.offset);
  if(p==MAP_FAILED)return false;
  memset(p,0,b.size); out_fb=a.fb_id; out_p=(uint32_t*)p; out_row=b.pitch/4; return true;
}
bool screen_open(int w,int h,int hz,int dpi){ W=w; H=h; HZ=hz; DPI=dpi; int f=-1; for(int i=0;i<50&&f<0;i++){ f=open("/dev/dri/card0",O_RDWR|O_CLOEXEC); if(f<0)usleep(100000); } if(f<0){ say("no display: %s",strerror(errno)); return false; }
  uint32_t crtcs[8],conns[8],encs[8]; drm_mode_card_res r{}; r.crtc_id_ptr=(uint64_t)crtcs; r.connector_id_ptr=(uint64_t)conns; r.encoder_id_ptr=(uint64_t)encs; r.count_crtcs=r.count_connectors=r.count_encoders=8; if(xioctl(f,DRM_IOCTL_MODE_GETRESOURCES,&r)||!r.count_crtcs||!r.count_connectors){ say("display: no resources"); return false; }
  drm_mode_get_connector c{}; c.connector_id=conns[0]; xioctl(f,DRM_IOCTL_MODE_GETCONNECTOR,&c); std::vector<drm_mode_modeinfo> modes(c.count_modes+1); drm_mode_get_connector d{}; d.connector_id=conns[0]; d.modes_ptr=(uint64_t)modes.data(); d.count_modes=c.count_modes; if(xioctl(f,DRM_IOCTL_MODE_GETCONNECTOR,&d)||!d.count_modes){ say("display: no picture sizes"); return false; }
  const drm_mode_modeinfo*m=nullptr; for(uint32_t i=0;i<d.count_modes;i++)if(modes[i].hdisplay==w&&modes[i].vdisplay==h){ m=&modes[i]; break; } if(!m){ m=&modes[0]; W=m->hdisplay; H=m->vdisplay; say("display: %dx%d is not possible, %dx%d instead",w,h,W,H); }
  size_t row0=0,row1=0;
  if(!make_dumb(f,panel.fb[0],panel.p[0],row0)){ say("display: memory: %s",strerror(errno)); return false; }
  if(!make_dumb(f,panel.fb[1],panel.p[1],row1)){ panel.fb[1]=0; panel.p[1]=nullptr; }
  drm_mode_crtc s{}; s.crtc_id=crtcs[0]; s.fb_id=panel.fb[0]; s.set_connectors_ptr=(uint64_t)&conns[0]; s.count_connectors=1; s.mode=*m; s.mode_valid=1;
  if(xioctl(f,DRM_IOCTL_MODE_SETCRTC,&s)){ say("display: %s",strerror(errno)); return false; }
  panel.fd=f; panel.crtc=crtcs[0]; panel.conn=conns[0]; panel.mode=*m; panel.row=row0; panel.cur=0; panel.cur_fb=panel.fb[0];
  int on=0; drm_virtgpu_getparam gp{}; gp.param=VIRTGPU_PARAM_3D_FEATURES; gp.value=(uint64_t)&on;
  panel.gpu=!xioctl(f,DRM_IOCTL_VIRTGPU_GETPARAM,&gp)&&on!=0;
  say("display: %dx%d%s",W,H,panel.gpu?" (3D)":""); return true; }
static void flush_fb(uint32_t fb_id,int y0,int y1){ if(panel.fd<0||!fb_id||y0>=y1)return; drm_clip_rect c{0,(unsigned short)y0,(unsigned short)W,(unsigned short)y1}; drm_mode_fb_dirty_cmd d{}; d.fb_id=fb_id; d.num_clips=1; d.clips_ptr=(uint64_t)&c; xioctl(panel.fd,DRM_IOCTL_MODE_DIRTYFB,&d); }
static bool flip_fb(uint32_t fb_id){
  if(panel.fd<0||!fb_id)return false;
  drm_mode_crtc_page_flip pf{}; pf.crtc_id=panel.crtc; pf.fb_id=fb_id; pf.flags=0;
  if(!xioctl(panel.fd,DRM_IOCTL_MODE_PAGE_FLIP,&pf))return true;
  drm_mode_crtc sc{}; sc.crtc_id=panel.crtc; sc.fb_id=fb_id; sc.set_connectors_ptr=(uint64_t)&panel.conn; sc.count_connectors=1; sc.mode=panel.mode; sc.mode_valid=1;
  return !xioctl(panel.fd,DRM_IOCTL_MODE_SETCRTC,&sc);
}'''
s = s.replace(panel_old, panel_new)

# Replace draw() to take destination buffer + vertical clip [cy0, cy1]
draw_old = '''static void draw(const DLayer&d,bool first){ int x0=std::max(0,d.dst[0]),y0=std::max(0,d.dst[1]),x1=std::min(W,d.dst[0]+d.dst[2]),y1=std::min(H,d.dst[1]+d.dst[3]); if(x0>=x1||y0>=y1)return; uint32_t al=(uint32_t)(d.alpha*256+.5f); if(al>256)al=256; if(!al)return;
  if(d.flags&1){ uint32_t c=d.color,a=c>>24,v=(c&255)*a/255|((c>>8&255)*a/255)<<8|((c>>16&255)*a/255)<<16|a<<24; for(int y=y0;y<y1;y++){ uint32_t*o=panel.p+(size_t)y*panel.row; for(int x=x0;x<x1;x++)o[x]=over(v,o[x],al); } return; }
  P b=pic(d.ino); if(!b){ static int said; if(said++<10)say("unknown picture %llu",(unsigned long long)d.ino); return; } uint32_t st; { std::lock_guard<std::mutex> g(sm); st=strides[d.ino]; } uint32_t bpp=d_bpp(d.fmt); int cw=d.crop[2]>0?d.crop[2]:d.dst[2],ch=d.crop[3]>0?d.crop[3]:d.dst[3]; int mw=(int)(st/bpp),mh=(int)(b->n/st); bool same=cw==d.dst[2]&&ch==d.dst[3],solid=d.flags&2||d.fmt==11||d.fmt==3||first;
  uint32_t sx=(uint32_t)(((uint64_t)cw<<16)/(uint32_t)d.dst[2]),sy=(uint32_t)(((uint64_t)ch<<16)/(uint32_t)d.dst[3]);
  for(int y=y0;y<y1;y++){ int v=d.crop[1]+(same?y-d.dst[1]:(int)((uint64_t)(uint32_t)(y-d.dst[1])*sy>>16)); if(v<0||v>=mh)continue; const uint8_t*r=b->p+(size_t)v*st; uint32_t*o=panel.p+(size_t)y*panel.row; int u0=d.crop[0]+x0-d.dst[0];
    if(same&&(d.fmt==11||d.fmt==12)&&u0>=0&&u0+x1-x0<=mw){ const uint32_t*q=(const uint32_t*)r+u0; if(solid&&al==256)memcpy(o+x0,q,(size_t)(x1-x0)*4); else for(int x=x0;x<x1;x++,q++)o[x]=over(solid?*q|0xff000000:*q,o[x],al); continue; }
    for(int x=x0;x<x1;x++){ int u=d.crop[0]+(same?x-d.dst[0]:(int)((uint64_t)(uint32_t)(x-d.dst[0])*sx>>16)); if(u<0||u>=mw)continue; uint32_t c=dot(r,u,d.fmt); o[x]=over(solid?c|0xff000000:c,o[x],al); } } }'''

assert s.count(draw_old) == 1
draw_new = '''static void draw(const DLayer&d,bool first,uint32_t*dst_buf,int cy0,int cy1){ int x0=std::max(0,d.dst[0]),y0=std::max(cy0,d.dst[1]),x1=std::min(W,d.dst[0]+d.dst[2]),y1=std::min(cy1,d.dst[1]+d.dst[3]); if(x0>=x1||y0>=y1)return; uint32_t al=(uint32_t)(d.alpha*256+.5f); if(al>256)al=256; if(!al)return;
  if(d.flags&1){ uint32_t c=d.color,a=c>>24,v=(c&255)*a/255|((c>>8&255)*a/255)<<8|((c>>16&255)*a/255)<<16|a<<24; for(int y=y0;y<y1;y++){ uint32_t*o=dst_buf+(size_t)y*panel.row; for(int x=x0;x<x1;x++)o[x]=over(v,o[x],al); } return; }
  P b=pic(d.ino); if(!b){ static int said; if(said++<10)say("unknown picture %llu",(unsigned long long)d.ino); return; } uint32_t st; { std::lock_guard<std::mutex> g(sm); st=strides[d.ino]; } uint32_t bpp=d_bpp(d.fmt); int cw=d.crop[2]>0?d.crop[2]:d.dst[2],ch=d.crop[3]>0?d.crop[3]:d.dst[3]; int mw=(int)(st/bpp),mh=(int)(b->n/st); bool same=cw==d.dst[2]&&ch==d.dst[3],solid=d.flags&2||d.fmt==11||d.fmt==3||first;
  uint32_t sx=(uint32_t)(((uint64_t)cw<<16)/(uint32_t)d.dst[2]),sy=(uint32_t)(((uint64_t)ch<<16)/(uint32_t)d.dst[3]);
  for(int y=y0;y<y1;y++){ int v=d.crop[1]+(same?y-d.dst[1]:(int)((uint64_t)(uint32_t)(y-d.dst[1])*sy>>16)); if(v<0||v>=mh)continue; const uint8_t*r=b->p+(size_t)v*st; uint32_t*o=dst_buf+(size_t)y*panel.row; int u0=d.crop[0]+x0-d.dst[0];
    if(same&&(d.fmt==11||d.fmt==12)&&u0>=0&&u0+x1-x0<=mw){ const uint32_t*q=(const uint32_t*)r+u0; if(solid&&al==256)memcpy(o+x0,q,(size_t)(x1-x0)*4); else for(int x=x0;x<x1;x++,q++)o[x]=over(solid?*q|0xff000000:*q,o[x],al); continue; }
    for(int x=x0;x<x1;x++){ int u=d.crop[0]+(same?x-d.dst[0]:(int)((uint64_t)(uint32_t)(x-d.dst[0])*sx>>16)); if(u<0||u>=mw)continue; uint32_t c=dot(r,u,d.fmt); o[x]=over(solid?c|0xff000000:c,o[x],al); } } }'''
s = s.replace(draw_old, draw_new)

# Replace beats() with host-locked rational VSync phase slewing
beats_old = 'static void beats(){ first(); uint64_t len=1000000000ull/(uint64_t)HZ,t=now(); for(;;){ t+=len; uint64_t n=now(); if(t<n)t=n; timespec x={(time_t)(t/1000000000),(long)(t%1000000000)}; clock_nanosleep(CLOCK_MONOTONIC,TIMER_ABSTIME,&x,nullptr); tell(D_VSYNC,t); } }'
assert s.count(beats_old) == 1
beats_new = '''static std::mutex vsync_m;
static uint64_t vsync_anchor=0,vsync_recv=0,vsync_host_period=0;
extern "C" void screen_vsync_sync(uint32_t phase_ns,uint32_t period_ns){
  if(period_ns<4000000u||period_ns>50000000u)return;
  uint64_t n=now();
  uint64_t p=period_ns;
  uint64_t ph=phase_ns%p;
  std::lock_guard<std::mutex> g(vsync_m);
  vsync_anchor=n+ph; vsync_recv=n; vsync_host_period=p;
}
static void beats(){
  first();
  const uint64_t hz=(uint64_t)(HZ>0?HZ:60);
  const uint64_t nom=1000000000ull/hz;
  uint64_t base=now(),tick=0; int64_t slew_sum=0;
  for(;;){
    tick++;
    uint64_t t=base+(uint64_t)(((__uint128_t)tick*1000000000ull)/hz);
    t=(uint64_t)((int64_t)t+slew_sum);
    uint64_t n=now();
    if(t<n){ base=n; tick=1; slew_sum=0; t=n+nom; }
    {
      uint64_t anchor,recv,hper;
      { std::lock_guard<std::mutex> g(vsync_m); anchor=vsync_anchor; recv=vsync_recv; hper=vsync_host_period; }
      if(recv&&n-recv<5000000000ull){
        int64_t p=(hper>=nom*95/100&&hper<=nom*105/100)?(int64_t)hper:(int64_t)nom;
        int64_t err=((int64_t)t-(int64_t)anchor)%p;
        if(err>p/2)err-=p;
        if(err<-p/2)err+=p;
        int64_t adj=std::max((int64_t)-200000,std::min((int64_t)200000,-err/4));
        slew_sum+=adj;
        t=(uint64_t)((int64_t)t+adj);
      }
    }
    timespec x={(time_t)(t/1000000000),(long)(t%1000000000)};
    clock_nanosleep(CLOCK_MONOTONIC,TIMER_ABSTIME,&x,nullptr);
    tell(D_VSYNC,t);
  }
}'''
s = s.replace(beats_old, beats_new)

# Replace leaves/leaving to hold Pic alive and signal D_DONE asynchronously after ctrlq fence
leaves_old = '''static struct { std::mutex m; std::condition_variable c; std::deque<std::pair<int,uint64_t>> q; } leaves;
static void leaving(){ first(); for(;;){ std::pair<int,uint64_t> x; { std::unique_lock<std::mutex> l(leaves.m); leaves.c.wait(l,[]{ return !leaves.q.empty(); }); x=leaves.q.front(); leaves.q.pop_front(); } pollfd p={x.first,POLLIN,0}; poll(&p,1,3000); close(x.first); tell(D_DONE,x.second); } }'''
assert s.count(leaves_old) == 1
leaves_new = '''struct Leaf{ int fd; uint64_t seq; P keep; };
static struct { std::mutex m; std::condition_variable c; std::deque<Leaf> q; bool on=false; } leaves;
static void leaving(){ first(); for(;;){ Leaf x; { std::unique_lock<std::mutex> l(leaves.m); leaves.c.wait(l,[]{ return !leaves.q.empty(); }); x=std::move(leaves.q.front()); leaves.q.pop_front(); } pollfd p={x.fd,POLLIN,0}; poll(&p,1,3000); close(x.fd); tell(D_DONE,x.seq); } }
static void defer_done(int fd,uint64_t seq,P keep){ { std::lock_guard<std::mutex> g(leaves.m); if(!leaves.on){ leaves.on=true; std::thread(leaving).detach(); } leaves.q.push_back({fd,seq,std::move(keep)}); } leaves.c.notify_one(); }'''
s = s.replace(leaves_old, leaves_new)

give_tail_old = '  { std::lock_guard<std::mutex> g(leaves.m); if(static bool on;!on){ on=true; std::thread(leaving).detach(); } leaves.q.push_back({x.fence_fd,m.seq}); } leaves.c.notify_one(); return true; }'
assert s.count(give_tail_old) == 1
s = s.replace(give_tail_old, '  defer_done(x.fence_fd,m.seq,nullptr); return true; }')

# Replace show() + alloc() + drop() (lines 85-87)
show_alloc_old = '''static void show(DMsg&m,int*fds,int nf){ for(int i=0;i<nf;i++){ pollfd q={fds[i],POLLIN,0}; poll(&q,1,3000); close(fds[i]); } if(m.n>D_MAXL)m.n=D_MAXL; bool given=give(m); if(!given){ std::lock_guard<std::mutex> g(pm); if(panel.p){ bool whole=m.n&&!(m.l[0].flags&1)&&m.l[0].dst[0]<=0&&m.l[0].dst[1]<=0&&m.l[0].dst[0]+m.l[0].dst[2]>=W&&m.l[0].dst[1]+m.l[0].dst[3]>=H; if(!whole)for(int y=0;y<H;y++)memset(panel.p+(size_t)y*panel.row,0,(size_t)W*4); for(uint32_t i=0;i<m.n;i++)draw(m.l[i],i==0); flush(0,H); } } if(!frames++){ say("first picture: %u layers%s",m.n,given?", put together by the phone":""); app_event("picture"); } if(!given)tell(D_DONE,m.seq); }
static void alloc(int s,DMsg&m,std::set<uint64_t>&mine){ size_t n=((m.size+4095)&~4095ull)+D_META; uint32_t id=0; int f=m.size&&m.size<1ull<<31?heap(n,&id):-1; if(f>=0){ struct stat st; void*p=fstat(f,&st)?MAP_FAILED:mmap(nullptr,n,PROT_READ|PROT_WRITE,MAP_SHARED,f,0); if(p==MAP_FAILED){ close(f); f=-1; } else { auto b=std::make_shared<Pic>(); b->p=(uint8_t*)p; b->n=n; b->id=id; { std::lock_guard<std::mutex> g(bm); pics[st.st_ino]=b; } { std::lock_guard<std::mutex> g(sm); strides[st.st_ino]=m.stride; } m.seq=st.st_ino; mine.insert(st.st_ino); } } if(f<0)say("no memory for a picture of %dx%d (%llu bytes): %s",m.w,m.h,(unsigned long long)m.size,strerror(errno)); put(s,m,f); if(f>=0)close(f); }
static void drop(uint64_t ino){ { std::lock_guard<std::mutex> g(bm); pics.erase(ino); } std::lock_guard<std::mutex> g(sm); strides.erase(ino); }'''

assert s.count(show_alloc_old) == 1
show_alloc_new = '''static void wait_fence(int&fd){ if(fd<0)return; pollfd p={fd,POLLIN,0}; poll(&p,1,200); close(fd); fd=-1; }
static int submit_ctrlq_fence(){
  if(!panel.gpu||card()<0)return -1;
  drm_virtgpu_execbuffer x{}; x.flags=VIRTGPU_EXECBUF_FENCE_FD_OUT; x.fence_fd=-1;
  return !xioctl(card(),DRM_IOCTL_VIRTGPU_EXECBUFFER,&x)&&x.fence_fd>=0?x.fence_fd:-1;
}
static void arm_fence(int&fd){
  wait_fence(fd);
  fd=submit_ctrlq_fence();
}
static bool try_scanout_blob(const DMsg&m,int dy0,int dy1,P&out_pic){
  if(!panel.gpu||m.n!=1)return false;
  const DLayer&d=m.l[0];
  if((d.flags&1)||d.dst[0]!=0||d.dst[1]!=0||d.dst[2]!=W||d.dst[3]!=H)return false;
  if((d.fmt!=11&&d.fmt!=12)||d.alpha<0.996f)return false;
  int cw=d.crop[2]>0?d.crop[2]:W,ch=d.crop[3]>0?d.crop[3]:H;
  if(d.crop[0]!=0||d.crop[1]!=0||cw!=W||ch!=H)return false;
  P b=pic(d.ino); uint32_t st=0;
  { std::lock_guard<std::mutex> g(sm); auto it=strides.find(d.ino); if(it!=strides.end())st=it->second; }
  if(!b||!b->id||b->dmabuf_fd<0||st<(uint32_t)W*4||(size_t)st*(size_t)H>b->n)return false;
  if(!b->fb_id||b->fb_stride!=st){
    if(b->fb_id){ uint32_t old=b->fb_id; xioctl(panel.fd,DRM_IOCTL_MODE_RMFB,&old); b->fb_id=0; }
    drm_prime_handle ph{}; ph.fd=b->dmabuf_fd;
    if(xioctl(panel.fd,DRM_IOCTL_PRIME_FD_TO_HANDLE,&ph)){
      static bool logged=false;
      if(!logged){ logged=true; say("display: prime import failed: %s",strerror(errno)); }
      return false;
    }
    drm_mode_fb_cmd2 fb{}; fb.width=(uint32_t)W; fb.height=(uint32_t)H;
    fb.pixel_format=0x34325258; /* XR24 (virtio_gpu primary plane format; pixels are RGBA/RGBX) */
    fb.handles[0]=ph.handle; fb.pitches[0]=st; fb.offsets[0]=0;
    int r=xioctl(panel.fd,DRM_IOCTL_MODE_ADDFB2,&fb);
    int err=errno;
    drm_gem_close gc{}; gc.handle=ph.handle; xioctl(panel.fd,DRM_IOCTL_GEM_CLOSE,&gc);
    if(r){
      static bool logged=false;
      if(!logged){ logged=true; say("display: blob addfb2 failed: %s",strerror(err)); }
      return false;
    }
    b->fb_id=fb.fb_id; b->fb_stride=st;
  }
  if(b->fb_id!=panel.cur_fb){
    if(!flip_fb(b->fb_id)){
      static bool logged=false;
      if(!logged){ logged=true; say("display: blob flip failed: %s",strerror(errno)); }
      return false;
    }
    panel.cur_fb=b->fb_id;
    panel.active_pic=b;
  } else {
    flush_fb(b->fb_id,dy0,dy1);
  }
  out_pic=b;
  static bool announced=false;
  if(!announced){ announced=true; say("display: zero-copy scanout active"); }
  return true;
}
static void show(DMsg&m,int*fds,int nf){
  for(int i=0;i<nf;i++){ pollfd q={fds[i],POLLIN,0}; poll(&q,1,3000); close(fds[i]); }
  if(m.n>D_MAXL)m.n=D_MAXL;
  int dy0=(m.hz>=0&&m.dpi>m.hz&&m.dpi<=H)?m.hz:0;
  int dy1=(m.hz>=0&&m.dpi>m.hz&&m.dpi<=H)?m.dpi:H;
  bool given=give(m),direct=false,deferred=false;
  if(!given){
    P scanned;
    int fence_fd=-1;
    {
      std::lock_guard<std::mutex> g(pm);
      direct=try_scanout_blob(m,dy0,dy1,scanned);
      if(direct){
        fence_fd=submit_ctrlq_fence();
      } else if(panel.p[0]){
        bool whole=m.n&&!(m.l[0].flags&1)&&m.l[0].dst[0]<=0&&m.l[0].dst[1]<=0&&m.l[0].dst[0]+m.l[0].dst[2]>=W&&m.l[0].dst[1]+m.l[0].dst[3]>=H;
        bool partial=whole&&(dy0>0||dy1<H)&&(dy1-dy0)<H/2&&panel.cur_fb==panel.fb[panel.cur];
        if(partial){
          wait_fence(panel.fence[panel.cur]);
          for(uint32_t i=0;i<m.n;i++)draw(m.l[i],i==0,panel.p[panel.cur],dy0,dy1);
          flush_fb(panel.fb[panel.cur],dy0,dy1);
          arm_fence(panel.fence[panel.cur]);
        } else {
          int next=(panel.p[1]&&panel.cur_fb==panel.fb[0])?1:0;
          wait_fence(panel.fence[next]);
          if(!whole)for(int y=0;y<H;y++)memset(panel.p[next]+(size_t)y*panel.row,0,(size_t)W*4);
          for(uint32_t i=0;i<m.n;i++)draw(m.l[i],i==0,panel.p[next],0,H);
          if(panel.fb[next]!=panel.cur_fb&&flip_fb(panel.fb[next])){
            panel.cur=next; panel.cur_fb=panel.fb[next]; panel.active_pic.reset();
          } else {
            flush_fb(panel.fb[next],dy0,dy1);
          }
          arm_fence(panel.fence[next]);
        }
      }
    }
    if(direct&&fence_fd>=0){
      defer_done(fence_fd,m.seq,std::move(scanned));
      deferred=true;
    }
  }
  uint64_t f0=frames; frames=f0+1;
  if(!f0){ say("first picture: %u layers%s",m.n,given?", put together by the phone":direct?", zero-copy":""); app_event("picture"); }
  if(!given&&!deferred)tell(D_DONE,m.seq);
}
static void alloc(int s,DMsg&m,std::set<uint64_t>&mine){
  size_t n=((m.size+4095)&~4095ull)+D_META;
  uint32_t id=0; int f=m.size&&m.size<1ull<<31?heap(n,&id):-1;
  if(f>=0){
    size_t map_n=id?((n+16383)&~(size_t)16383):n;
    struct stat st; void*p=fstat(f,&st)?MAP_FAILED:mmap(nullptr,map_n,PROT_READ|PROT_WRITE,MAP_SHARED,f,0);
    if(p==MAP_FAILED){ close(f); f=-1; }
    else {
      auto b=std::make_shared<Pic>(); b->p=(uint8_t*)p; b->n=map_n; b->id=id;
      if(id)b->dmabuf_fd=fcntl(f,F_DUPFD_CLOEXEC,0);
      { std::lock_guard<std::mutex> g(bm); pics[st.st_ino]=b; }
      { std::lock_guard<std::mutex> g(sm); strides[st.st_ino]=m.stride; }
      m.seq=st.st_ino; mine.insert(st.st_ino);
    }
  }
  if(f<0)say("no memory for a picture of %dx%d (%llu bytes): %s",m.w,m.h,(unsigned long long)m.size,strerror(errno));
  put(s,m,f); if(f>=0)close(f);
}
static void drop(uint64_t ino){
  { std::lock_guard<std::mutex> g(bm); pics.erase(ino); }
  std::lock_guard<std::mutex> g(sm); strides.erase(ino);
}'''
s = s.replace(show_alloc_old, show_alloc_new)

# Replace screen_forget() to release active_pic and fences cleanly
forget_old = 'void screen_forget(){ { std::lock_guard<std::mutex> g(bm); pics.clear(); } { std::lock_guard<std::mutex> g(sm); strides.clear(); } frames=0; asleep=0; std::lock_guard<std::mutex> g(pm); if(panel.p){ for(int y=0;y<H;y++)memset(panel.p+(size_t)y*panel.row,0,(size_t)W*4); flush(0,H); } }'
assert s.count(forget_old) == 1
forget_new = '''void screen_forget(){
  { std::lock_guard<std::mutex> g(bm); pics.clear(); }
  { std::lock_guard<std::mutex> g(sm); strides.clear(); }
  frames=0; asleep=0;
  std::lock_guard<std::mutex> g(pm);
  wait_fence(panel.fence[0]); wait_fence(panel.fence[1]);
  if(panel.p[0]){
    for(int y=0;y<H;y++)memset(panel.p[0]+(size_t)y*panel.row,0,(size_t)W*4);
    if(panel.cur_fb!=panel.fb[0]&&flip_fb(panel.fb[0])){ panel.cur=0; panel.cur_fb=panel.fb[0]; }
    else flush_fb(panel.fb[0],0,H);
  }
  panel.active_pic.reset();
}'''
s = s.replace(forget_old, forget_new)

p.write_text(s)
