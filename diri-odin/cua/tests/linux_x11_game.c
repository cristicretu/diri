// A stand-in for an X11 game, for checking clicks by hand on a disposable nested compositor.
// It takes a press only where the pointer already was a frame earlier, as game menus do, and SDL
// drops one that comes right after the focus. Build with SDL3, X11 and Xi, then:
//   ./game <log> <frames per second> <flags: f fullscreen, g grab the mouse, w pointer to the centre on focus,
//          r a pointer of its own that adds up relative motion>
// and click it with cua_act while another window has the focus: the log must say ACCEPTED.
#include <SDL3/SDL.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <X11/Xlib.h>
#include <X11/extensions/XInput2.h>
int main(int c,char**v){ (void)c; FILE*l=fopen(v[1],"w"); setvbuf(l,0,_IOLBF,0); int fps=atoi(v[2]); const char*o=v[3];
 SDL_SetHint(SDL_HINT_VIDEO_DRIVER,"x11"); if(!SDL_Init(SDL_INIT_VIDEO)){fprintf(l,"init %s\n",SDL_GetError());return 1;}
 SDL_Window*w=SDL_CreateWindow("FakeGame",1280,800,strchr(o,'f')?SDL_WINDOW_FULLSCREEN:0); SDL_Renderer*r=SDL_CreateRenderer(w,"software");
 if(strchr(o,'g'))SDL_SetWindowMouseGrab(w,true);
 fprintf(l,"driver %s\n",SDL_GetCurrentVideoDriver()); Uint32 pb=0; float lx=-1,ly=-1;
 // r: from raw motion, as some games read the mouse; set to the real place when the pointer comes in
 bool raw=strchr(o,'r'); float ox=640,oy=400; Display*d=raw?XOpenDisplay(NULL):NULL; if(d){ unsigned char m[4]={0}; XIEventMask em={XIAllMasterDevices,sizeof(m),m}; XISetMask(m,XI_RawMotion);
  int a,b,c2; XQueryExtension(d,"XInputExtension",&a,&b,&c2); int M=2,N=2; XIQueryVersion(d,&M,&N); XISelectEvents(d,DefaultRootWindow(d),&em,1); XFlush(d);
  Window q; int rx,ry,wx,wy; unsigned mk; XQueryPointer(d,DefaultRootWindow(d),&q,&q,&rx,&ry,&wx,&wy,&mk); ox=rx; oy=ry; fprintf(l,"own pointer starts at %.0f,%.0f\n",ox,oy); }
 int rel=-1; bool entered=true; if(d){ int n; XIDeviceInfo*di=XIQueryDevice(d,XIAllDevices,&n); for(int k=0;k<n;k++)if(strstr(di[k].name,"relative-pointer"))rel=di[k].deviceid; XIFreeDeviceInfo(di); }
 for(;;){ while(d&&XPending(d)){ XEvent x; XNextEvent(d,&x); if(XGetEventData(d,&x.xcookie)){ if(x.xcookie.evtype==XI_RawMotion&&((XIRawEvent*)x.xcookie.data)->sourceid==rel){ XIRawEvent*e=x.xcookie.data; double*v=e->valuators.values; for(int k=0;k<e->valuators.mask_len*8;k++)if(XIMaskIsSet(e->valuators.mask,k)){ if(k==0)ox+=*v; if(k==1)oy+=*v; v++; } } XFreeEventData(d,&x.xcookie);} }
  SDL_Event e; while(SDL_PollEvent(&e)){
   if(e.type==SDL_EVENT_QUIT)return 0;
   if(e.type==SDL_EVENT_WINDOW_FOCUS_GAINED){fprintf(l,"%llu FOCUS+\n",(unsigned long long)SDL_GetTicks()); if(strchr(o,'w')){int a,b;SDL_GetWindowSize(w,&a,&b);SDL_WarpMouseInWindow(w,a/2,b/2);}}
   if(e.type==SDL_EVENT_WINDOW_FOCUS_LOST)fprintf(l,"%llu FOCUS-\n",(unsigned long long)SDL_GetTicks());
   if(e.type==SDL_EVENT_WINDOW_MOUSE_ENTER||e.type==SDL_EVENT_WINDOW_FOCUS_GAINED)entered=true;
   if(e.type==SDL_EVENT_MOUSE_MOTION&&entered){float gx,gy;SDL_GetGlobalMouseState(&gx,&gy);int bx,by;SDL_GetWindowPosition(w,&bx,&by);ox=gx-bx;oy=gy-by;entered=false;}
   if(e.type==SDL_EVENT_MOUSE_MOTION)fprintf(l,"%llu motion %.0f,%.0f\n",(unsigned long long)SDL_GetTicks(),e.motion.x,e.motion.y);
   if(e.type==SDL_EVENT_MOUSE_BUTTON_DOWN||e.type==SDL_EVENT_MOUSE_BUTTON_UP)fprintf(l,"%llu %s %d at %.0f,%.0f\n",(unsigned long long)SDL_GetTicks(),e.button.down?"DOWN":"UP",e.button.button,e.button.x,e.button.y), (e.button.down&&raw?fprintf(l,"own pointer at %.0f,%.0f %s\n",ox,oy,(ox-e.button.x)*(ox-e.button.x)+(oy-e.button.y)*(oy-e.button.y)<16?"OWN-OK":"OWN-WRONG"):0), (e.button.down?fprintf(l,"%s\n",(lx-e.button.x)*(lx-e.button.x)+(ly-e.button.y)*(ly-e.button.y)<16?"ACCEPTED":"IGNORED no hover"):0);
   if(e.type==SDL_EVENT_KEY_DOWN)fprintf(l,"%llu KEY %s\n",(unsigned long long)SDL_GetTicks(),SDL_GetKeyName(e.key.key)); }
  float x,y; Uint32 b=SDL_GetMouseState(&x,&y); if(b!=pb){fprintf(l,"%llu polled %x at %.0f,%.0f\n",(unsigned long long)SDL_GetTicks(),b,x,y);pb=b;}
  lx=x;ly=y;
  SDL_SetRenderDrawColor(r,40,60,40,255);SDL_RenderClear(r);SDL_RenderPresent(r); SDL_Delay(1000/fps);} }
