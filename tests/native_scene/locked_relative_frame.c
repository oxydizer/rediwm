/* Real libwayland private socketpair fixture. No hardware, Xwayland or game. */
#define _GNU_SOURCE
#include <assert.h>
#include <stdbool.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <pthread.h>
#include <unistd.h>
#include <wayland-client.h>
#include <wayland-server.h>
#include "bindings.h"
#include "relative-pointer-client.h"
#include "pointer-constraints-client.h"

static struct wl_display *display;
static struct server server;
static struct seat seat;
static struct surface focus;
static struct wl_client *focused_client;
static atomic_bool stop=false;
static unsigned samples;
static atomic_bool locked_test=true;

void nested_flush(struct server*s){(void)s;}
void repaint(struct server*s){(void)s;}
void idle_activity(struct seat*s){(void)s;}
void seat_pointer_lock_released(struct seat*s){(void)s;}
void seat_motion(void*d,struct wl_pointer*p,uint32_t t,wl_fixed_t x,wl_fixed_t y){(void)d;(void)p;(void)t;(void)x;(void)y;assert(0);}
bool output_contains(const struct server*s,double x,double y){(void)s;return x>=0&&y>=0&&x<320&&y<240;}
bool surface_local(struct surface*s,wl_fixed_t x,wl_fixed_t y,bool clipped,wl_fixed_t*sx,wl_fixed_t*sy){(void)s;(void)clipped;*sx=x;*sy=y;return true;}
struct pointer_rules *rules_ref(struct pointer_rules*r){if(r)r->refs++;return r;}
void rules_drop(struct pointer_rules*r){if(r&&!--r->refs){pixman_region32_fini(&r->region);free(r);}}
static bool publish(struct server*s){(void)s;return true;}

static void fixture_destroy_request(struct wl_client*c,struct wl_resource*r){(void)c;wl_resource_destroy(r);}
static void pointer_gone(struct wl_resource*r){wl_list_remove(wl_resource_get_link(r));}
static const struct wl_pointer_interface pointer_requests={.release=fixture_destroy_request};
static void get_pointer(struct wl_client*c,struct wl_resource*r,uint32_t id){
 struct wl_resource*p=wl_resource_create(c,&wl_pointer_interface,wl_resource_get_version(r),id);assert(p);wl_resource_set_implementation(p,&pointer_requests,&seat,pointer_gone);wl_list_insert(&seat.pointers,wl_resource_get_link(p));
 if(c==focused_client&&focus.base){wl_pointer_send_enter(p,1,focus.base,seat.x,seat.y);if(wl_resource_get_version(p)>=WL_POINTER_FRAME_SINCE_VERSION)wl_pointer_send_frame(p);}
}
static const struct wl_seat_interface seat_requests={.get_pointer=get_pointer,.release=fixture_destroy_request};
static void bind_seat(struct wl_client*c,void*d,uint32_t v,uint32_t id){(void)d;struct wl_resource*r=wl_resource_create(c,&wl_seat_interface,v,id);assert(r);wl_resource_set_implementation(r,&seat_requests,&seat,NULL);wl_seat_send_capabilities(r,WL_SEAT_CAPABILITY_POINTER);if(v>=WL_SEAT_NAME_SINCE_VERSION)wl_seat_send_name(r,"synthetic");}
static const struct wl_surface_interface surface_requests={.destroy=fixture_destroy_request};
static const struct wl_region_interface region_requests={.destroy=fixture_destroy_request};
static void create_surface(struct wl_client*c,struct wl_resource*r,uint32_t id){(void)r;assert(c==focused_client);focus.base=wl_resource_create(c,&wl_surface_interface,1,id);assert(focus.base);wl_resource_set_implementation(focus.base,&surface_requests,&focus,NULL);seat.hover=&focus;seat.focus=&focus;}
static void create_region(struct wl_client*c,struct wl_resource*r,uint32_t id){
 (void)r;assert(c==focused_client);struct wl_resource*region=wl_resource_create(c,&wl_region_interface,1,id);assert(region);wl_resource_set_implementation(region,&region_requests,NULL,NULL);
 // One known relative sample per request, dispatched by the server thread.
 samples++;pointer_relative(&seat,1000000ull+samples*7000,1.25,-2.75,-0.5,3.125);
 if(atomic_load(&locked_test)){wl_fixed_t x=seat.x+320,y=seat.y-704;assert(!pointer_constrain(&seat,&x,&y));assert(seat.x==wl_fixed_from_int(32)&&seat.y==wl_fixed_from_int(32));}
}
static const struct wl_compositor_interface compositor_requests={.create_surface=create_surface,.create_region=create_region};
static void bind_compositor(struct wl_client*c,void*d,uint32_t v,uint32_t id){(void)d;struct wl_resource*r=wl_resource_create(c,&wl_compositor_interface,v,id);assert(r);wl_resource_set_implementation(r,&compositor_requests,NULL,NULL);}
static void *serve(void*a){(void)a;struct wl_event_loop*l=wl_display_get_event_loop(display);while(!atomic_load(&stop)){assert(wl_event_loop_dispatch(l,10)>=0);wl_display_flush_clients(display);}return NULL;}
struct peer{struct wl_display*d;struct wl_registry*r;struct wl_compositor*compositor;struct wl_seat*seat;struct wl_pointer*pointer;struct zwp_relative_pointer_manager_v1*relmgr;struct zwp_pointer_constraints_v1*constraints;struct zwp_relative_pointer_v1*rel;unsigned relative,frames,motions,locks,unlocks,pending,largest_batch,flushes;};
static void registry_global(void*d,struct wl_registry*r,uint32_t id,const char*i,uint32_t v){struct peer*p=d;if(!strcmp(i,wl_compositor_interface.name))p->compositor=wl_registry_bind(r,id,&wl_compositor_interface,1);if(!strcmp(i,wl_seat_interface.name))p->seat=wl_registry_bind(r,id,&wl_seat_interface,v<9?v:9);if(!strcmp(i,zwp_relative_pointer_manager_v1_interface.name))p->relmgr=wl_registry_bind(r,id,&zwp_relative_pointer_manager_v1_interface,1);if(!strcmp(i,zwp_pointer_constraints_v1_interface.name))p->constraints=wl_registry_bind(r,id,&zwp_pointer_constraints_v1_interface,1);}
static void registry_remove(void*d,struct wl_registry*r,uint32_t id){(void)d;(void)r;(void)id;}
static const struct wl_registry_listener registry_events={registry_global,registry_remove};
static void syncpeer(struct peer*p){assert(wl_display_roundtrip(p->d)>=0);}
static void caps(void*d,struct wl_seat*s,uint32_t c){(void)d;(void)s;assert(c&WL_SEAT_CAPABILITY_POINTER);}
static void seat_name(void*d,struct wl_seat*s,const char*n){(void)d;(void)s;(void)n;}
static const struct wl_seat_listener seat_events={caps,seat_name};
static void enter(void*d,struct wl_pointer*p,uint32_t serial,struct wl_surface*s,wl_fixed_t x,wl_fixed_t y){(void)d;(void)p;(void)serial;(void)s;(void)x;(void)y;}
static void leave(void*d,struct wl_pointer*p,uint32_t serial,struct wl_surface*s){(void)d;(void)p;(void)serial;(void)s;}
static void motion(void*d,struct wl_pointer*p,uint32_t t,wl_fixed_t x,wl_fixed_t y){(void)p;(void)t;(void)x;(void)y;((struct peer*)d)->motions++;}
static void flush_batch(struct peer*p){if(p->pending){if(p->pending>p->largest_batch)p->largest_batch=p->pending;p->pending=0;p->flushes++;}}
static void frame(void*d,struct wl_pointer*p){(void)p;struct peer*q=d;q->frames++;flush_batch(q);}
static const struct wl_pointer_listener pointer_events={.enter=enter,.leave=leave,.motion=motion,.frame=frame};
static void relative(void*d,struct zwp_relative_pointer_v1*r,uint32_t hi,uint32_t lo,wl_fixed_t dx,wl_fixed_t dy,wl_fixed_t rx,wl_fixed_t ry){
 (void)r;struct peer*p=d;assert(dx==320&&dy==-704&&rx==-128&&ry==800);
 uint64_t t=((uint64_t)hi<<32)|lo;assert(t==1000000ull+(p->relative+1)*7000);p->relative++;
 // Demonstrate the Win32u 64-raw-frame coalescing rule, not actual Wine.
 if(p->pending==64)flush_batch(p);
 p->pending++;
}
static const struct zwp_relative_pointer_v1_listener rel_events={relative};
static void locked(void*d,struct zwp_locked_pointer_v1*l){(void)l;((struct peer*)d)->locks++;}
static void unlocked(void*d,struct zwp_locked_pointer_v1*l){(void)l;((struct peer*)d)->unlocks++;}
static const struct zwp_locked_pointer_v1_listener lock_events={locked,unlocked};
static void connect_peer(struct peer*p,int fd){p->d=wl_display_connect_to_fd(fd);assert(p->d);p->r=wl_display_get_registry(p->d);wl_registry_add_listener(p->r,&registry_events,p);syncpeer(p);assert(p->compositor&&p->seat&&p->relmgr&&p->constraints);wl_seat_add_listener(p->seat,&seat_events,p);}
static void connect_pointer(struct peer*p){p->pointer=wl_seat_get_pointer(p->seat);wl_pointer_add_listener(p->pointer,&pointer_events,p);p->rel=zwp_relative_pointer_manager_v1_get_relative_pointer(p->relmgr,p->pointer);zwp_relative_pointer_v1_add_listener(p->rel,&rel_events,p);syncpeer(p);}
int main(void){
 display=wl_display_create();assert(display);server.display=display;server.seat=&seat;server.publish=publish;seat.server=&server;seat.active=true;seat.inside=true;seat.x=seat.y=wl_fixed_from_int(32);
 focus.server=&server;focus.root=&focus;focus.visual.box=(struct rediwm_snap){.width=320,.height=240};pixman_region32_init_rect(&focus.input,0,0,320,240);wl_list_init(&seat.pointers);wl_list_init(&seat.protocols.receivers);
 assert(pointer_local_init(&seat));assert(wl_global_create(display,&wl_seat_interface,9,&seat,bind_seat));assert(wl_global_create(display,&wl_compositor_interface,1,NULL,bind_compositor));
 int a[2],b[2];assert(socketpair(AF_UNIX,SOCK_STREAM|SOCK_CLOEXEC,0,a)==0);assert(socketpair(AF_UNIX,SOCK_STREAM|SOCK_CLOEXEC,0,b)==0);
 focused_client=wl_client_create(display,a[0]);assert(focused_client);assert(wl_client_create(display,b[0]));pthread_t th;assert(!pthread_create(&th,NULL,serve,NULL));
 struct peer x={0},y={0};connect_peer(&x,a[1]);connect_peer(&y,b[1]);struct wl_surface*s=wl_compositor_create_surface(x.compositor);assert(s);syncpeer(&x);connect_pointer(&x);connect_pointer(&y);
 struct zwp_locked_pointer_v1*l=zwp_pointer_constraints_v1_lock_pointer(x.constraints,s,x.pointer,NULL,ZWP_POINTER_CONSTRAINTS_V1_LIFETIME_PERSISTENT);zwp_locked_pointer_v1_add_listener(l,&lock_events,&x);syncpeer(&x);assert(x.locks==1);
 const unsigned initial_frames=x.frames;
 for(int i=0;i<70;i++){struct wl_region*r=wl_compositor_create_region(x.compositor);wl_region_destroy(r);}syncpeer(&x);syncpeer(&y);
 assert(x.relative==70&&x.motions==0&&y.relative==0&&y.frames==0&&y.motions==0);
 printf("locked relative=%u frame=%u absolute=%u max_batch=%u pending=%u flushes=%u foreign=%u\n",x.relative,x.frames-initial_frames,x.motions,x.largest_batch,x.pending,x.flushes,y.relative+y.frames);
 if(x.frames-initial_frames!=70){assert(x.frames==initial_frames&&x.largest_batch==64&&x.pending==6&&x.flushes==1);puts("RED relative stream lacks wl_pointer.frame; Wine-style batching reaches 64");return 2;}
 assert(x.largest_batch==1&&x.pending==0&&x.flushes==70);
 zwp_locked_pointer_v1_destroy(l);syncpeer(&x);
 // Open relative by itself receives no extra frame before absolute motion.
 atomic_store(&locked_test,false); const unsigned before=x.frames;
 struct wl_region*r=wl_compositor_create_region(x.compositor);wl_region_destroy(r);syncpeer(&x);
 assert(x.relative==71&&x.frames==before);
 atomic_store(&stop,true);pthread_join(th,NULL);wl_display_disconnect(x.d);wl_display_disconnect(y.d);wl_display_destroy_clients(display);pointer_finish(&seat);pixman_region32_fini(&focus.input);wl_display_destroy(display);
 puts("PASS locked relative/frame pairs, unchanged deltas, no absolute motion, foreign client untouched, no extra frame on unlock");return 0;
}
