"""Hand each picture of the guest to the Mac before the next one is drawn."""
from pathlib import Path
p=Path('ios/guest/screen.cc')
s=p.read_text()

# All pictures are drawn into the same memory, which QEMU copies when it gets to
# the order for it. The next picture often came first, and the Mac showed parts of
# both. Orders are followed in turn, so wait for the fence of an empty one.
start='static void show(DMsg&m,int*fds,int nf){'
assert s.count(start)==1
s=s.replace(start,'''static void settle() {
    static const bool gpu=[]{ // software rendering has no such orders
        int on=0;
        drm_virtgpu_getparam q{};
        q.param=VIRTGPU_PARAM_3D_FEATURES;
        q.value=(uint64_t)&on;
        return !xioctl(panel.fd,DRM_IOCTL_VIRTGPU_GETPARAM,&q) && on;
    }();
    if(!gpu || card()<0)return;
    drm_virtgpu_execbuffer x{};
    x.flags=VIRTGPU_EXECBUF_FENCE_FD_OUT;
    x.fence_fd=-1;
    if(xioctl(card(),DRM_IOCTL_VIRTGPU_EXECBUFFER,&x) || x.fence_fd<0) {
        static bool said;
        if(!said)say("graphics: fence: %s",strerror(errno));
        said=true;
        return;
    }
    pollfd p={x.fence_fd,POLLIN,0};
    poll(&p,1,200);
    close(x.fence_fd);
}
'''+start)
draw='draw(m.l[i],i==0); flush(0,H);'
assert s.count(draw)==1
s=s.replace(draw,draw+' settle();')
p.write_text(s)
