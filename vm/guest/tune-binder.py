#!/usr/bin/env python3
"""Build a tuned msh Binder runtime from the pinned iDroidmony checkout.

Optimizations over upstream iDroidmony a6cef246 runtime/:
- Probe FUTEX_LOCK_PI once at arena init and use priority-inheritance locking on
  A->l when the guest kernel enables CONFIG_FUTEX_PI, preventing RT priority
  inversion against SCHED_RR render_service threads; fall back cleanly to
  mypid()-keyed FUTEX_WAIT (0 gettid syscalls) on stock kernels.
- Fetch tid once per binder_ioctl instead of 10-14 times per round trip, and
  use zero-syscall process-local futexes for Local::fl and Local::thl.
- Cache fd -> binder context in Local::fdctx[256] (eliminating fstat() per
  BINDER_WRITE_READ for multi-domain services) and cache Thread* per (ctx, tp)
  in Local::thc (eliminating global A->l lock on every binder_ioctl lookup).
- Batch up to 64 T_FD handles per transaction into a single SCM_RIGHTS
  sendmsg()/recvmsg() datagram instead of one syscall per fence/dma-buf.
- Maintain O(1) per-Proc Node/Ref lists and free-buffer list so binder_died()
  and proc_end() never scan 24,576 hash buckets while holding A->l.
- Unroll 64-bit general-register memcpy/memset in runtime/main.cc.

Usage: python3 vm/guest/tune-binder.py [iDroidmony_checkout] [output_dir]
"""
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile

REV = 'a6cef246bb6b3aa2d47d4608f46430f91b525c4a'
EXPECTED_ENTRY = 0x2000010000


def find_tool(name, extra_dirs):
    for d in extra_dirs:
        p = Path(d) / name
        if p.is_file() and os.access(p, os.X_OK):
            return str(p)
    found = shutil.which(name)
    if not found:
        raise FileNotFoundError(f'Missing required tool: {name}')
    return found


def replace_once(text, old, new, label):
    count = text.count(old)
    if count != 1:
        raise AssertionError(f'{label}: expected 1 match, found {count}')
    return text.replace(old, new, 1)


def patch_arena_h(path):
    s = path.read_text()
    s = replace_once(
        s,
        'void lock(Lock&l); void unlock(Lock&l);',
        'void lock(Lock&l,u32 tid=0); void unlock(Lock&l,u32 tid=0); void pi_probe();',
        'arena.h lock decl',
    )
    s = replace_once(
        s,
        'struct Buf{ Buf*n,*p; u64 off,size,dsz,osz; bool freed,async; Txn*t; Node*node; Buf*next_free; };',
        'struct Buf{ Buf*n,*p; u64 off,size,dsz,osz; bool freed,async; Txn*t; Node*node; Buf*next_free,*prev_free; };',
        'arena.h Buf',
    )
    s = replace_once(
        s,
        'struct Ref{ Work w0; Proc*p; Node*node; u32 h; int strong,weak; Death*death; Ref*nh,*nn,*pn; };',
        'struct Ref{ Work w0; Proc*p; Node*node; u32 h; int strong,weak; Death*death; Ref*nh,*nn,*pn,*prnx,*prpr; };',
        'arena.h Ref',
    )
    s = replace_once(
        s,
        'struct Node{ Work w; Proc*p; u64 ptr,cookie; int strong,weak,lstrong; bool told,pend,toldw,pendw,async_busy,fds,secctx,queued; Q async; Ref*refs; Node*nx; };',
        'struct Node{ Work w; Proc*p; u64 ptr,cookie; int strong,weak,lstrong; bool told,pend,toldw,pendw,async_busy,fds,secctx,queued; Q async; Ref*refs; Node*nx,*pnx,*ppr; };',
        'arena.h Node',
    )
    s = replace_once(
        s,
        'struct Txn{ Work w; Thread*from; Txn*fparent; Proc*to; Thread*tot; Txn*tparent; Buf*b; Node*node; u32 code,flags,euid,pid,rpid; u64 token,ftoken,sec; int nfd; bool reply,need; Txn*next; };',
        'struct Txn{ Work w; Thread*from; Txn*fparent; Proc*to; Thread*tot; Txn*tparent; Buf*b; Node*node; u32 code,flags,euid,pid,rpid; u64 token,ftoken,sec,fd_batch; int nfd; bool reply,need; Txn*next; };',
        'arena.h Txn',
    )
    s = replace_once(
        s,
        'struct Proc{ u32 pid; int ctx; bool used,dead; u32 euid; u64 ubase,size; u64 cap; Q todo; Work waiting; int nwait,maxth,started,requested; Buf*bufs; Thread*th[64]; u32 nexth; u32 pins; char label[96]; int idx; u64 freeasync; Death*told; };',
        'struct Proc{ u32 pid; int ctx; bool used,dead; u32 euid; u64 ubase,size; u64 cap; Q todo; Work waiting; int nwait,maxth,started,requested; Buf*bufs,*free_bufs; Thread*th[64]; u32 nexth; u32 pins; char label[96]; int idx; u64 freeasync; Death*told; Node*nodes; Ref*refs; };',
        'arena.h Proc',
    )
    s = replace_once(
        s,
        'struct Arena{ u64 magic; Lock l; u32 ready; Node*mgr[3]; u32 mgruid[3];',
        'struct Arena{ u64 magic; Lock l; u32 ready; u32 pi_ok; Node*mgr[3]; u32 mgruid[3];',
        'arena.h Arena',
    )
    path.write_text(s)


def patch_arena_cc(path):
    s = path.read_text()
    s = replace_once(
        s,
        'A->boot_pid=(u32)sc(N_getpid); __atomic_store_n(&A->magic,m|1,__ATOMIC_RELEASE);',
        'A->boot_pid=(u32)sc(N_getpid); pi_probe(); __atomic_store_n(&A->magic,m|1,__ATOMIC_RELEASE);',
        'arena.cc daemon_main pi_probe',
    )
    path.write_text(s)


def patch_main_cc(path):
    s = path.read_text()
    s = replace_once(
        s,
        'extern "C" { void*memcpy(void*d,const void*s,u64 n){ u8*a=(u8*)d; const u8*b=(const u8*)s; for(;n>=8;n-=8,a+=8,b+=8)((U8*)a)->v=((const U8*)b)->v; while(n--){ *a++=*b++; asm volatile(""); } return d; }\n'
        'void*memset(void*d,int c,u64 n){ u8*a=(u8*)d; while(n--){ *a++=c; asm volatile(""); } return d; }',
        'extern "C" { void*memcpy(void*d,const void*s,u64 n){ u8*a=(u8*)d; const u8*b=(const u8*)s; '
        'for(;n>=32;n-=32,a+=32,b+=32){ u64 v0=((const U8*)b)->v,v1=((const U8*)(b+8))->v,v2=((const U8*)(b+16))->v,v3=((const U8*)(b+24))->v; '
        '((U8*)a)->v=v0; ((U8*)(a+8))->v=v1; ((U8*)(a+16))->v=v2; ((U8*)(a+24))->v=v3; asm volatile("":::"memory"); } '
        'for(;n>=8;n-=8,a+=8,b+=8){ ((U8*)a)->v=((const U8*)b)->v; asm volatile("":::"memory"); } '
        'while(n--){ *a++=*b++; asm volatile(""); } return d; }\n'
        'void*memset(void*d,int c,u64 n){ u8*a=(u8*)d; u64 w=(u8)c*0x0101010101010101ul; '
        'for(;n>=32;n-=32,a+=32){ ((U8*)a)->v=w; ((U8*)(a+8))->v=w; ((U8*)(a+16))->v=w; ((U8*)(a+24))->v=w; asm volatile("":::"memory"); } '
        'for(;n>=8;n-=8,a+=8){ ((U8*)a)->v=w; asm volatile("":::"memory"); } '
        'while(n--){ *a++=(u8)c; asm volatile(""); } return d; }',
        'main.cc memcpy/memset',
    )
    path.write_text(s)


def patch_binder_cc(path):
    s = path.read_text()

    # 1. Replace lock/unlock with PI-capable + zero-gettid fast paths + process-local llock/lunlock
    s = replace_once(
        s,
        'void lock(Lock&l){ static_assert(sizeof(u32)==4); u32 me=(u32)sc(N_gettid); for(int i=0;;i++){ u32 z=0; if(__atomic_compare_exchange_n(&l.w,&z,me,false,__ATOMIC_ACQUIRE,__ATOMIC_RELAXED))return; if(i<100){ asm volatile("yield"); continue; }\n'
        '    u32 o=z&0x7fffffff; if(!(z&0x80000000)&&!__atomic_compare_exchange_n(&l.w,&z,z|0x80000000,false,__ATOMIC_RELAXED,__ATOMIC_RELAXED))continue;\n'
        '    me|=0x80000000; /* others may sleep beside this one, and the owner wakes only one: who has slept wakes the next, whether there is one or not */ if(fwait(&l.w,o|0x80000000,20000000)==-110&&l.w==(o|0x80000000)&&sc(N_kill+1,o,0)==-3){ u32 w=o|0x80000000; if(__atomic_compare_exchange_n(&l.w,&w,me,false,__ATOMIC_ACQUIRE,__ATOMIC_RELAXED))return; } } }  // its owner was killed: take it over\n'
        'void unlock(Lock&l){ if(__atomic_exchange_n(&l.w,0,__ATOMIC_RELEASE)&0x80000000)fwake(&l.w,1); }',
        '''static bool use_pi(){ u32 v=__atomic_load_n(&A->pi_ok,__ATOMIC_ACQUIRE); return v==2; }
void pi_probe(){ u32 dummy=0; i64 r=sc(N_futex,(u64)&dummy,6,0,0,0,0); bool ok=(r==0); if(ok)sc(N_futex,(u64)&dummy,7,0,0,0,0); __atomic_store_n(&A->pi_ok,ok?2u:1u,__ATOMIC_RELEASE); }
static void llock(Lock&l){ u32 z=0; if(__atomic_compare_exchange_n(&l.w,&z,1,false,__ATOMIC_ACQUIRE,__ATOMIC_RELAXED))return; for(int i=0;i<64;i++){ z=0; if(__atomic_compare_exchange_n(&l.w,&z,1,false,__ATOMIC_ACQUIRE,__ATOMIC_RELAXED))return; asm volatile("yield"); } for(;;){ if(__atomic_exchange_n(&l.w,2,__ATOMIC_ACQUIRE)==0)return; fwait(&l.w,2,-1); } }
static void lunlock(Lock&l){ if(__atomic_exchange_n(&l.w,0,__ATOMIC_RELEASE)==2)fwake(&l.w,1); }
void lock(Lock&l,u32 tid){ static_assert(sizeof(u32)==4);
  if(use_pi()){ u32 me=tid?tid:(u32)sc(N_gettid);
    for(int i=0;;i++){ u32 z=0; if(__atomic_compare_exchange_n(&l.w,&z,me,false,__ATOMIC_ACQUIRE,__ATOMIC_RELAXED))return; if(i<16){ asm volatile("yield"); continue; }
      i64 r=sc(N_futex,(u64)&l.w,6,0,0,0,0); if(r==0)return; if(r==-EINTR)continue;
      if(r==-3){ u32 cur=__atomic_load_n(&l.w,__ATOMIC_ACQUIRE); if(cur){ i64 r2=sc(N_futex,(u64)&l.w,6,0,0,0,0); if(r2==0)return; if(r2==-3&&__atomic_load_n(&l.w,__ATOMIC_ACQUIRE)==cur&&__atomic_compare_exchange_n(&l.w,&cur,me,false,__ATOMIC_ACQUIRE,__ATOMIC_RELAXED))return; } continue; }
      u64 ts[2]={0,200000}; sc(101,(u64)ts,0); } }
  u32 me=mypid(); for(int i=0;;i++){ u32 z=0; if(__atomic_compare_exchange_n(&l.w,&z,me,false,__ATOMIC_ACQUIRE,__ATOMIC_RELAXED))return; if(i<100){ asm volatile("yield"); continue; }
    u32 o=z&0x7fffffff; if(!(z&0x80000000)&&!__atomic_compare_exchange_n(&l.w,&z,z|0x80000000,false,__ATOMIC_RELAXED,__ATOMIC_RELAXED))continue;
    me|=0x80000000; if(fwait(&l.w,o|0x80000000,20000000)==-110&&l.w==(o|0x80000000)&&sc(N_kill,o,0)==-3){ u32 w=o|0x80000000; if(__atomic_compare_exchange_n(&l.w,&w,me,false,__ATOMIC_ACQUIRE,__ATOMIC_RELAXED))return; } } }
void unlock(Lock&l,u32 tid){
  if(use_pi()){ u32 me=tid?tid:(u32)sc(N_gettid); u32 e=me; if(__atomic_compare_exchange_n(&l.w,&e,0,false,__ATOMIC_RELEASE,__ATOMIC_RELAXED))return; sc(N_futex,(u64)&l.w,7,0,0,0,0); return; }
  if(__atomic_exchange_n(&l.w,0,__ATOMIC_RELEASE)&0x80000000)fwake(&l.w,1); }''',
        'binder.cc lock/unlock',
    )

    # 2. Expand Local with fdctx[256], thl, thc[3][64], batched in[2048], and fast ctx_of + me_fast
    s = replace_once(
        s,
        'struct Local{ u32 pid; Proc*p[3]; int fd[3]; int sock; Lock fl; struct{ u64 id; int fd; }in[1024]; }; static Local*L_;',
        'struct Local{ u32 pid; Proc*p[3]; int fd[3]; int sock; Lock fl,thl; u8 fdctx[256]; struct{ u64 tp; Thread*th; }thc[3][128]; struct{ u64 id; u32 idx; int fd; }in[2048]; }; static Local*L_;',
        'binder.cc Local',
    )
    s = replace_once(
        s,
        'if(!l->p[ctx])return -ENOMEM; l->fd[ctx]=(int)fd; void watch_me(u32); watch_me(l->pid); return fd; }\n'
        'static int ctx_of(u64 fd){ Local*l=loc(); int n=0,c=-1; for(int i=0;i<3;i++)if(l->p[i]){ n++; c=i; } if(n<2)return c; int k=ctx_real((int)fd); return k>=0&&l->p[k]?k:-1; }',
        'if(!l->p[ctx])return -ENOMEM; l->fd[ctx]=(int)fd; if(fd>=0&&fd<256)__atomic_store_n(&l->fdctx[fd],(u8)(ctx+1),__ATOMIC_RELEASE); void watch_me(u32); watch_me(l->pid); return fd; }\n'
        'static int ctx_of(u64 fd){ Local*l=loc(); if(fd<256){ u8 v=__atomic_load_n(&l->fdctx[fd],__ATOMIC_ACQUIRE); if(v&&l->p[v-1])return (int)v-1; } int n=0,c=-1; for(int i=0;i<3;i++)if(l->p[i]){ n++; c=i; } if(n<2)return c; int k=ctx_real((int)fd); if(k>=0&&fd<256)__atomic_store_n(&l->fdctx[fd],(u8)(k+1),__ATOMIC_RELEASE); return k>=0&&l->p[k]?k:-1; }',
        'binder.cc binder_open & ctx_of',
    )
    s = replace_once(
        s,
        'lock(A->l); p->ubase=r; p->size=n; p->freeasync=n/2; Buf*b=anew<Buf>(); b->freed=true; b->size=n; p->bufs=b; unlock(A->l);',
        'u32 tid=use_pi()?(u32)sc(N_gettid):0; lock(A->l,tid); p->ubase=r; p->size=n; p->freeasync=n/2; Buf*b=anew<Buf>(); b->freed=true; b->size=n; p->bufs=b; p->free_bufs=b; unlock(A->l,tid);',
        'binder.cc binder_mmap free_bufs',
    )

    # 3. Add me_fast() right after me()
    s = replace_once(
        s,
        'static Thread*me(Proc*p){ u64 t=tls(); Thread**h=&p->th[(t>>12^t>>6)&63]; for(Thread*x=*h;x;x=x->nx)if(x->tp==t)return x; Thread*x=anew<Thread>(); x->p=p; x->tp=t; x->todo.init(); x->done.type=W_DONE; x->nx=*h; *h=x; return x; }',
        'static Thread*me(Proc*p){ u64 t=tls(); Thread**h=&p->th[(t>>12^t>>6)&63]; for(Thread*x=*h;x;x=x->nx)if(x->tp==t)return x; Thread*x=anew<Thread>(); x->p=p; x->tp=t; x->todo.init(); x->done.type=W_DONE; x->nx=*h; *h=x; return x; }\n'
        'static Thread*me_fast(Local*l,int c,Proc*p,u32 tid){ u64 t=tls(); u32 idx=(u32)((t>>12^t>>6)&127); llock(l->thl); if(l->thc[c][idx].tp==t){ Thread*x=l->thc[c][idx].th; lunlock(l->thl); return x; } lunlock(l->thl); lock(A->l,tid); Thread*x=me(p); unlock(A->l,tid); llock(l->thl); l->thc[c][idx].tp=t; l->thc[c][idx].th=x; lunlock(l->thl); return x; }',
        'binder.cc me_fast',
    )

    # 4. O(1) per-Proc Node & Ref lists + O(1) free-buffer list
    s = replace_once(
        s,
        'static Node*node_get(Proc*p,u64 ptr,u64 cookie,u32 fl,bool make){ Node**h=&A->nh[hsh((u64)p,ptr)&8191]; for(Node*n=*h;n;n=n->nx)if(n->p==p&&n->ptr==ptr)return n; if(!make)return 0; Node*n=anew<Node>(); n->p=p; n->ptr=ptr; n->cookie=cookie; n->fds=fl&0x100; n->secctx=fl&0x1000; n->async.init(); n->w.type=W_NODE; n->nx=*h; *h=n; return n; }\n'
        'static void node_gone(Node*n){ Node**h=&A->nh[hsh((u64)n->p,n->ptr)&8191]; while(*h&&*h!=n)h=&(*h)->nx; if(*h)*h=n->nx; if(n->w.n)qdel(&n->w); adel(n); }',
        'static Node*node_get(Proc*p,u64 ptr,u64 cookie,u32 fl,bool make){ Node**h=&A->nh[hsh((u64)p,ptr)&8191]; for(Node*n=*h;n;n=n->nx)if(n->p==p&&n->ptr==ptr)return n; if(!make)return 0; Node*n=anew<Node>(); n->p=p; n->ptr=ptr; n->cookie=cookie; n->fds=fl&0x100; n->secctx=fl&0x1000; n->async.init(); n->w.type=W_NODE; n->nx=*h; *h=n; n->pnx=p->nodes; if(p->nodes)p->nodes->ppr=n; p->nodes=n; return n; }\n'
        'static void node_gone(Node*n){ if(n->p){ if(n->ppr)n->ppr->pnx=n->pnx; else if(n->p->nodes==n)n->p->nodes=n->pnx; if(n->pnx)n->pnx->ppr=n->ppr; n->pnx=n->ppr=0; Node**h=&A->nh[hsh((u64)n->p,n->ptr)&8191]; while(*h&&*h!=n)h=&(*h)->nx; if(*h)*h=n->nx; } if(n->w.n)qdel(&n->w); adel(n); }',
        'binder.cc node_get/node_gone',
    )
    s = replace_once(
        s,
        'static Ref*ref_for(Proc*p,Node*n){ u32 k=hsh((u64)p,(u64)n)&16383; for(Ref*r=A->rn[k];r;r=r->nn)if(r->p==p&&r->node==n)return r; Ref*r=anew<Ref>(); r->p=p; r->node=n; bool mgr=n==A->mgr[p->ctx]; if(mgr)r->h=0; else { u32 h=p->nexth; while(ref_h(p,h)||!h)h++; r->h=h; p->nexth=h+1; } r->nn=A->rn[k]; A->rn[k]=r; Ref**q=&A->rh[hsh((u64)p,r->h)&16383]; r->nh=*q; *q=r; r->pn=n->refs; n->refs=r; return r; }\n'
        'static void ref_gone(Ref*r){ Ref**q=&A->rn[hsh((u64)r->p,(u64)r->node)&16383]; while(*q&&*q!=r)q=&(*q)->nn; if(*q)*q=r->nn; q=&A->rh[hsh((u64)r->p,r->h)&16383]; while(*q&&*q!=r)q=&(*q)->nh; if(*q)*q=r->nh; q=&r->node->refs; while(*q&&*q!=r)q=&(*q)->pn; if(*q)*q=r->pn; if(r->h&&r->h<r->p->nexth)r->p->nexth=r->h; if(r->death){ if(r->death->w.n)qdel(&r->death->w); if(r->death->sent)r->death->orphan=true; else adel(r->death); } adel(r); }',
        'static Ref*ref_for(Proc*p,Node*n){ u32 k=hsh((u64)p,(u64)n)&16383; for(Ref*r=A->rn[k];r;r=r->nn)if(r->p==p&&r->node==n)return r; Ref*r=anew<Ref>(); r->p=p; r->node=n; bool mgr=n==A->mgr[p->ctx]; if(mgr)r->h=0; else { u32 h=p->nexth; while(ref_h(p,h)||!h)h++; r->h=h; p->nexth=h+1; } r->nn=A->rn[k]; A->rn[k]=r; Ref**q=&A->rh[hsh((u64)p,r->h)&16383]; r->nh=*q; *q=r; r->pn=n->refs; n->refs=r; r->prnx=p->refs; if(p->refs)p->refs->prpr=r; p->refs=r; return r; }\n'
        'static void ref_gone(Ref*r){ if(r->prpr)r->prpr->prnx=r->prnx; else if(r->p->refs==r)r->p->refs=r->prnx; if(r->prnx)r->prnx->prpr=r->prpr; r->prnx=r->prpr=0; Ref**q=&A->rn[hsh((u64)r->p,(u64)r->node)&16383]; while(*q&&*q!=r)q=&(*q)->nn; if(*q)*q=r->nn; q=&A->rh[hsh((u64)r->p,r->h)&16383]; while(*q&&*q!=r)q=&(*q)->nh; if(*q)*q=r->nh; q=&r->node->refs; while(*q&&*q!=r)q=&(*q)->pn; if(*q)*q=r->pn; if(r->h&&r->h<r->p->nexth)r->p->nexth=r->h; if(r->death){ if(r->death->w.n)qdel(&r->death->w); if(r->death->sent)r->death->orphan=true; else adel(r->death); } adel(r); }',
        'binder.cc ref_for/ref_gone',
    )
    s = replace_once(
        s,
        'static Buf*balloc(Proc*p,u64 n,bool async){ n=(n+15)&~15ul; if(!n)n=16; if(async&&p->freeasync<n+64)return 0; Buf*best=0; for(Buf*b=p->bufs;b;b=b->n)if(b->freed&&b->size>=n&&(!best||b->size<best->size)){ best=b; if(b->size==n)break; } if(!best)return 0; if(best->size>n){ Buf*r=anew<Buf>(); r->off=best->off+n; r->size=best->size-n; r->freed=true; r->p=best; r->n=best->n; if(r->n)r->n->p=r; best->n=r; best->size=n; } best->freed=false; best->async=async; best->t=0; best->node=0; best->dsz=best->osz=0; if(async)p->freeasync-=n+64; return best; }\n'
        'static void bfree(Proc*p,Buf*b){ if(b->async)p->freeasync+=b->size+64; b->freed=true; if(b->n&&b->n->freed){ Buf*x=b->n; b->size+=x->size; b->n=x->n; if(b->n)b->n->p=b; adel(x); } if(b->p&&b->p->freed){ Buf*x=b->p; x->size+=b->size; x->n=b->n; if(x->n)x->n->p=x; adel(b); } }',
        'static void free_add(Proc*p,Buf*b){ b->prev_free=0; b->next_free=p->free_bufs; if(p->free_bufs)p->free_bufs->prev_free=b; p->free_bufs=b; }\n'
        'static void free_del(Proc*p,Buf*b){ if(b->prev_free)b->prev_free->next_free=b->next_free; else if(p->free_bufs==b)p->free_bufs=b->next_free; if(b->next_free)b->next_free->prev_free=b->prev_free; b->next_free=b->prev_free=0; }\n'
        'static Buf*balloc(Proc*p,u64 n,bool async){ n=(n+15)&~15ul; if(!n)n=16; if(async&&p->freeasync<n+64)return 0; Buf*best=0; for(Buf*b=p->free_bufs;b;b=b->next_free)if(b->size>=n&&(!best||b->size<best->size)){ best=b; if(b->size==n)break; } if(!best)return 0; free_del(p,best); if(best->size>n){ Buf*r=anew<Buf>(); r->off=best->off+n; r->size=best->size-n; r->freed=true; r->p=best; r->n=best->n; if(r->n)r->n->p=r; best->n=r; best->size=n; free_add(p,r); } best->freed=false; best->async=async; best->t=0; best->node=0; best->dsz=best->osz=0; if(async)p->freeasync-=n+64; return best; }\n'
        'static void bfree(Proc*p,Buf*b){ if(b->async)p->freeasync+=b->size+64; b->freed=true; if(b->n&&b->n->freed){ Buf*x=b->n; free_del(p,x); b->size+=x->size; b->n=x->n; if(b->n)b->n->p=b; adel(x); } if(b->p&&b->p->freed){ Buf*x=b->p; x->size+=b->size; x->n=b->n; if(x->n)x->n->p=x; adel(b); } else free_add(p,b); }',
        'binder.cc balloc/bfree',
    )

    # 5. Batched SCM_RIGHTS fd_send_batch / fd_take_batch (up to 64 fds per datagram)
    s = replace_once(
        s,
        'struct Msgh{ u64 name; u32 nlen,p0; u64 iov,niov,ctl,cl; u32 fl,p1; }; struct Ctl{ u64 len; int lvl,ty; int fd,pad; };\n'
        'static bool fd_send(Proc*to,u64 id,int fd){ Sun2 s; int n=sname(to->pid,0,s); u64 iov[2]={(u64)&id,8}; Ctl c={20,1,1,fd,0}; Msgh m={(u64)&s,(u32)n,0,(u64)iov,1,(u64)&c,sizeof c,0,0}; static int out; int o=out; if(!o||loc()->sock==0){ o=sock_of(0,0); } if(o<0)return false; i64 r; do r=sc(211,o,(u64)&m,0); while(r==-EINTR); if(r!=8)say("msh binder: file to %d: error %d\\n",(u64)to->pid,r); return r==8; }\n'
        'static int fd_take(u64 id){ Local*l=loc(); lock(l->fl); int got=-1; for(auto&e:l->in)if(e.id==id){ got=e.fd; e.id=0; break; } while(got<0){ u64 k=0,iov[2]={(u64)&k,8}; Ctl c={}; Msgh m={0,0,0,(u64)iov,1,(u64)&c,sizeof c,0,0}; i64 r=sc(212,l->sock,(u64)&m,0x40000040); if(r==-EINTR)continue; if(r!=8||c.len<20)break; if(k==id){ got=c.fd; break; } bool put=false; for(auto&e:l->in)if(!e.id){ e.id=k; e.fd=c.fd; put=true; break; } if(!put)sc(N_close,c.fd); } unlock(l->fl); return got; }',
        '''enum{ MAX_FDB=64 };
struct Msgh{ u64 name; u32 nlen,p0; u64 iov,niov,ctl,cl; u32 fl,p1; };
struct FdHdr{ u64 id; u32 chunk,count; };
struct CtlB{ u64 len; int lvl,ty; int fds[MAX_FDB]; };
static bool fd_send_batch(Proc*to,u64 id,u32 chunk,const int*fds,int cnt){
  Sun2 s; int n=sname(to->pid,0,s); FdHdr h={id,chunk,(u32)cnt}; u64 iov[2]={(u64)&h,sizeof h};
  CtlB c={}; c.len=16+(u64)cnt*4; c.lvl=1; c.ty=1; for(int i=0;i<cnt;i++)c.fds[i]=fds[i];
  u64 cl=(c.len+7)&~7ul; Msgh m={(u64)&s,(u32)n,0,(u64)iov,1,(u64)&c,cl,0,0};
  int o=sock_of(0,0); if(o<0)return false;
  i64 r; do r=sc(211,o,(u64)&m,0); while(r==-EINTR);
  if(r!=(i64)sizeof h)say("msh binder: files(%d) to %d: error %d\\n",(u64)cnt,(u64)to->pid,r);
  return r==(i64)sizeof h;
}
static void fd_take_batch(u64 id,u32 chunk,int*out,int cnt){
  for(int i=0;i<cnt;i++)out[i]=-1;
  u32 base=chunk*MAX_FDB;
  Local*l=loc(); llock(l->fl); int got=0;
  for(auto&e:l->in)if(e.id==id&&e.idx>=base&&e.idx<base+(u32)cnt){ u32 k=e.idx-base; if(out[k]<0){ out[k]=e.fd; got++; } else sc(N_close,e.fd); e.id=0; if(got==cnt)break; }
  while(got<cnt){
    FdHdr h={}; u64 iov[2]={(u64)&h,sizeof h}; CtlB c={}; Msgh m={0,0,0,(u64)iov,1,(u64)&c,sizeof c,0,0};
    i64 r=sc(212,l->sock,(u64)&m,0x40000040); if(r==-EINTR)continue;
    if(r!=(i64)sizeof h||c.len<20)break;
    int nf=(int)((c.len-16)/4); if(nf>(int)h.count)nf=(int)h.count; if(nf>MAX_FDB)nf=MAX_FDB;
    if(h.id==id&&h.chunk==chunk){ for(int i=0;i<nf;i++){ if(i<cnt&&out[i]<0){ out[i]=c.fds[i]; got++; } else sc(N_close,c.fds[i]); } break; }
    u32 ob=h.chunk*MAX_FDB;
    for(int i=0;i<nf;i++){ bool put=false; for(auto&e:l->in)if(!e.id){ e.id=h.id; e.idx=ob+(u32)i; e.fd=c.fds[i]; put=true; break; } if(!put)sc(N_close,c.fds[i]); }
  }
  lunlock(l->fl);
}''',
        'binder.cc fd_send_batch/fd_take_batch',
    )

    # 6. Thread tid through transact, do_write, do_read, binder_ioctl, and use batched fd_send_batch / fd_take_batch
    s = replace_once(
        s,
        'static u32 transact(Proc*p,Thread*th,const Td&d,bool reply){ Proc*to=0; Thread*tt=0; Node*node=0; Txn*in=0; bool ow=!reply&&(d.flags&1);\n'
        '  lock(A->l); if(reply){ in=th->stack; if(!in||in->tot!=th){ unlock(A->l); return BR_FAILED; } tt=in->from; if(!tt||tt->p->dead){ in_done(th,in); unlock(A->l); return BR_DEAD_REPLY; } to=tt->p; }\n'
        '  else { if((u32)d.target){ Ref*r=ref_h(p,(u32)d.target); if(!r||r->strong<=0){ /* a weak reference does not keep the object: it may be gone */ unlock(A->l); return BR_FAILED; } node=r->node; } else node=A->mgr[p->ctx]; if(!node||!node->p||node->p->dead){ unlock(A->l); return BR_DEAD_REPLY; } to=node->p; if(!ow)for(Txn*x=th->stack;x;x=x->tot==th?x->tparent:x->fparent)if(x->from&&x->from->p==to&&x->from!=th){ tt=x->from; break; } }\n'
        '  if(!to->ubase){ unlock(A->l); return BR_DEAD_REPLY; } u64 dz=(d.dsize+7)&~7ul,oz=(d.osize+7)&~7ul; int ll=!reply&&node->secctx?(int)strlen(p->label)+1:0; if(d.dsize>BUFSZ||d.osize>BUFSZ){ unlock(A->l); return BR_FAILED; } Buf*b=balloc(to,dz+oz+((ll+7)&~7),ow); if(!b){ unlock(A->l); say("msh binder: %d -> %d: no room for %d bytes\\n",(u64)p->pid,(u64)to->pid,d.dsize); return BR_FAILED; }\n'
        '  to->pins++; Txn*t=anew<Txn>(); if(node)node->strong++; unlock(A->l);\n'
        '  u8*w=bdata(to,b); if(d.dsize)memcpy(w,(void*)d.data,d.dsize); if(d.osize)memcpy(w+dz,(void*)d.offs,d.osize); if(ll)memcpy(w+dz+oz,p->label,ll);\n'
        '  int nf=0; u64*of=(u64*)(w+dz); u32 bad=0; lock(A->l); u64 done=0; for(u64 i=0;i<d.osize/8;i++,done++){ if(of[i]+24>d.dsize||(of[i]&3)){ bad=BR_FAILED; break; } Obj*x=(Obj*)(w+of[i]);\n'
        '    if(x->type==T_BINDER||x->type==T_WBINDER){ Node*n=node_get(p,x->h,x->cookie,x->flags,true); Ref*r=ref_for(to,n); bool s=x->type==T_BINDER; ref_inc(r,s,th); x->type=s?T_HANDLE:T_WHANDLE; x->h=r->h; x->cookie=0; }\n'
        '    else if(x->type==T_HANDLE||x->type==T_WHANDLE){ Node*n; if((u32)x->h){ Ref*r=ref_h(p,(u32)x->h); if(!r||(x->type==T_HANDLE&&r->strong<=0)){ bad=BR_FAILED; break; } n=r->node; } else n=A->mgr[p->ctx]; if(!n){ bad=BR_FAILED; break; } bool s=x->type==T_HANDLE; if(n->p==to){ x->type=s?T_BINDER:T_WBINDER; x->h=n->ptr; x->cookie=n->cookie; if(s)n->strong++; else n->weak++; node_note(n); } else { Ref*r=ref_for(to,n); ref_inc(r,s); x->h=r->h; x->cookie=0; } }\n'
        '    else if(x->type==T_FD){ x->cookie=((u64)t-ARENA)<<20|(__atomic_add_fetch(&A->ready,1,__ATOMIC_RELAXED)&0xffff)<<4|1; nf++; } // a drawing with many pictures has a file for each\n'
        '    else { say("msh binder: %d -> %d, call %d: object %d has the unknown type %x\\n",(u64)p->pid,(u64)to->pid,(u64)d.code,i,(u64)x->type); bad=BR_FAILED; break; } }\n'
        '  b->dsz=d.dsize; b->osz=bad?done*8:d.osize; b->node=node; b->t=t; if(nf&&!bad){ unlock(A->l); for(u64 i=0;i<done&&!bad;i++){ Obj*x=(Obj*)(w+of[i]); if(x->type==T_FD&&!fd_send(to,x->cookie,(int)x->h))bad=BR_FAILED; } lock(A->l); }\n'
        '  if(!bad&&(to->dead||(node&&!node->p)))bad=BR_DEAD_REPLY; if(bad){ if(bad==BR_FAILED)say("msh binder: %d -> %d, call %d: refused at object %d of %d\\n",(u64)p->pid,(u64)to->pid,(u64)d.code,done,d.osize/8); b->t=0; b->async=false; if(ow)to->freeasync+=b->size+64; buf_done(to,b); adel(t); if(reply&&bad==BR_DEAD_REPLY)in_done(th,in); unpin(to); unlock(A->l); return bad; } unpin(to);\n'
        '  t->w.type=W_TXN; t->to=to; t->b=b; t->node=node; t->code=d.code; t->flags=d.flags; t->euid=ids.e; t->pid=t->rpid=p->pid; /* Linux hides the sender of a call without answer; HarmonyOS\' kernel names it, and the picture service drops nameless drawings */ own(th); t->token=th->otoken?th->otoken:ids.token; t->ftoken=th->oftoken; t->nfd=nf; t->reply=reply; t->sec=ll?b->off+dz+oz:~0ul;\n'
        '  if(reply){ tt->stack=in->fparent; in_done(th,in); qadd(tt->todo,&t->w); tdone(th); if(tt->waiting&&tt->procwork){} wake(tt); }\n'
        '  else if(!ow){ t->need=true; t->from=th; t->fparent=th->stack; th->stack=t; th->deferred=true; if(tt){ qadd(tt->todo,&t->w); wake(tt); } else { qadd(to->todo,&t->w); wake_proc(to); } }\n'
        '  else { tdone(th); if(node->async_busy)qadd(node->async,&t->w); else { node->async_busy=true; qadd(to->todo,&t->w); wake_proc(to); } }\n'
        '  unlock(A->l); return 0; }',
        '''static u32 transact(Proc*p,Thread*th,const Td&d,bool reply,u32 tid){ Proc*to=0; Thread*tt=0; Node*node=0; Txn*in=0; bool ow=!reply&&(d.flags&1);
  lock(A->l,tid); if(reply){ in=th->stack; if(!in||in->tot!=th){ unlock(A->l,tid); return BR_FAILED; } tt=in->from; if(!tt||tt->p->dead){ in_done(th,in); unlock(A->l,tid); return BR_DEAD_REPLY; } to=tt->p; }
  else { if((u32)d.target){ Ref*r=ref_h(p,(u32)d.target); if(!r||r->strong<=0){ unlock(A->l,tid); return BR_FAILED; } node=r->node; } else node=A->mgr[p->ctx]; if(!node||!node->p||node->p->dead){ unlock(A->l,tid); return BR_DEAD_REPLY; } to=node->p; if(!ow)for(Txn*x=th->stack;x;x=x->tot==th?x->tparent:x->fparent)if(x->from&&x->from->p==to&&x->from!=th){ tt=x->from; break; } }
  if(!to->ubase){ unlock(A->l,tid); return BR_DEAD_REPLY; } u64 dz=(d.dsize+7)&~7ul,oz=(d.osize+7)&~7ul; int ll=!reply&&node->secctx?(int)strlen(p->label)+1:0; if(d.dsize>BUFSZ||d.osize>BUFSZ){ unlock(A->l,tid); return BR_FAILED; } Buf*b=balloc(to,dz+oz+((ll+7)&~7),ow); if(!b){ unlock(A->l,tid); say("msh binder: %d -> %d: no room for %d bytes\\n",(u64)p->pid,(u64)to->pid,d.dsize); return BR_FAILED; }
  to->pins++; Txn*t=anew<Txn>(); if(node)node->strong++;
  bool small=(d.dsize+d.osize)<=1024;
  if(!small)unlock(A->l,tid);
  u8*w=bdata(to,b); if(d.dsize)memcpy(w,(void*)d.data,d.dsize); if(d.osize)memcpy(w+dz,(void*)d.offs,d.osize); if(ll)memcpy(w+dz+oz,p->label,ll);
  int nf=0; u64*of=(u64*)(w+dz); u32 bad=0; if(!small)lock(A->l,tid);
  u64 done=0; for(u64 i=0;i<d.osize/8;i++,done++){ if(of[i]+24>d.dsize||(of[i]&3)){ bad=BR_FAILED; break; } Obj*x=(Obj*)(w+of[i]);
    if(x->type==T_BINDER||x->type==T_WBINDER){ Node*n=node_get(p,x->h,x->cookie,x->flags,true); Ref*r=ref_for(to,n); bool s=x->type==T_BINDER; ref_inc(r,s,th); x->type=s?T_HANDLE:T_WHANDLE; x->h=r->h; x->cookie=0; }
    else if(x->type==T_HANDLE||x->type==T_WHANDLE){ Node*n; if((u32)x->h){ Ref*r=ref_h(p,(u32)x->h); if(!r||(x->type==T_HANDLE&&r->strong<=0)){ bad=BR_FAILED; break; } n=r->node; } else n=A->mgr[p->ctx]; if(!n){ bad=BR_FAILED; break; } bool s=x->type==T_HANDLE; if(n->p==to){ x->type=s?T_BINDER:T_WBINDER; x->h=n->ptr; x->cookie=n->cookie; if(s)n->strong++; else n->weak++; node_note(n); } else { Ref*r=ref_for(to,n); ref_inc(r,s); x->h=r->h; x->cookie=0; } }
    else if(x->type==T_FD){ nf++; }
    else { say("msh binder: %d -> %d, call %d: object %d has the unknown type %x\\n",(u64)p->pid,(u64)to->pid,(u64)d.code,i,(u64)x->type); bad=BR_FAILED; break; } }
  u64 fdb=0; if(nf&&!bad){ fdb=((u64)t-ARENA)<<20|((u64)(__atomic_add_fetch(&A->ready,1,__ATOMIC_RELAXED)&0xffff)<<4)|1; }
  b->dsz=d.dsize; b->osz=bad?done*8:d.osize; b->node=node; b->t=t;
  if(nf&&!bad){ unlock(A->l,tid); int fds[MAX_FDB]; int cnt=0; u32 chunk=0;
    for(u64 i=0;i<done&&!bad;i++){ Obj*x=(Obj*)(w+of[i]); if(x->type!=T_FD)continue; fds[cnt++]=(int)x->h;
      if(cnt==MAX_FDB){ if(!fd_send_batch(to,fdb,chunk,fds,cnt))bad=BR_FAILED; cnt=0; chunk++; } }
    if(cnt&&!bad&&!fd_send_batch(to,fdb,chunk,fds,cnt))bad=BR_FAILED;
    lock(A->l,tid); }
  if(!bad&&(to->dead||(node&&!node->p)))bad=BR_DEAD_REPLY; if(bad){ if(bad==BR_FAILED)say("msh binder: %d -> %d, call %d: refused at object %d of %d\\n",(u64)p->pid,(u64)to->pid,(u64)d.code,done,d.osize/8); b->t=0; b->async=false; if(ow)to->freeasync+=b->size+64; buf_done(to,b); adel(t); if(reply&&bad==BR_DEAD_REPLY)in_done(th,in); unpin(to); unlock(A->l,tid); return bad; } unpin(to);
  t->w.type=W_TXN; t->to=to; t->b=b; t->node=node; t->code=d.code; t->flags=d.flags; t->euid=ids.e; t->pid=t->rpid=p->pid; own(th); t->token=th->otoken?th->otoken:ids.token; t->ftoken=th->oftoken; t->nfd=nf; t->fd_batch=fdb; t->reply=reply; t->sec=ll?b->off+dz+oz:~0ul;
  if(reply){ tt->stack=in->fparent; in_done(th,in); qadd(tt->todo,&t->w); tdone(th); wake(tt); }
  else if(!ow){ t->need=true; t->from=th; t->fparent=th->stack; th->stack=t; th->deferred=true; if(tt){ qadd(tt->todo,&t->w); wake(tt); } else { qadd(to->todo,&t->w); wake_proc(to); } }
  else { tdone(th); if(node->async_busy)qadd(node->async,&t->w); else { node->async_busy=true; qadd(to->todo,&t->w); wake_proc(to); } }
  unlock(A->l,tid); return 0; }''',
        'binder.cc transact',
    )

    # 7. do_write with tid
    s = replace_once(
        s,
        'static i64 do_write(Proc*p,Thread*th,Bwr*b){ u8*s=(u8*)b->wbuf+b->wdone,*e=(u8*)b->wbuf+b->wsize; while(s+4<=e&&!th->err){ u32 c=*(u32*)s; u8*a=s+4; s=a+(c>>16&0x3fff); if(s>e)return -EINVAL; u64 v=0; if((c>>16&0x3fff)>=8)memcpy(&v,a,8); u32 h=(u32)v; if((c>>16&0x3fff)==4)h=*(u32*)a; switch(c){\n'
        '    case BC_TRANSACTION: case BC_REPLY: case BC_TRANSACTION_SG: case BC_REPLY_SG:{ Td d; memcpy(&d,a,64); if(u32 r=transact(p,th,d,c==BC_REPLY||c==BC_REPLY_SG)){ if(c==BC_REPLY||c==BC_REPLY_SG){ lock(A->l); Txn*in=th->stack; if(in&&in->tot==th&&r==BR_FAILED){ reply_dead(in,BR_FAILED); in_done(th,in); } unlock(A->l); } /* as in the kernel: who answers learns nothing of the failure, who calls gets only the error. A second word would stay unread and end the thread\'s next call before it is sent; that call then goes out later, with its data long gone */ th->err=c==BC_REPLY||c==BC_REPLY_SG?BR_COMPLETE:r; } break; }\n'
        '    case BC_FREE:{ lock(A->l); Buf*x=p->bufs; while(x&&(x->freed||p->ubase+x->off!=v))x=x->n; if(x)buf_done(p,x); unlock(A->l); break; }\n'
        '    case BC_INCREFS: case BC_ACQUIRE: case BC_RELEASE: case BC_DECREFS:{ lock(A->l); Ref*r=ref_h(p,h); if(!r&&!h&&A->mgr[p->ctx]&&A->mgr[p->ctx]->p!=p&&(c==BC_INCREFS||c==BC_ACQUIRE))r=ref_for(p,A->mgr[p->ctx]); if(r&&c==BC_ACQUIRE&&r->strong<=0&&r->node->strong<=0)r=0; /* nobody has held it any more: it cannot be brought back, only the owner can send it again */ if(r){ if(c==BC_INCREFS||c==BC_ACQUIRE)ref_inc(r,c==BC_ACQUIRE); else ref_put(r,c==BC_RELEASE); } unlock(A->l); break; }\n'
        '    case BC_INCREFS_DONE: case BC_ACQUIRE_DONE:{ lock(A->l); Node*n=node_get(p,v,0,0,false); if(n&&(c==BC_ACQUIRE_DONE?n->pend:n->pendw)){ (c==BC_ACQUIRE_DONE?n->pend:n->pendw)=false; node_note(n); } unlock(A->l); break; } case BC_REGISTER: lock(A->l); th->looper|=L_REG; if(p->requested>0){ p->requested--; p->started++; } unlock(A->l); break; case BC_ENTER: th->looper|=L_ENTER; break; case BC_EXIT: th->looper=0; break;\n'
        '    case BC_REQ_DEATH: case BC_CLR_DEATH:{ h=*(u32*)a; u64 ck; memcpy(&ck,a+4,8); lock(A->l); Ref*r=ref_h(p,h); if(r){ if(c==BC_REQ_DEATH){ if(!r->death){ r->death=anew<Death>(); r->death->cookie=ck; r->death->w.type=W_DEAD; if(!r->node->p||r->node->p->dead){ qadd(p->todo,&r->death->w); wake_proc(p); } } } else if(r->death){ Death*x=r->death; r->death=0; if(x->sent)x->late=true; else { if(x->w.n)qdel(&x->w); x->w.type=W_CLEARED; if(th->looper){ qadd(th->todo,&x->w); } else { qadd(p->todo,&x->w); wake_proc(p); } } } } unlock(A->l); break; }\n'
        '    // Until the one who was told of a death has said so, nobody may hear that the notice is given up: the program frees then what the teller still uses\n'
        '    case BC_DEAD_DONE:{ lock(A->l); Death**q=&p->told; while(*q&&(*q)->cookie!=v)q=&(*q)->next; if(Death*x=*q){ *q=x->next; x->next=0; x->sent=false; if(x->late){ x->w.type=W_CLEARED; if(th->looper)qadd(th->todo,&x->w); else { qadd(p->todo,&x->w); wake_proc(p); } } else if(x->orphan)adel(x); } unlock(A->l); break; } default: say("msh binder: command %x\\n",(u64)c); return -EINVAL; } b->wdone=s-(u8*)b->wbuf; } return 0; }',
        '''static i64 do_write(Proc*p,Thread*th,Bwr*b,u32 tid){ u8*s=(u8*)b->wbuf+b->wdone,*e=(u8*)b->wbuf+b->wsize; while(s+4<=e&&!th->err){ u32 c=*(u32*)s; u8*a=s+4; s=a+(c>>16&0x3fff); if(s>e)return -EINVAL; u64 v=0; if((c>>16&0x3fff)>=8)memcpy(&v,a,8); u32 h=(u32)v; if((c>>16&0x3fff)==4)h=*(u32*)a; switch(c){
    case BC_TRANSACTION: case BC_REPLY: case BC_TRANSACTION_SG: case BC_REPLY_SG:{ Td d; memcpy(&d,a,64); if(u32 r=transact(p,th,d,c==BC_REPLY||c==BC_REPLY_SG,tid)){ if(c==BC_REPLY||c==BC_REPLY_SG){ lock(A->l,tid); Txn*in=th->stack; if(in&&in->tot==th&&r==BR_FAILED){ reply_dead(in,BR_FAILED); in_done(th,in); } unlock(A->l,tid); } th->err=c==BC_REPLY||c==BC_REPLY_SG?BR_COMPLETE:r; } break; }
    case BC_FREE:{ lock(A->l,tid); Buf*x=p->bufs; while(x&&(x->freed||p->ubase+x->off!=v))x=x->n; if(x)buf_done(p,x); unlock(A->l,tid); break; }
    case BC_INCREFS: case BC_ACQUIRE: case BC_RELEASE: case BC_DECREFS:{ lock(A->l,tid); Ref*r=ref_h(p,h); if(!r&&!h&&A->mgr[p->ctx]&&A->mgr[p->ctx]->p!=p&&(c==BC_INCREFS||c==BC_ACQUIRE))r=ref_for(p,A->mgr[p->ctx]); if(r&&c==BC_ACQUIRE&&r->strong<=0&&r->node->strong<=0)r=0; if(r){ if(c==BC_INCREFS||c==BC_ACQUIRE)ref_inc(r,c==BC_ACQUIRE); else ref_put(r,c==BC_RELEASE); } unlock(A->l,tid); break; }
    case BC_INCREFS_DONE: case BC_ACQUIRE_DONE:{ lock(A->l,tid); Node*n=node_get(p,v,0,0,false); if(n&&(c==BC_ACQUIRE_DONE?n->pend:n->pendw)){ (c==BC_ACQUIRE_DONE?n->pend:n->pendw)=false; node_note(n); } unlock(A->l,tid); break; } case BC_REGISTER: lock(A->l,tid); th->looper|=L_REG; if(p->requested>0){ p->requested--; p->started++; } unlock(A->l,tid); break; case BC_ENTER: th->looper|=L_ENTER; break; case BC_EXIT: th->looper=0; break;
    case BC_REQ_DEATH: case BC_CLR_DEATH:{ h=*(u32*)a; u64 ck; memcpy(&ck,a+4,8); lock(A->l,tid); Ref*r=ref_h(p,h); if(r){ if(c==BC_REQ_DEATH){ if(!r->death){ r->death=anew<Death>(); r->death->cookie=ck; r->death->w.type=W_DEAD; if(!r->node->p||r->node->p->dead){ qadd(p->todo,&r->death->w); wake_proc(p); } } } else if(r->death){ Death*x=r->death; r->death=0; if(x->sent)x->late=true; else { if(x->w.n)qdel(&x->w); x->w.type=W_CLEARED; if(th->looper){ qadd(th->todo,&x->w); } else { qadd(p->todo,&x->w); wake_proc(p); } } } } unlock(A->l,tid); break; }
    case BC_DEAD_DONE:{ lock(A->l,tid); Death**q=&p->told; while(*q&&(*q)->cookie!=v)q=&(*q)->next; if(Death*x=*q){ *q=x->next; x->next=0; x->sent=false; if(x->late){ x->w.type=W_CLEARED; if(th->looper)qadd(th->todo,&x->w); else { qadd(p->todo,&x->w); wake_proc(p); } } else if(x->orphan)adel(x); } unlock(A->l,tid); break; } default: say("msh binder: command %x\\n",(u64)c); return -EINVAL; } b->wdone=s-(u8*)b->wbuf; } return 0; }''',
        'binder.cc do_write',
    )

    # 8. do_read with tid and batched fd_take_batch
    s = replace_once(
        s,
        'static i64 do_read(Proc*p,Thread*th,Bwr*b,bool nonblock){ u8*o=(u8*)b->rbuf,*s=o+b->rdone,*e=o+b->rsize; auto p32=[&](u32 v){ *(u32*)s=v; s+=4; }; auto p64=[&](u64 v){ memcpy(s,&v,8); s+=8; }; if(!b->rdone)p32(BR_NOOP);\n'
        '  bool got=false,pw=false,first=true; for(;;){ if(th->err){ p32(th->err); th->err=0; got=true; break; }\n'
        '    lock(A->l); u32 seen=__atomic_load_n(&th->ev,__ATOMIC_ACQUIRE); Work*w=0; if(th->err){ unlock(A->l); continue; }\n'
        '    // As in the kernel, whether this read may take work of the whole process is decided once, before anything is read: a thread that only fetches the "sent" of a one-way call must not be given a stranger\'s call on top, it may hold locks that one needs.\n'
        '    if(first){ pw=!th->stack&&th->looper&&th->todo.empty(); first=false; } if(!th->todo.empty())w=th->todo.h.n; else if(pw&&!p->todo.empty())w=p->todo.h.n;\n'
        '    if(!w){ if(got){ unlock(A->l); break; } if(nonblock){ unlock(A->l); return -EAGAIN; } th->deferred=false; if(pw){ th->procwork=true; if(!th->waiting){ th->waiting=true; th->wq.p=&p->waiting; th->wq.n=p->waiting.n; p->waiting.n->p=&th->wq; p->waiting.n=&th->wq; p->nwait++; } } unlock(A->l);\n'
        '      i64 r=0; for(int i=0;i<60&&__atomic_load_n(&th->ev,__ATOMIC_ACQUIRE)==seen;i++)asm volatile("yield"); if(__atomic_load_n(&th->ev,__ATOMIC_ACQUIRE)==seen)r=fwait(&th->ev,seen); if(th->waiting){ lock(A->l); if(th->waiting){ qdel(&th->wq); th->waiting=false; p->nwait--; } unlock(A->l); } if(r==-EINTR&&__atomic_load_n(&th->ev,__ATOMIC_ACQUIRE)==seen){ b->rdone=s-o; return -EINTR; } first=true; continue; }\n'
        '    if((u64)(e-s)<80){ unlock(A->l); break; }\n'
        '    if(w->type==W_NODE){ Node*n=(Node*)w; qdel(w); u64 a=n->ptr,ck=n->cookie; bool st=wanted(n),wk=wantedw(n); auto say4=[&](u32 c){ p32(c); p64(a); p64(ck); got=true; };\n'
        '      if(wk&&!n->toldw){ n->toldw=n->pendw=true; say4(BR_INCREFS); } if(st&&!n->told){ n->told=n->pend=true; say4(BR_ACQUIRE); } if(!st&&n->told){ n->told=false; say4(BR_RELEASE); } if(!wk){ if(n->toldw){ n->toldw=false; say4(BR_DECREFS); } node_gone(n); } unlock(A->l); continue; }\n'
        '    if(w->type==W_DONE){ qdel(w); if(th->ndone){ th->ndone--; qadd(th->todo,w); } unlock(A->l); p32(BR_COMPLETE); got=true; continue; }\n'
        '    if(w->type==W_DEAD){ Death*x=(Death*)w; qdel(w); x->sent=true; x->next=p->told; p->told=x; p32(BR_DEAD_BINDER); p64(x->cookie); unlock(A->l); got=true; break; } if(w->type==W_CLEARED){ Death*x=(Death*)w; qdel(w); u64 ck=x->cookie; adel(x); unlock(A->l); p32(BR_CLEAR_DONE); p64(ck); got=true; continue; }\n'
        '    Txn*t=(Txn*)w; qdel(w); Buf*bf=t->b; Td d={}; d.code=t->code; d.flags=t->flags; d.pid=t->pid; d.euid=t->euid; if(t->node){ d.target=t->node->ptr; d.cookie=t->node->cookie;  /* the news of the first reference waits for the thread that sent the object, whose own reference keeps it until then: taken away and told here, that thread could let go before this one has come to it */ } d.dsize=bf->dsz; d.osize=bf->osz; d.data=p->ubase+bf->off; d.offs=d.data+((bf->dsz+7)&~7ul); th->token=0; u64 sec=t->sec; int nf=t->nfd; bool rep=t->reply;\n'
        '    if(!rep){ th->rpid=t->rpid; ((u64*)&th->token)[0]=t->token; th->ftoken=t->ftoken; } if(t->need){ t->tot=th; t->tparent=th->stack; th->stack=t; } else { bf->t=0; txn_free(t); }\n'
        '    bool spawn=!rep&&p->requested==0&&p->nwait==0&&p->started<p->maxth&&(th->looper&(L_REG|L_ENTER)); if(spawn)p->requested++; unlock(A->l);\n'
        '    if(nf){ u8*dd=(u8*)bdata(p,bf); u64*oo=(u64*)(dd+((d.dsize+7)&~7ul)); for(u64 i=0;i<d.osize/8;i++){ Obj*x=(Obj*)(dd+oo[i]); if(x->type==T_FD){ x->h=(u32)fd_take(x->cookie); x->cookie=0; } } }\n'
        '    if(spawn)*(u32*)o=BR_SPAWN; if(sec!=~0ul){ p32(BR_TRANSACTION_SEC); memcpy(s,&d,64); s+=64; p64(p->ubase+sec); } else { p32(rep?BR_REPLY:BR_TRANSACTION); memcpy(s,&d,64); s+=64; } got=true; break; }\n'
        '  b->rdone=s-o; return 0; }',
        '''static i64 do_read(Proc*p,Thread*th,Bwr*b,bool nonblock,u32 tid){ u8*o=(u8*)b->rbuf,*s=o+b->rdone,*e=o+b->rsize; auto p32=[&](u32 v){ *(u32*)s=v; s+=4; }; auto p64=[&](u64 v){ memcpy(s,&v,8); s+=8; }; if(!b->rdone)p32(BR_NOOP);
  bool got=false,pw=false,first=true; for(;;){ if(th->err){ p32(th->err); th->err=0; got=true; break; }
    lock(A->l,tid); u32 seen=__atomic_load_n(&th->ev,__ATOMIC_ACQUIRE); Work*w=0; if(th->err){ unlock(A->l,tid); continue; }
    if(first){ pw=!th->stack&&th->looper&&th->todo.empty(); first=false; } if(!th->todo.empty())w=th->todo.h.n; else if(pw&&!p->todo.empty())w=p->todo.h.n;
    if(!w){ if(got){ unlock(A->l,tid); break; } if(nonblock){ unlock(A->l,tid); return -EAGAIN; } th->deferred=false; if(pw){ th->procwork=true; if(!th->waiting){ th->waiting=true; th->wq.p=&p->waiting; th->wq.n=p->waiting.n; p->waiting.n->p=&th->wq; p->waiting.n=&th->wq; p->nwait++; } } unlock(A->l,tid);
      i64 r=0; for(int i=0;i<60&&__atomic_load_n(&th->ev,__ATOMIC_ACQUIRE)==seen;i++)asm volatile("yield"); if(__atomic_load_n(&th->ev,__ATOMIC_ACQUIRE)==seen)r=fwait(&th->ev,seen); if(th->waiting){ lock(A->l,tid); if(th->waiting){ qdel(&th->wq); th->waiting=false; p->nwait--; } unlock(A->l,tid); } if(r==-EINTR&&__atomic_load_n(&th->ev,__ATOMIC_ACQUIRE)==seen){ b->rdone=s-o; return -EINTR; } first=true; continue; }
    if((u64)(e-s)<80){ unlock(A->l,tid); break; }
    if(w->type==W_NODE){ Node*n=(Node*)w; qdel(w); u64 a=n->ptr,ck=n->cookie; bool st=wanted(n),wk=wantedw(n); auto say4=[&](u32 c){ p32(c); p64(a); p64(ck); got=true; };
      if(wk&&!n->toldw){ n->toldw=n->pendw=true; say4(BR_INCREFS); } if(st&&!n->told){ n->told=n->pend=true; say4(BR_ACQUIRE); } if(!st&&n->told){ n->told=false; say4(BR_RELEASE); } if(!wk){ if(n->toldw){ n->toldw=false; say4(BR_DECREFS); } node_gone(n); } unlock(A->l,tid); continue; }
    if(w->type==W_DONE){ qdel(w); if(th->ndone){ th->ndone--; qadd(th->todo,w); } unlock(A->l,tid); p32(BR_COMPLETE); got=true; continue; }
    if(w->type==W_DEAD){ Death*x=(Death*)w; qdel(w); x->sent=true; x->next=p->told; p->told=x; p32(BR_DEAD_BINDER); p64(x->cookie); unlock(A->l,tid); got=true; break; } if(w->type==W_CLEARED){ Death*x=(Death*)w; qdel(w); u64 ck=x->cookie; adel(x); unlock(A->l,tid); p32(BR_CLEAR_DONE); p64(ck); got=true; continue; }
    Txn*t=(Txn*)w; qdel(w); Buf*bf=t->b; Td d={}; d.code=t->code; d.flags=t->flags; d.pid=t->pid; d.euid=t->euid; if(t->node){ d.target=t->node->ptr; d.cookie=t->node->cookie; } d.dsize=bf->dsz; d.osize=bf->osz; d.data=p->ubase+bf->off; d.offs=d.data+((bf->dsz+7)&~7ul); th->token=0; u64 sec=t->sec; int nf=t->nfd; u64 fdb=t->fd_batch; bool rep=t->reply;
    if(!rep){ th->rpid=t->rpid; ((u64*)&th->token)[0]=t->token; th->ftoken=t->ftoken; } if(t->need){ t->tot=th; t->tparent=th->stack; th->stack=t; } else { bf->t=0; txn_free(t); }
    bool spawn=!rep&&p->requested==0&&p->nwait==0&&p->started<p->maxth&&(th->looper&(L_REG|L_ENTER)); if(spawn)p->requested++; unlock(A->l,tid);
    if(nf){ u8*dd=(u8*)bdata(p,bf); u64*oo=(u64*)(dd+((d.dsize+7)&~7ul)); int fds[MAX_FDB]; int idx=0,rem=nf; u32 chunk=0; int cur=0;
      for(u64 i=0;i<d.osize/8;i++){ Obj*x=(Obj*)(dd+oo[i]); if(x->type!=T_FD)continue;
        if(idx==cur){ cur=rem>MAX_FDB?MAX_FDB:rem; fd_take_batch(fdb,chunk,fds,cur); idx=0; rem-=cur; chunk++; }
        x->h=(u32)fds[idx++]; x->cookie=0; } }
    if(spawn)*(u32*)o=BR_SPAWN; if(sec!=~0ul){ p32(BR_TRANSACTION_SEC); memcpy(s,&d,64); s+=64; p64(p->ubase+sec); } else { p32(rep?BR_REPLY:BR_TRANSACTION); memcpy(s,&d,64); s+=64; } got=true; break; }
  b->rdone=s-o; return 0; }''',
        'binder.cc do_read',
    )

    # 9. O(proc_objects) proc_end and binder_died (instead of scanning 24,576 hash buckets!)
    s = replace_once(
        s,
        'static void proc_end(Proc*p){\n'
        '    for(Buf*b=p->bufs,*nx;b;b=nx){ nx=b->n; if(!b->freed)release_objs(p,b); if(!b->freed&&b->node){ Node*n=b->node; n->strong--; if(!n->p&&!n->refs&&n->strong<=0)adel(n); else node_note(n); } adel(b); } p->bufs=0;\n'
        '    for(int k=0;k<16384;k++)for(Ref*r=A->rh[k],*nx;r;r=nx){ nx=r->nh; if(r->p==p){ Node*n=r->node; if(r->strong>0)n->strong--; ref_gone(r); node_left(n); } }\n'
        '    for(Death*x=p->told,*nx;x;x=nx){ nx=x->next; adel(x); } p->told=0; p->used=false; }',
        'static void proc_end(Proc*p){\n'
        '    for(Buf*b=p->bufs,*nx;b;b=nx){ nx=b->n; if(!b->freed)release_objs(p,b); if(!b->freed&&b->node){ Node*n=b->node; n->strong--; if(!n->p&&!n->refs&&n->strong<=0)adel(n); else node_note(n); } adel(b); } p->bufs=0; p->free_bufs=0;\n'
        '    for(Ref*r=p->refs,*nx;r;r=nx){ nx=r->prnx; Node*n=r->node; if(r->strong>0)n->strong--; ref_gone(r); node_left(n); } p->refs=0;\n'
        '    for(Death*x=p->told,*nx;x;x=nx){ nx=x->next; adel(x); } p->told=0; p->used=false; }',
        'binder.cc proc_end',
    )
    s = replace_once(
        s,
        'void binder_died(u32 pid){ lock(A->l); for(int i=0;i<MAXPROC;i++){ Proc*p=&A->proc[i]; if(!p->used||p->dead||p->pid!=pid)continue; p->dead=true;\n'
        '    for(int k=0;k<8192;k++)for(Node*n=A->nh[k],*nx;n;n=nx){ nx=n->nx; if(n->p!=p)continue; if(n->w.n)qdel(&n->w); while(!n->async.empty()){ Txn*t=(Txn*)n->async.h.n; qdel(&t->w); adel(t); } for(Ref*r=n->refs;r;r=r->pn)if(r->death&&!r->death->w.n){ qadd(r->p->todo,&r->death->w); wake_proc(r->p); } if(A->mgr[p->ctx]==n)A->mgr[p->ctx]=0; Node**h=&A->nh[k]; while(*h!=n)h=&(*h)->nx; *h=n->nx; n->p=0; if(!n->refs&&n->strong<=0)adel(n); }\n'
        '    while(!p->todo.empty()){ Work*w=p->todo.h.n; qdel(w); if(w->type==W_TXN){ Txn*t=(Txn*)w; if(t->need)reply_dead(t,BR_DEAD_REPLY); if(t->b)t->b->t=0; adel(t); } }\n'
        '    for(auto&hd:p->th)for(Thread*t=hd,*nx;t;t=nx){ nx=t->nx; while(!t->todo.empty()){ Work*w=t->todo.h.n; qdel(w); if(w->type==W_TXN){ Txn*x=(Txn*)w; if(x->need)reply_dead(x,BR_DEAD_REPLY); if(x->b)x->b->t=0; adel(x); } } for(Txn*x=t->stack;x;){ Txn*y; if(x->tot==t){ y=x->tparent; if(x->from)reply_dead(x,BR_DEAD_REPLY); if(x->b)x->b->t=0; adel(x); } else { y=x->fparent; x->from=0; } x=y; } adel(t); }\n'
        '    if(!p->pins)proc_end(p); } unlock(A->l); }',
        'void binder_died(u32 pid){ u32 tid=use_pi()?(u32)sc(N_gettid):0; lock(A->l,tid); for(int i=0;i<MAXPROC;i++){ Proc*p=&A->proc[i]; if(!p->used||p->dead||p->pid!=pid)continue; p->dead=true;\n'
        '    for(Node*n=p->nodes,*nx;n;n=nx){ nx=n->pnx; n->pnx=n->ppr=0; if(n->w.n)qdel(&n->w); while(!n->async.empty()){ Txn*t=(Txn*)n->async.h.n; qdel(&t->w); adel(t); } for(Ref*r=n->refs;r;r=r->pn)if(r->death&&!r->death->w.n){ qadd(r->p->todo,&r->death->w); wake_proc(r->p); } if(A->mgr[p->ctx]==n)A->mgr[p->ctx]=0; Node**h=&A->nh[hsh((u64)p,n->ptr)&8191]; while(*h&&*h!=n)h=&(*h)->nx; if(*h)*h=n->nx; n->p=0; if(!n->refs&&n->strong<=0)adel(n); } p->nodes=0;\n'
        '    while(!p->todo.empty()){ Work*w=p->todo.h.n; qdel(w); if(w->type==W_TXN){ Txn*t=(Txn*)w; if(t->need)reply_dead(t,BR_DEAD_REPLY); if(t->b)t->b->t=0; adel(t); } }\n'
        '    for(auto&hd:p->th)for(Thread*t=hd,*nx;t;t=nx){ nx=t->nx; while(!t->todo.empty()){ Work*w=t->todo.h.n; qdel(w); if(w->type==W_TXN){ Txn*x=(Txn*)w; if(x->need)reply_dead(x,BR_DEAD_REPLY); if(x->b)x->b->t=0; adel(x); } } for(Txn*x=t->stack;x;){ Txn*y; if(x->tot==t){ y=x->tparent; if(x->from)reply_dead(x,BR_DEAD_REPLY); if(x->b)x->b->t=0; adel(x); } else { y=x->fparent; x->from=0; } x=y; } adel(t); }\n'
        '    if(!p->pins)proc_end(p); } unlock(A->l,tid); }',
        'binder.cc binder_died',
    )

    # 10. binder_ioctl fast me_fast + single tid fetch + unknown-'b' non-binder passthrough
    s = replace_once(
        s,
        '  Local*l=loc(); int c=ctx_of(fd); if(c<0)return false; Proc*p=l->p[c]; lock(A->l); Thread*th=me(p); unlock(A->l); r=0;\n'
        '  switch(cmd&255){ case 1:{ Bwr*b=(Bwr*)arg; if(b->wsize>b->wdone)r=do_write(p,th,b); if(r){ b->rdone=0; return true; } if(b->rsize>b->rdone)r=do_read(p,th,b,false); return true; }\n'
        '  case 5: p->maxth=*(int*)arg; return true; case 7: case 13:{ Obj o={}; if((cmd&255)==13)memcpy(&o,(void*)arg,24); lock(A->l); if(A->mgr[c])r=-16; else { Node*n=node_get(p,o.h,o.cookie,o.flags,true); n->strong++; n->told=n->toldw=true; n->secctx=o.flags&0x1000; A->mgr[c]=n; } unlock(A->l); return true; }\n'
        '  case 8: lock(A->l); { Thread**h=&p->th[(th->tp>>12^th->tp>>6)&63]; if(!th->stack&&th->todo.empty()){ while(*h!=th)h=&(*h)->nx; *h=th->nx; if(th->done.n)qdel(&th->done); adel(th); } } unlock(A->l); return true; case 9: *(int*)arg=8; return true; case 3: case 6: case 16: return true;\n'
        '  case 30: *(u64*)arg=5; return true; case 31: case 32:{ u64*o=(u64*)arg; o[0]=th->token; o[1]=th->ftoken; o[2]=o[3]=0; if((cmd&255)==32)o[4]=th->rpid; return true; } case 33: return true; case 14: case 15:{ if((cmd&255)==15&&(cmd>>16&0x3fff)==8)((u32*)arg)[1]=1; return true; } }\n'
        '  say("msh binder: ioctl %x\\n",(u64)cmd); r=-EINVAL; return true; }',
        '''  Local*l=loc(); int c=ctx_of(fd); if(c<0)return false; Proc*p=l->p[c]; u32 tid=use_pi()?(u32)sc(N_gettid):0; Thread*th=me_fast(l,c,p,tid); r=0;
  switch(cmd&255){ case 1:{ Bwr*b=(Bwr*)arg; if(b->wsize>b->wdone)r=do_write(p,th,b,tid); if(r){ b->rdone=0; return true; } if(b->rsize>b->rdone)r=do_read(p,th,b,false,tid); return true; }
  case 5: p->maxth=*(int*)arg; return true; case 7: case 13:{ Obj o={}; if((cmd&255)==13)memcpy(&o,(void*)arg,24); lock(A->l,tid); if(A->mgr[c])r=-16; else { Node*n=node_get(p,o.h,o.cookie,o.flags,true); n->strong++; n->told=n->toldw=true; n->secctx=o.flags&0x1000; A->mgr[c]=n; } unlock(A->l,tid); return true; }
  case 8:{ u32 cidx=(u32)((th->tp>>12^th->tp>>6)&127),idx=cidx&63; llock(l->thl); if(l->thc[c][cidx].th==th){ l->thc[c][cidx].tp=0; l->thc[c][cidx].th=0; } lunlock(l->thl); lock(A->l,tid); { Thread**h=&p->th[idx]; if(!th->stack&&th->todo.empty()){ while(*h!=th)h=&(*h)->nx; *h=th->nx; if(th->done.n)qdel(&th->done); adel(th); } } unlock(A->l,tid); return true; } case 9: *(int*)arg=8; return true; case 3: case 6: case 16: return true;
  case 30: *(u64*)arg=5; return true; case 31: case 32:{ u64*o=(u64*)arg; o[0]=th->token; o[1]=th->ftoken; o[2]=o[3]=0; if((cmd&255)==32)o[4]=th->rpid; return true; } case 33: return true; case 14: case 15:{ if((cmd&255)==15&&(cmd>>16&0x3fff)==8)((u32*)arg)[1]=1; return true; } }
  if(ctx_real((int)fd)<0){ if(fd<256)__atomic_store_n(&l->fdctx[fd],0,__ATOMIC_RELEASE); return false; }
  static u32 seen[8]; bool log=true; for(u32&x:seen){ u32 v=__atomic_load_n(&x,__ATOMIC_RELAXED); if(v==cmd){ log=false; break; } if(!v){ u32 z=0; if(__atomic_compare_exchange_n(&x,&z,cmd,false,__ATOMIC_RELAXED,__ATOMIC_RELAXED))break; if(z==cmd){ log=false; break; } } }
  if(log)say("msh binder: ioctl %x\\n",(u64)cmd);
  r=-EINVAL; return true; }''',
        'binder.cc binder_ioctl',
    )

    # Also update token_ioctl to pass tid cleanly when use_pi() is active
    s = replace_once(
        s,
        'static i64 token_ioctl(u32 c,u64 a){ Local*l=loc(); Thread*th=0; if(l->p[0]){ lock(A->l); th=me(l->p[0]); unlock(A->l); } if(th)own(th); u32 tid=(u32)sc(N_gettid); bool first=tid==l->pid; switch(c&255){ case 1: *(u64*)a=th&&th->otoken?th->otoken:ids.token; return 0; case 3: *(u64*)a=th?th->oftoken:0; return 0; case 2: if(first||!th){ ids.token=*(u64*)a; if(th)th->otoken=0; } else { th->otoken=*(u64*)a; th->otid=tid; } return 0; case 4: if(th){ th->oftoken=*(u64*)a; th->otid=tid; } return 0;\n'
        '  case 5:{ u32*d=(u32*)a; lock(A->l); Perm*p=*pslot(d[0]); while(p&&p->token!=d[0])p=p->nx; if(!p){ p=anew<Perm>(); p->token=d[0]; p->nx=*pslot(d[0]); *pslot(d[0])=p; } unlock(A->l); memcpy(p->bits,d+1,256); return 0; }\n'
        '  case 6:{ u32 t=*(u32*)a; lock(A->l); Perm**q=pslot(t); while(*q&&(*q)->token!=t)q=&(*q)->nx; if(*q){ Perm*p=*q; *q=p->nx; adel(p); } unlock(A->l); return 0; }\n'
        '  case 7: case 8:{ Pq*q=(Pq*)a; if(q->op>=2048)return -EINVAL; lock(A->l); Perm*p=*pslot(q->token); while(p&&p->token!=q->token)p=p->nx; i64 r=p?0:(c&255)==8?-ENODATA:0; if(p){ if((c&255)==7)r=p->bits[q->op/32]>>(q->op%32)&1; else if(q->yes)p->bits[q->op/32]|=1u<<(q->op%32); else p->bits[q->op/32]&=~(1u<<(q->op%32)); } unlock(A->l); return r; } } return -ENOTTY; }',
        'static i64 token_ioctl(u32 c,u64 a){ Local*l=loc(); u32 tid=(u32)sc(N_gettid); Thread*th=l->p[0]?me_fast(l,0,l->p[0],tid):0; if(th)own(th); bool first=tid==l->pid; switch(c&255){ case 1: *(u64*)a=th&&th->otoken?th->otoken:ids.token; return 0; case 3: *(u64*)a=th?th->oftoken:0; return 0; case 2: if(first||!th){ ids.token=*(u64*)a; if(th)th->otoken=0; } else { th->otoken=*(u64*)a; th->otid=tid; } return 0; case 4: if(th){ th->oftoken=*(u64*)a; th->otid=tid; } return 0;\n'
        '  case 5:{ u32*d=(u32*)a; lock(A->l,tid); Perm*p=*pslot(d[0]); while(p&&p->token!=d[0])p=p->nx; if(!p){ p=anew<Perm>(); p->token=d[0]; p->nx=*pslot(d[0]); *pslot(d[0])=p; } unlock(A->l,tid); memcpy(p->bits,d+1,256); return 0; }\n'
        '  case 6:{ u32 t=*(u32*)a; lock(A->l,tid); Perm**q=pslot(t); while(*q&&(*q)->token!=t)q=&(*q)->nx; if(*q){ Perm*p=*q; *q=p->nx; adel(p); } unlock(A->l,tid); return 0; }\n'
        '  case 7: case 8:{ Pq*q=(Pq*)a; if(q->op>=2048)return -EINVAL; lock(A->l,tid); Perm*p=*pslot(q->token); while(p&&p->token!=q->token)p=p->nx; i64 r=p?0:(c&255)==8?-ENODATA:0; if(p){ if((c&255)==7)r=p->bits[q->op/32]>>(q->op%32)&1; else if(q->yes)p->bits[q->op/32]|=1u<<(q->op%32); else p->bits[q->op/32]&=~(1u<<(q->op%32)); } unlock(A->l,tid); return r; } } return -ENOTTY; }',
        'binder.cc token_ioctl',
    )
    path.write_text(s)


def find_rt_entry(elf_path):
    d = elf_path.read_bytes()
    shoff, = struct.unpack_from('<Q', d, 40)
    shnum, = struct.unpack_from('<H', d, 60)
    sections = [struct.unpack_from('<IIQQQQIIQQ', d, shoff + 64 * i) for i in range(shnum)]
    for sec in sections:
        if sec[1] != 2:  # SHT_SYMTAB
            continue
        strtab = sections[sec[6]][4]
        for k in range(sec[5] // 24):
            name, _, _, _, value, _ = struct.unpack_from('<IBBHQQ', d, sec[4] + 24 * k)
            if d[strtab + name:].split(b'\0', 1)[0] == b'rt_entry':
                return value
    raise RuntimeError('rt_entry symbol not found in built msh')


def main():
    checkout = Path(sys.argv[1] if len(sys.argv) > 1 else 'build/compat/iDroidmony').resolve()
    out_dir = Path(sys.argv[2] if len(sys.argv) > 2 else 'build/guest').resolve()
    out_dir.mkdir(parents=True, exist_ok=True)

    brew = os.environ.get('HOMEBREW_PREFIX', '/opt/homebrew')
    extra = [f'{brew}/opt/llvm/bin', f'{brew}/bin', '/usr/local/opt/llvm/bin', '/usr/local/bin']
    clangxx = find_tool('clang++', extra)
    clang = find_tool('clang', extra)
    lld = find_tool('ld.lld', extra)

    with tempfile.TemporaryDirectory(prefix='macmony-msh-') as tmp:
        work = Path(tmp)
        arc = subprocess.run(['git', '-C', str(checkout), 'archive', REV, 'runtime'],
                             stdout=subprocess.PIPE, check=True)
        subprocess.run(['tar', '-xf', '-', '-C', str(work)], input=arc.stdout, check=True)

        rt = work / 'runtime'
        patch_arena_h(rt / 'arena.h')
        patch_arena_cc(rt / 'arena.cc')
        patch_main_cc(rt / 'main.cc')
        patch_binder_cc(rt / 'binder.cc')

        flags = [
            '-target', 'aarch64-linux-gnu', '-ffreestanding', '-fno-stack-protector',
            '-fno-exceptions', '-fno-rtti', '-fno-threadsafe-statics', '-fno-pic',
            '-fno-asynchronous-unwind-tables', '-mgeneral-regs-only', '-O2',
            '-std=c++20', '-Wall', '-Wno-unused', '-Wno-parentheses',
        ]
        objs = []
        for name in ('main', 'sys', 'filter', 'dev', 'arena', 'binder', 'net'):
            obj = work / f'{name}.o'
            subprocess.run([clangxx, *flags, '-c', str(rt / f'{name}.cc'), '-o', str(obj)], check=True)
            objs.append(str(obj))
        entry_obj = work / 'entry.o'
        subprocess.run([clang, '-target', 'aarch64-linux-gnu', '-c', str(rt / 'entry.S'), '-o', str(entry_obj)], check=True)

        out_bin = work / 'msh'
        subprocess.run([lld, '-static', '--image-base=0x2000000000', '-z', 'separate-code',
                        '-o', str(out_bin), str(entry_obj), *objs], check=True)

        entry = find_rt_entry(out_bin)
        if entry != EXPECTED_ENTRY:
            raise RuntimeError(f'rt_entry mismatch: got {hex(entry)}, expected {hex(EXPECTED_ENTRY)}')

        target = out_dir / 'msh'
        tmp_out = out_dir / 'msh.tmp'
        shutil.copyfile(out_bin, tmp_out)
        tmp_out.chmod(0o755)
        tmp_out.replace(target)
        print(f'Built tuned msh -> {target} ({target.stat().st_size} bytes, rt_entry={hex(entry)})')


if __name__ == '__main__':
    main()
