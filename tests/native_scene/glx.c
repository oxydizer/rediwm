// Noninstalled rootless GLX client. Run only under the isolated Xwayland fixture.
#include <GL/glx.h>
#include <GL/glxext.h>
#include <X11/Xutil.h>
#include <assert.h>
#include <stdio.h>

static void draw(Display *display, Window window, int green, unsigned vendor, unsigned model) {
  glClearColor(!green, green, 0, 1);
  glClear(GL_COLOR_BUFFER_BIT);
  glXSwapBuffers(display, window);
  glFinish();
  assert(glGetError() == GL_NO_ERROR);
  Window child;
  int x, y;
  assert(XTranslateCoordinates(display, window, DefaultRootWindow(display), 0, 0, &x, &y, &child));
  char title[96];
  snprintf(title, sizeof title, "%s %d %d %u %u", green ? "green" : "red", x, y, vendor, model);
  XStoreName(display, window, title);
  XFlush(display);
}

int main(void) {
  Display *display = XOpenDisplay(NULL);
  assert(display);
  int attributes[] = {GLX_RGBA, GLX_DOUBLEBUFFER, GLX_RED_SIZE, 8, GLX_GREEN_SIZE, 8, GLX_BLUE_SIZE, 8, None};
  XVisualInfo *visual = glXChooseVisual(display, DefaultScreen(display), attributes);
  assert(visual);
  Window root = DefaultRootWindow(display);
  XSetWindowAttributes settings = {
    .colormap = XCreateColormap(display, root, visual->visual, AllocNone),
    .event_mask = ExposureMask | KeyPressMask,
  };
  Window window = XCreateWindow(display, root, 45, 55, 112, 88, 0, visual->depth, InputOutput,
                                visual->visual, CWColormap | CWEventMask, &settings);
  XClassHint hint = {"glx", "XwaylandFixture"};
  XSetClassHint(display, window, &hint);
  Atom close = XInternAtom(display, "WM_DELETE_WINDOW", False);
  XSetWMProtocols(display, window, &close, 1);
  GLXContext context = glXCreateContext(display, visual, NULL, True);
  assert(context && glXIsDirect(display, context) && glXMakeCurrent(display, window, context));
  PFNGLXQUERYCURRENTRENDERERINTEGERMESAPROC query =
      (PFNGLXQUERYCURRENTRENDERERINTEGERMESAPROC)glXGetProcAddress((const GLubyte *)"glXQueryCurrentRendererIntegerMESA");
  unsigned accelerated = 0;
  assert(query && query(GLX_RENDERER_ACCELERATED_MESA, &accelerated) && accelerated);
  unsigned vendor, model;
  assert(query(GLX_RENDERER_VENDOR_ID_MESA, &vendor) && query(GLX_RENDERER_DEVICE_ID_MESA, &model));
  fprintf(stderr, "Accelerated GLX: %s\n", glGetString(GL_RENDERER));
  XMapWindow(display, window);
  int green = 0;
  for (;;) {
    XEvent event;
    XNextEvent(display, &event);
    if (event.type == ClientMessage && (Atom)event.xclient.data.l[0] == close) break;
    if (event.type == KeyPress && event.xkey.keycode == 38) green = 1;
    if (event.type == Expose || event.type == KeyPress) draw(display, window, green, vendor, model);
  }
  glXMakeCurrent(display, None, NULL);
  glXDestroyContext(display, context);
  XDestroyWindow(display, window);
  XFreeColormap(display, settings.colormap);
  XFree(visual);
  XCloseDisplay(display);
  puts("close");
  return 0;
}
