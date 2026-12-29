/* Private socketpair test. No external socket, desktop, user clipboard or DND. */
#define _GNU_SOURCE
#include <assert.h>
#include <stdbool.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <pthread.h>
#include <poll.h>
#include <unistd.h>
#include <wayland-client.h>
#include <wayland-server.h>
#include "bindings.h"
#include "ext-data-control-client.h"
static const unsigned char png[] = {137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82,0,0,0,1,0,0,0,1,8,6,0,0,0,31,21,196,137,0,0,0,13,73,68,65,84,120,156,99,248,207,192,240,31,0,5,0,1,255,137,153,61,29,0,0,0,0,73,69,78,68,174,66,96,130};
static const unsigned char html[] = "<img src='synthetic.png'>";
static const unsigned char uri[] = "file:///synthetic.png\r\n";
static struct {const char *mime;const unsigned char*data;size_t len;} payloads[]={
 {"image/png",png,sizeof png},{"text/html",html,sizeof html-1},{"text/uri-list",uri,sizeof uri-1}};
static unsigned sends,cancels,text_cancels;
/* Weak only for linking the identical regression fixture against the old
 * implementation; the old server still emits the exact pointer enter. */
extern void remember_selection_enter(struct seat*,struct wl_resource*,uint32_t) __attribute__((weak));
static struct wl_resource* pointer_resources[2];
static unsigned pointer_count;
static uint32_t fixture_enter_serial=5116;
static atomic_bool stop=false;
static struct wl_display *display;
static struct seat seat;
static struct server server;
static struct surface focus;
void drag_source_gone(struct data_source*s){(void)s;}
void drag_device_gone(struct clipboard*c,struct wl_resource*r){(void)c;(void)r;}
void start_drag(struct wl_client*c,struct wl_resource*d,struct wl_resource*s,struct wl_resource*o,struct wl_resource*i,uint32_t serial){(void)c;(void)d;(void)s;(void)o;(void)i;(void)serial;assert(0);}
static bool publish(struct server*s){(void)s;return true;}
static void get_pointer(struct wl_client*c,struct wl_resource*r,uint32_t id){
 (void)r;assert(pointer_count<2);struct wl_resource*p=wl_resource_create(c,&wl_pointer_interface,1,id);assert(p);wl_resource_set_implementation(p,NULL,NULL,NULL);pointer_resources[pointer_count++]=p;
}
static const struct wl_seat_interface seat_requests={.get_pointer=get_pointer};
static void bindseat(struct wl_client*c,void*data,uint32_t v,uint32_t id){struct wl_resource*r=wl_resource_create(c,&wl_seat_interface,v,id);assert(r);wl_resource_set_implementation(r,&seat_requests,data,NULL);}
static void create_surface(struct wl_client*c,struct wl_resource*r,uint32_t id){(void)r;focus.base=wl_resource_create(c,&wl_surface_interface,1,id);assert(focus.base);wl_resource_set_implementation(focus.base,NULL,NULL,NULL);focus.root=&focus;seat.focus=&focus;seat.hover=&focus;clipboard_focus(&seat,c);remember_input(&seat,focus.base,42);}
static void create_region(struct wl_client*c,struct wl_resource*r,uint32_t id){
 (void)r;struct wl_resource*region=wl_resource_create(c,&wl_region_interface,1,id);assert(region);
 assert(pointer_count==2&&c==wl_resource_get_client(focus.base));
 for(unsigned i=0;i<pointer_count;i++){
  wl_pointer_send_enter(pointer_resources[i],fixture_enter_serial,focus.base,0,0);
  if(remember_selection_enter)remember_selection_enter(&seat,pointer_resources[i],fixture_enter_serial);
 }
 assert(!seat_take_serial(&seat,c,fixture_enter_serial,INPUT_ACTION));
 assert(!seat_take_serial(&seat,c,fixture_enter_serial,PRIMARY_SELECTION));
 fixture_enter_serial++;
}
static const struct wl_compositor_interface compositor_requests={.create_surface=create_surface,.create_region=create_region};
static void bindcompositor(struct wl_client*c,void*d,uint32_t v,uint32_t id){(void)d;struct wl_resource*r=wl_resource_create(c,&wl_compositor_interface,v,id);assert(r);wl_resource_set_implementation(r,&compositor_requests,NULL,NULL);}
static void *serve(void*a){(void)a;struct wl_event_loop*l=wl_display_get_event_loop(display);while(!atomic_load(&stop)){assert(wl_event_loop_dispatch(l,10)>=0);wl_display_flush_clients(display);}return NULL;}
struct peer{struct wl_display*d;struct wl_registry*r;struct wl_compositor*compositor;struct wl_seat*seat;struct wl_data_device_manager*m;struct ext_data_control_manager_v1*cm;struct wl_data_device*dev;struct wl_data_offer*sel;struct ext_data_control_device_v1*cd;struct ext_data_control_offer_v1*cs;unsigned types,ctypes,enters;uint32_t last_enter;};
static void globals(void*d,struct wl_registry*r,uint32_t n,const char*i,uint32_t v){(void)v;struct peer*p=d;if(!strcmp(i,wl_compositor_interface.name))p->compositor=wl_registry_bind(r,n,&wl_compositor_interface,1);if(!strcmp(i,wl_seat_interface.name))p->seat=wl_registry_bind(r,n,&wl_seat_interface,1);if(!strcmp(i,wl_data_device_manager_interface.name))p->m=wl_registry_bind(r,n,&wl_data_device_manager_interface,3);if(!strcmp(i,ext_data_control_manager_v1_interface.name))p->cm=wl_registry_bind(r,n,&ext_data_control_manager_v1_interface,1);}
static void removed(void*d,struct wl_registry*r,uint32_t n){(void)d;(void)r;(void)n;}
static const struct wl_registry_listener reg={globals,removed};
static void entered(void*d,struct wl_pointer*p,uint32_t serial,struct wl_surface*s,wl_fixed_t x,wl_fixed_t y){(void)p;(void)s;(void)x;(void)y;struct peer*peer=d;peer->enters++;peer->last_enter=serial;}
static const struct wl_pointer_listener pointer_events={.enter=entered};
static void syncpeer(struct peer*p){assert(wl_display_roundtrip(p->d)>=0);}
static void count_wl(void*d,struct wl_data_offer*o,const char*m){(void)o;struct peer*p=d;for(size_t i=0;i<3;i++)if(!strcmp(m,payloads[i].mime))p->types++;}
static void noop_actions(void*d,struct wl_data_offer*o,uint32_t x){(void)d;(void)o;(void)x;}
static const struct wl_data_offer_listener wl_offer={count_wl,noop_actions,noop_actions};
static void new_wl(void*d,struct wl_data_device*dev,struct wl_data_offer*o){(void)dev;assert(wl_data_offer_add_listener(o,&wl_offer,d)==0);}
static void selected_wl(void*d,struct wl_data_device*dev,struct wl_data_offer*o){(void)dev;((struct peer*)d)->sel=o;}
static const struct wl_data_device_listener wl_device={.data_offer=new_wl,.selection=selected_wl};
static void count_ctrl(void*d,struct ext_data_control_offer_v1*o,const char*m){(void)o;struct peer*p=d;for(size_t i=0;i<3;i++)if(!strcmp(m,payloads[i].mime))p->ctypes++;}
static const struct ext_data_control_offer_v1_listener ctrl_offer={count_ctrl};
static void new_ctrl(void*d,struct ext_data_control_device_v1*dev,struct ext_data_control_offer_v1*o){(void)dev;assert(ext_data_control_offer_v1_add_listener(o,&ctrl_offer,d)==0);}
static void selected_ctrl(void*d,struct ext_data_control_device_v1*dev,struct ext_data_control_offer_v1*o){(void)dev;((struct peer*)d)->cs=o;}
static void ignore_primary(void*d,struct ext_data_control_device_v1*dev,struct ext_data_control_offer_v1*o){(void)d;(void)dev;assert(!o);}
static void finished(void*d,struct ext_data_control_device_v1*dev){(void)d;(void)dev;assert(0);}
static const struct ext_data_control_device_v1_listener ctrl_device={new_ctrl,selected_ctrl,finished,ignore_primary};
static void target(void*d,struct wl_data_source*s,const char*m){(void)d;(void)s;(void)m;}
static void sent(void*d,struct wl_data_source*s,const char*m,int32_t fd){(void)d;(void)s;bool found=false;for(size_t i=0;i<3;i++)if(!strcmp(m,payloads[i].mime)){assert(write(fd,payloads[i].data,payloads[i].len)==(ssize_t)payloads[i].len);found=true;}assert(found);assert(close(fd)==0);sends++;}
static void cancelled(void*d,struct wl_data_source*s){(void)d;(void)s;cancels++;}
static const struct wl_data_source_listener wl_source={.target=target,.send=sent,.cancelled=cancelled};
static void replacement_send(void*d,struct ext_data_control_source_v1*s,const char*m,int32_t fd){(void)d;(void)s;assert(!strcmp(m,"image/png"));assert(write(fd,png,sizeof png)==sizeof png);close(fd);}
static void replacement_cancel(void*d,struct ext_data_control_source_v1*s){(void)d;(void)s;assert(0);}
static const struct ext_data_control_source_v1_listener ctrl_source={replacement_send,replacement_cancel};
static void text_send(void*d,struct ext_data_control_source_v1*s,const char*m,int32_t fd){(void)d;(void)s;assert(!strcmp(m,"text/plain"));assert(write(fd,"previous",8)==8);close(fd);}
static void text_cancel(void*d,struct ext_data_control_source_v1*s){(void)d;(void)s;text_cancels++;}
static const struct ext_data_control_source_v1_listener ctrl_text={text_send,text_cancel};
static void connectpeer(struct peer*p,int fd){p->d=wl_display_connect_to_fd(fd);assert(p->d);p->r=wl_display_get_registry(p->d);assert(wl_registry_add_listener(p->r,&reg,p)==0);syncpeer(p);assert(p->compositor&&p->m&&p->seat&&p->cm);}
static void receive(struct peer*a,struct peer*b,struct ext_data_control_offer_v1*ctrl,struct wl_data_offer*wl,const char*m,const unsigned char*want,size_t len){int fd[2];assert(pipe(fd)==0);if(ctrl)ext_data_control_offer_v1_receive(ctrl,m,fd[1]);else wl_data_offer_receive(wl,m,fd[1]);close(fd[1]);syncpeer(b);syncpeer(a);unsigned char buf[128];struct pollfd p={.fd=fd[0],.events=POLLIN};assert(poll(&p,1,1000)>0);ssize_t n=read(fd[0],buf,sizeof buf);assert(n==(ssize_t)len);if(len)assert(!memcmp(buf,want,len));assert(read(fd[0],buf,sizeof buf)==0);close(fd[0]);}
int main(void){
 display=wl_display_create();assert(display);server.seat=&seat;server.publish=publish;seat.server=&server;seat.active=true;
 assert(clipboard_init(&seat,display));assert(wl_global_create(display,&wl_seat_interface,1,&seat,bindseat));assert(wl_global_create(display,&wl_compositor_interface,1,NULL,bindcompositor));
 int a[2],b[2];assert(socketpair(AF_UNIX,SOCK_STREAM|SOCK_CLOEXEC,0,a)==0);assert(socketpair(AF_UNIX,SOCK_STREAM|SOCK_CLOEXEC,0,b)==0);
 struct wl_client*producer=wl_client_create(display,a[0]);assert(producer);assert(wl_client_create(display,b[0]));

 pthread_t th;assert(pthread_create(&th,NULL,serve,NULL)==0);struct peer x={0},y={0};connectpeer(&x,a[1]);connectpeer(&y,b[1]);assert(wl_compositor_create_surface(x.compositor));syncpeer(&x);
 x.dev=wl_data_device_manager_get_data_device(x.m,x.seat);wl_data_device_add_listener(x.dev,&wl_device,&x);
 y.cd=ext_data_control_manager_v1_get_data_device(y.cm,y.seat);ext_data_control_device_v1_add_listener(y.cd,&ctrl_device,&y);syncpeer(&x);syncpeer(&y);
 struct wl_data_source*s=wl_data_device_manager_create_data_source(x.m);wl_data_source_add_listener(s,&wl_source,NULL);
 for(size_t i=0;i<3;i++)wl_data_source_offer(s,payloads[i].mime);
 wl_data_device_set_selection(x.dev,s,42);syncpeer(&x);syncpeer(&y);assert(x.sel&&y.cs);assert(x.types==3&&y.ctypes==3);
 for(size_t i=0;i<3;i++){receive(&x,&x,NULL,x.sel,payloads[i].mime,payloads[i].data,payloads[i].len);receive(&x,&y,y.cs,NULL,payloads[i].mime,payloads[i].data,payloads[i].len);}
 receive(&x,&y,y.cs,NULL,"unknown/mime",NULL,0);assert(sends==6&&cancels==0);
 wl_data_device_set_selection(x.dev,s,42);syncpeer(&x);syncpeer(&y);assert(cancels==0);
 struct ext_data_control_offer_v1*old=y.cs;
 struct ext_data_control_source_v1*other=ext_data_control_manager_v1_create_data_source(y.cm);ext_data_control_source_v1_add_listener(other,&ctrl_source,NULL);ext_data_control_source_v1_offer(other,"image/png");ext_data_control_device_v1_set_selection(y.cd,other);
 syncpeer(&y);syncpeer(&x);assert(cancels==1);assert(y.cs&&y.cs!=old&&x.sel);
 struct ext_data_control_offer_v1*retained=y.cs;struct wl_data_offer*retained_wl=x.sel;
 wl_data_device_set_selection(x.dev,s,42);
 if(wl_display_roundtrip(x.d)<0){const struct wl_interface*iface=NULL;uint32_t id=0;uint32_t code=wl_display_get_protocol_error(x.d,&iface,&id);fprintf(stderr,"RED protocol disconnect interface=%s id=%u code=%u\n",iface?iface->name:"?",id,code);return 2;}
 syncpeer(&y);assert(cancels==1&&x.sel==retained_wl&&y.cs==retained);
 receive(&x,&y,old,NULL,"image/png",NULL,0);assert(sends==6);
 receive(&y,&x,NULL,x.sel,"image/png",png,sizeof png);
 wl_data_source_destroy(s);syncpeer(&x);syncpeer(&y);assert(y.cs==retained);
 ext_data_control_source_v1_destroy(other);syncpeer(&y);syncpeer(&x);assert(!y.cs&&!x.sel);
 // Reproduce the menu-dismissal case: a fresh pointer enter on the existing
 // focused client, not a button or keyboard action, follows CVB-like text.
 struct ext_data_control_source_v1*text_src=ext_data_control_manager_v1_create_data_source(y.cm);ext_data_control_source_v1_add_listener(text_src,&ctrl_text,NULL);
 ext_data_control_source_v1_offer(text_src,"text/plain");ext_data_control_source_v1_offer(text_src,"application/x-cvb-owned-synthetic");ext_data_control_device_v1_set_selection(y.cd,text_src);
 syncpeer(&y);syncpeer(&x);assert(x.sel&&y.cs);receive(&y,&x,NULL,x.sel,"text/plain",(const unsigned char*)"previous",8);
 struct wl_pointer*p1=wl_seat_get_pointer(x.seat),*p2=wl_seat_get_pointer(x.seat);assert(wl_pointer_add_listener(p1,&pointer_events,&x)==0&&wl_pointer_add_listener(p2,&pointer_events,&x)==0);
 assert(wl_compositor_create_region(x.compositor));syncpeer(&x);assert(x.enters==2&&x.last_enter==5116);
 y.dev=wl_data_device_manager_get_data_device(y.m,y.seat);wl_data_device_add_listener(y.dev,&wl_device,&y);
 struct wl_data_source*foreign=wl_data_device_manager_create_data_source(y.m);wl_data_source_add_listener(foreign,&wl_source,NULL);wl_data_source_offer(foreign,"image/png");
 wl_data_device_set_selection(y.dev,foreign,x.last_enter);syncpeer(&y);assert(cancels==2&&text_cancels==0);
 struct wl_data_source*image=wl_data_device_manager_create_data_source(x.m);wl_data_source_add_listener(image,&wl_source,NULL);
 for(size_t i=0;i<3;i++)wl_data_source_offer(image,payloads[i].mime);
 struct ext_data_control_offer_v1*text_offer=y.cs;
 wl_data_device_set_selection(x.dev,image,x.last_enter);wl_data_device_set_selection(x.dev,image,x.last_enter);syncpeer(&x);syncpeer(&y);
 if(text_cancels!=1||y.cs==text_offer||!x.sel){fprintf(stderr,"RED real focused pointer enter serial=%u rejected, previous text retained\n",x.last_enter);return 3;}
 for(size_t i=0;i<3;i++)receive(&x,&y,y.cs,NULL,payloads[i].mime,payloads[i].data,payloads[i].len);
 struct ext_data_control_offer_v1*image_offer=y.cs;
 struct wl_data_source*replay=wl_data_device_manager_create_data_source(x.m);wl_data_source_add_listener(replay,&wl_source,NULL);wl_data_source_offer(replay,"image/png");wl_data_device_set_selection(x.dev,replay,x.last_enter);syncpeer(&x);syncpeer(&y);assert(cancels==3&&y.cs==image_offer);
 // A genuine new enter is invalidated by subsequent data-control replacement.
 assert(wl_compositor_create_region(x.compositor));syncpeer(&x);assert(x.enters==4&&x.last_enter==5117);
 struct ext_data_control_source_v1*text2=ext_data_control_manager_v1_create_data_source(y.cm);ext_data_control_source_v1_add_listener(text2,&ctrl_text,NULL);ext_data_control_source_v1_offer(text2,"text/plain");ext_data_control_device_v1_set_selection(y.cd,text2);syncpeer(&y);syncpeer(&x);assert(cancels==4);
 struct wl_data_source*stale=wl_data_device_manager_create_data_source(x.m);wl_data_source_add_listener(stale,&wl_source,NULL);wl_data_source_offer(stale,"image/png");wl_data_device_set_selection(x.dev,stale,x.last_enter);syncpeer(&x);syncpeer(&y);assert(cancels==5);
 receive(&y,&x,NULL,x.sel,"text/plain",(const unsigned char*)"previous",8);
 puts("PASS focused pointer-enter serial permits exact normal image; foreign, replay and control-replaced grant rejected; no input-action or primary privilege");
 wl_data_source_destroy(image);wl_data_source_destroy(replay);wl_data_source_destroy(stale);wl_data_source_destroy(foreign);ext_data_control_source_v1_destroy(text_src);ext_data_control_source_v1_destroy(text2);syncpeer(&x);syncpeer(&y);
 atomic_store(&stop,true);pthread_join(th,NULL);wl_display_disconnect(y.d);wl_display_disconnect(x.d);wl_display_destroy_clients(display);wl_display_destroy(display);
 puts("PASS exact synthetic PNG+HTML+URI normal/control data, same-source live, replacement, retired reassert no disconnect/selection change, stale EOF");return 0;
}
