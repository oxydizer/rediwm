"""Proof, not part of a suite: what DRI3 tells an X11 client while Clint's
native_dmabuf.zig talks to the real Xwayland. No GPU: shim.c stands for the
DRM device, GBM and the EGL display below Xwayland; nothing is drawn.

  make -C src/native renderer=pixman out=OUT test-dmabuf
  zig build-exe comp.zig with OUT/kms.zig as native_scene and OUT/dmabuf-test.o,
    linux-dmabuf.o, syncobj.o, xwayland-shell.o; wayland-server, pixman-1, gbm
  gcc -shared -fPIC shim.c -ldl; gcc client.c with xcb, xcb-dri3, xcb-composite
  run.py COMP SHIM CLIENT [Xwayland command]
"""
import os, socket, subprocess, sys, time, select
comp, shim, client = sys.argv[1:4]; xwayland = sys.argv[4:] or ["Xwayland"]
a,b=socket.socketpair()
srv=subprocess.Popen([comp],stdin=subprocess.PIPE,stderr=subprocess.PIPE,pass_fds=[a.fileno()],env=dict(os.environ,SERVER_FD=str(a.fileno())),cwd="/tmp",text=True); a.close()
r,w=os.pipe()
env=dict(PATH="/usr/sbin:/usr/bin:/bin",HOME="/tmp",XDG_RUNTIME_DIR="/tmp",WAYLAND_SOCKET=str(b.fileno()),LIBGL_ALWAYS_SOFTWARE="1",LD_PRELOAD=shim)
log=open("/tmp/xwayland-feedback.log","w")
xs=subprocess.Popen([*xwayland,":77","-rootless","-noreset","-ac","-glamor","gl","-displayfd",str(w)],env=env,pass_fds=[b.fileno(),w],stderr=log,stdout=log); b.close(); os.close(w)
try:
    assert select.select([r],[],[],20)[0], open("/tmp/xwayland-feedback.log").read()[-2000:]
    got=os.read(r,9); time.sleep(.2); assert got, (xs.poll(), srv.poll(), open("/tmp/xwayland-feedback.log").read()[-1500:], srv.stderr.read() if srv.poll() is not None else "")
    cl=subprocess.Popen([client],env=dict(DISPLAY=":77"),stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True)
    print(cl.stdout.readline().strip())
    def show(t):
        time.sleep(.4); cl.stdin.write("x\n"); cl.stdin.flush(); out=[]
        while (l:=cl.stdout.readline().strip())!="done":
            assert l, "client gone"
            out.append(l); print(f"{t}: {l}")
        return out
    def tell(t):
        srv.stdin.write(t+"\n"); srv.stdin.flush(); srv.stderr.readline()
    first=show("before"); serial=[l.split()[2] for l in first if l.startswith("serial game")][-1]
    tell("full "+serial); show("fullscreen"); tell("gone"); show("withdrawn")
finally:
    for p in (xs,srv):
        p.kill(); p.wait()
