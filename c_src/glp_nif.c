/*
 * glp_nif.c  -  OpenGL command streams for Erlang (prototype)
 *
 *  - libGL / libX11 are loaded with dlopen, nothing is linked, so the
 *    NIF loads even when there is no OpenGL on the machine.
 *  - Every context owns one OS thread where the GLX context is current.
 *  - Every (process, context) pair has a stream: a native command buffer
 *    written without locks by the owning process only.  submit moves the
 *    buffer, atomically, to the context's queue.
 *  - Arguments are decoded when the command is appended, so badarg is
 *    raised at the call site.
 *  - Binaries are kept alive by copying the term into the stream's env
 *    (no data copy for refc binaries), data() resources are reference
 *    counted and released by the GL thread when the command has executed.
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <time.h>
#include <errno.h>
/* three window system sides: _WIN32 (WGL, glp_wgl.h), __APPLE__ (CGL and
   Cocoa, glp_cgl.h and glp_macos.m) and GLP_X11 (the rest: X11/GLX,
   EGL and wayland) */
#if !defined(_WIN32) && !defined(__APPLE__)
#define GLP_X11 1
#endif
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <process.h>
#include <GL/gl.h>
#include <GL/glext.h>
#elif defined(__APPLE__)
/* the Khronos headers of include/, as on the others: CGL is declared
   in glp_cgl.h, so no OpenGL.framework header is mixed in */
#include <dlfcn.h>
#include <poll.h>
#include <fcntl.h>
#include <unistd.h>
#include <pthread.h>
#include <GL/gl.h>
#include <GL/glext.h>
#else
#include <dlfcn.h>
#include <poll.h>
#include <unistd.h>
#include <sys/eventfd.h>
#include <pthread.h>

#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <GL/gl.h>
#include <GL/glext.h>
#include <GL/glx.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#endif

#include "erl_nif.h"
#include "glp_fast.h"
#include "glp_native.h"

#ifndef APIENTRY
#define APIENTRY
#endif

#define STREAM_INIT_SLOTS   1024
#define STREAM_SUBMIT_SLOTS (64*1024)   /* auto submit at 512KB */
#define MAX_DISPLAYS        64

enum { PLATFORM_AUTO = 0, PLATFORM_GLX, PLATFORM_EGL };

/* ------------------------------------------------------------------ */
/* dynamically loaded functions                                        */
/* ------------------------------------------------------------------ */

#ifdef GLP_X11
#define X11_FUNCS							\
    XF(Display*, XOpenDisplay, (const char*))				\
    XF(int, XCloseDisplay, (Display*))					\
    XF(Colormap, XCreateColormap, (Display*,Window,Visual*,int))	\
    XF(int, XFreeColormap, (Display*,Colormap))				\
    XF(Window, XCreateWindow, (Display*,Window,int,int,unsigned int,	\
			       unsigned int,unsigned int,int,unsigned int, \
			       Visual*,unsigned long,XSetWindowAttributes*)) \
    XF(int, XDestroyWindow, (Display*,Window))				\
    XF(int, XMapWindow, (Display*,Window))				\
    XF(int, XStoreName, (Display*,Window,const char*))			\
    XF(int, XNextEvent, (Display*,XEvent*))				\
    XF(int, XPending, (Display*))					\
    XF(Status, XGetWindowAttributes, (Display*,Window,XWindowAttributes*)) \
    XF(Atom, XInternAtom, (Display*,const char*,Bool))			\
    XF(Status, XSetWMProtocols, (Display*,Window,Atom*,int))		\
    XF(int, XFree, (void*))						\
    XF(XErrorHandler, XSetErrorHandler, (XErrorHandler))		\
    XF(int, XSync, (Display*,Bool))					\
    XF(KeySym, XLookupKeysym, (XKeyEvent*,int))				\
    XF(char*, XKeysymToString, (KeySym))				\
    XF(int, XGetErrorText, (Display*,int,char*,int))

#define GLX_FUNCS							\
    XF(GLXFBConfig*, glXChooseFBConfig, (Display*,int,const int*,int*)) \
    XF(GLXFBConfig*, glXGetFBConfigs, (Display*,int,int*))		\
    XF(int, glXGetFBConfigAttrib, (Display*,GLXFBConfig,int,int*))	\
    XF(XVisualInfo*, glXGetVisualFromFBConfig, (Display*,GLXFBConfig))	\
    XF(GLXContext, glXCreateNewContext, (Display*,GLXFBConfig,int,GLXContext,Bool)) \
    XF(Bool, glXMakeCurrent, (Display*,GLXDrawable,GLXContext))		\
    XF(void, glXSwapBuffers, (Display*,GLXDrawable))			\
    XF(void, glXDestroyContext, (Display*,GLXContext))			\
    XF(void*, glXGetProcAddressARB, (const GLubyte*))

/* libEGL, optional: hidden contexts with no window system at all
   (EGL_MESA_platform_surfaceless), later Wayland */
#define EGL_FUNCS							\
    XF(__eglMustCastToProperFunctionPointerType, eglGetProcAddress, (const char*)) \
    XF(EGLBoolean, eglInitialize, (EGLDisplay,EGLint*,EGLint*))		\
    XF(EGLBoolean, eglBindAPI, (EGLenum))				\
    XF(EGLBoolean, eglChooseConfig, (EGLDisplay,const EGLint*,EGLConfig*,EGLint,EGLint*)) \
    XF(EGLContext, eglCreateContext, (EGLDisplay,EGLConfig,EGLContext,const EGLint*)) \
    XF(EGLBoolean, eglDestroyContext, (EGLDisplay,EGLContext))		\
    XF(EGLSurface, eglCreatePbufferSurface, (EGLDisplay,EGLConfig,const EGLint*)) \
    XF(EGLBoolean, eglDestroySurface, (EGLDisplay,EGLSurface))		\
    XF(EGLBoolean, eglMakeCurrent, (EGLDisplay,EGLSurface,EGLSurface,EGLContext)) \
    XF(EGLBoolean, eglSwapBuffers, (EGLDisplay,EGLSurface))		\
    XF(EGLint, eglGetError, (void))					\
    XF(const char*, eglQueryString, (EGLDisplay,EGLint))		\
    XF(EGLBoolean, eglGetConfigAttrib, (EGLDisplay,EGLConfig,EGLint,EGLint*)) \
    XF(EGLSurface, eglCreateWindowSurface, (EGLDisplay,EGLConfig,EGLNativeWindowType,const EGLint*)) \
    XF(EGLBoolean, eglSwapInterval, (EGLDisplay,EGLint))

/* libwayland-egl, optional: EGL on a wl_surface of the same process (epx) */
#define WLEGL_FUNCS							\
    XF(void*, wl_egl_window_create, (void*,int,int))			\
    XF(void, wl_egl_window_destroy, (void*))				\
    XF(void, wl_egl_window_resize, (void*,int,int,int,int))
#endif /* GLP_X11 */

#define GL_FUNCS							\
    GF(void, glClearColor, (GLclampf,GLclampf,GLclampf,GLclampf))	\
    GF(void, glClear, (GLbitfield))					\
    GF(void, glClearDepth, (GLclampd))					\
    GF(void, glViewport, (GLint,GLint,GLsizei,GLsizei))			\
    GF(void, glScissor, (GLint,GLint,GLsizei,GLsizei))			\
    GF(void, glEnable, (GLenum))					\
    GF(void, glDisable, (GLenum))					\
    GF(void, glDepthFunc, (GLenum))					\
    GF(void, glDepthMask, (GLboolean))					\
    GF(void, glCullFace, (GLenum))					\
    GF(void, glFrontFace, (GLenum))					\
    GF(void, glBlendFunc, (GLenum,GLenum))				\
    GF(void, glShadeModel, (GLenum))					\
    GF(void, glPolygonMode, (GLenum,GLenum))				\
    GF(void, glHint, (GLenum,GLenum))					\
    GF(void, glLineWidth, (GLfloat))					\
    GF(void, glPointSize, (GLfloat))					\
    GF(void, glPixelStorei, (GLenum,GLint))				\
    GF(void, glFlush, (void))						\
    GF(void, glFinish, (void))						\
    GF(void, glMatrixMode, (GLenum))					\
    GF(void, glLoadIdentity, (void))					\
    GF(void, glPushMatrix, (void))					\
    GF(void, glPopMatrix, (void))					\
    GF(void, glLoadMatrixf, (const GLfloat*))				\
    GF(void, glMultMatrixf, (const GLfloat*))				\
    GF(void, glTranslatef, (GLfloat,GLfloat,GLfloat))			\
    GF(void, glRotatef, (GLfloat,GLfloat,GLfloat,GLfloat))		\
    GF(void, glScalef, (GLfloat,GLfloat,GLfloat))			\
    GF(void, glFrustum, (GLdouble,GLdouble,GLdouble,GLdouble,GLdouble,GLdouble)) \
    GF(void, glOrtho, (GLdouble,GLdouble,GLdouble,GLdouble,GLdouble,GLdouble)) \
    GF(void, glBegin, (GLenum))						\
    GF(void, glEnd, (void))						\
    GF(void, glVertex2f, (GLfloat,GLfloat))				\
    GF(void, glVertex3f, (GLfloat,GLfloat,GLfloat))			\
    GF(void, glColor3f, (GLfloat,GLfloat,GLfloat))			\
    GF(void, glColor4f, (GLfloat,GLfloat,GLfloat,GLfloat))		\
    GF(void, glNormal3f, (GLfloat,GLfloat,GLfloat))			\
    GF(void, glTexCoord2f, (GLfloat,GLfloat))				\
    GF(void, glLightfv, (GLenum,GLenum,const GLfloat*))			\
    GF(void, glLightModelfv, (GLenum,const GLfloat*))			\
    GF(void, glMaterialfv, (GLenum,GLenum,const GLfloat*))		\
    GF(void, glMaterialf, (GLenum,GLenum,GLfloat))			\
    GF(void, glColorMaterial, (GLenum,GLenum))				\
    GF(void, glEnableClientState, (GLenum))				\
    GF(void, glDisableClientState, (GLenum))				\
    GF(void, glVertexPointer, (GLint,GLenum,GLsizei,const void*))	\
    GF(void, glNormalPointer, (GLenum,GLsizei,const void*))		\
    GF(void, glColorPointer, (GLint,GLenum,GLsizei,const void*))	\
    GF(void, glTexCoordPointer, (GLint,GLenum,GLsizei,const void*))	\
    GF(void, glDrawArrays, (GLenum,GLint,GLsizei))			\
    GF(void, glDrawElements, (GLenum,GLsizei,GLenum,const void*))	\
    GF(void, glBindBuffer, (GLenum,GLuint))				\
    GF(void, glBufferData, (GLenum,GLsizeiptr,const void*,GLenum))	\
    GF(void, glBufferSubData, (GLenum,GLintptr,GLsizeiptr,const void*)) \
    GF(void, glDeleteBuffers, (GLsizei,const GLuint*))			\
    GF(void, glGenBuffers, (GLsizei,GLuint*))				\
    GF(void, glBindTexture, (GLenum,GLuint))				\
    GF(void, glTexParameteri, (GLenum,GLenum,GLint))			\
    GF(void, glTexImage2D, (GLenum,GLint,GLint,GLsizei,GLsizei,GLint,GLenum,GLenum,const void*)) \
    GF(void, glDeleteTextures, (GLsizei,const GLuint*))			\
    GF(void, glGenTextures, (GLsizei,GLuint*))				\
    GF(void, glNewList, (GLuint,GLenum))				\
    GF(void, glEndList, (void))						\
    GF(void, glCallList, (GLuint))					\
    GF(void, glDeleteLists, (GLuint,GLsizei))				\
    GF(GLuint, glGenLists, (GLsizei))					\
    GF(GLenum, glGetError, (void))					\
    GF(const GLubyte*, glGetString, (GLenum))				\
    GF(void, glReadPixels, (GLint,GLint,GLsizei,GLsizei,GLenum,GLenum,void*)) \
    GF(void, glGenFramebuffers, (GLsizei,GLuint*))			\
    GF(void, glBindFramebuffer, (GLenum,GLuint))			\
    GF(void, glDeleteFramebuffers, (GLsizei,const GLuint*))		\
    GF(GLenum, glCheckFramebufferStatus, (GLenum))			\
    GF(void, glFramebufferRenderbuffer, (GLenum,GLenum,GLenum,GLuint))	\
    GF(void, glFramebufferTexture2D, (GLenum,GLenum,GLenum,GLuint,GLint)) \
    GF(void, glGenRenderbuffers, (GLsizei,GLuint*))			\
    GF(void, glBindRenderbuffer, (GLenum,GLuint))			\
    GF(void, glDeleteRenderbuffers, (GLsizei,const GLuint*))		\
    GF(void, glRenderbufferStorage, (GLenum,GLenum,GLsizei,GLsizei))

/* the rest of the GL API, generated: make -C gen_src gl */
#include "glp_gl_funcs.h"

#ifdef GLP_X11
#define XF(r,n,a) static r (*xf_##n) a = NULL;
X11_FUNCS
GLX_FUNCS
EGL_FUNCS
WLEGL_FUNCS
#undef XF
#endif
#define GF(r,n,a) static r (APIENTRY *fp_##n) a = NULL;
GL_FUNCS GL_FUNCS_GEN
#undef GF
static void* fp_none = (void*) &fp_none;   /* "always loaded" */

typedef struct { const char* name; void** fp; } fentry_t;

#ifdef GLP_X11
static fentry_t x11_tab[] = {
#define XF(r,n,a) { #n, (void**) &xf_##n },
    X11_FUNCS
    { NULL, NULL }
};
static fentry_t glx_tab[] = {
    GLX_FUNCS
    { NULL, NULL }
};
static fentry_t egl_tab[] = {
    EGL_FUNCS
    { NULL, NULL }
};
static fentry_t wlegl_tab[] = {
    WLEGL_FUNCS
#undef XF
    { NULL, NULL }
};
#endif
static fentry_t gl_tab[] = {
#define GF(r,n,a) { #n, (void**) &fp_##n },
    GL_FUNCS GL_FUNCS_GEN
#undef GF
    { NULL, NULL }
};

static void* x11_handle = NULL;
static void* gl_handle  = NULL;
static int   glx_ok     = 0;      /* GLX entry points found in libGL */
static void* egl_handle = NULL;
static char  dl_error[256] = "";

/* one EGL display for all EGL contexts, initialised on first use, never
   terminated (eglTerminate would pull it from under other contexts) */
static ErlNifMutex* egl_mtx;
#ifdef GLP_X11
static void* wlegl_handle = NULL;
static char  egl_error[256] = "";
static EGLDisplay egl_dpy = EGL_NO_DISPLAY;
static int egl_no_config = 0;     /* EGL_KHR_no_config_context */
static int egl_surfaceless = 0;   /* EGL_KHR_surfaceless_context */
#endif

/* ------------------------------------------------------------------ */
/* data structures                                                     */
/* ------------------------------------------------------------------ */

typedef union {
    float     f;
    double    d;
    int64_t   i;
    uint64_t  u;
    void*     p;
    ERL_NIF_TERM t;
    struct { uint32_t off, len; } v;   /* payload offset (from args) */
    struct { uint32_t op, n; } h;      /* header: op and total slots */
} slot_t;

typedef struct {
    size_t   size;
    uint8_t* ptr;
} data_t;

typedef struct batch {
    struct batch* next;
    slot_t*     buf;
    size_t      len;
    ErlNifEnv*  env;        /* binaries and refs kept alive here */
    void**      keeps;      /* data_t resources to release */
    size_t      nkeeps;
    uint64_t    nops;
    uint64_t    nswaps;
    ErlNifPid   owner;
} batch_t;

/* a process waiting for frames to complete (frame pacing) */
typedef struct waiter {
    struct waiter* next;
    ErlNifPid    pid;
    ErlNifEnv*   env;
    ERL_NIF_TERM ref;
    uint64_t     target;     /* wake when swaps_done >= target */
} waiter_t;

typedef struct ctx {
    ErlNifMutex* mtx;
    ErlNifCond*  cnd;
    batch_t*   head;
    batch_t**  tail;
#ifdef _WIN32
    HANDLE     wake;         /* event object, wakes the GL thread */
#else
    int        efd;          /* eventfd (macOS: pipe), wakes the GL thread */
    int        efd_w;        /* its writing end: efd, or the pipe's */
#endif
    int        refc;         /* handle + GL thread */
    int        quit;
    /* frame pacing, protected by mtx */
    uint64_t   swaps_queued;
    uint64_t   swaps_done;
    waiter_t*  waiters;
    int        init_done;
    int        init_err;
    char       errbuf[128];
    /* options */
    uint64_t   foreign;      /* someone's window: X window id, HWND */
    int        width, height;
    char       title[128];
    char       display_name[128];
    int        debug;
    int        swap_interval;
    ErlNifPid  owner;        /* receives events */
    ErlNifEnv* tag_env;
    ERL_NIF_TERM tag;
    /* GL thread only */
#ifdef _WIN32
    HWND       hwnd;
    HDC        hdc;
    HGLRC      hglrc;
#elif defined(__APPLE__)
    void*      cgl;          /* CGLContextObj, current in the GL thread */
    struct glp_mac* mac;     /* the Cocoa side: view, window, NSOpenGLContext */
    int        profile;      /* 0 legacy (GL 2.1), 1 core (GL 4.1) */
#else
    Display*   dpy;
    Window     win;
#endif
    int        own_window;
    int        hidden;      /* own window never mapped (offscreen use) */
    int        platform;    /* PLATFORM_AUTO | _GLX | _EGL, as asked */
    int        egl;         /* this context is an EGL one */
    void*      wl_display;  /* wayland: epx's wl_display and wl_surface */
    void*      wl_surface;
    void*      wl_ewin;     /* wl_egl_window on wl_surface */
    void*      wl_parent;   /* wayland_sub: another toolkit's surface, */
    glp_wlsub_t* wl_sub;    /* ... and our subsurface on it */
    int        sub_x, sub_y, scale;
#ifdef GLP_X11
    EGLDisplay edpy;
    EGLContext ectx;
    EGLSurface esurf;       /* pbuffer, when not surfaceless */
    Colormap   cmap;
    GLXContext glx;
    Atom       wm_delete;
#endif
    int        in_begin;
    data_t*    hold[4];      /* client arrays: vertex,normal,color,texcoord */
    /* statistics (GL thread) */
    uint64_t   n_batches;
    uint64_t   n_ops;
    uint64_t   exec_ns;
} ctx_t;

/* the Erlang visible context handle (resource) */
typedef struct {
    ctx_t*     c;
} ctx_handle_t;

typedef struct {
    ctx_t*     ctx;
    ctx_handle_t* handle;    /* kept */
    ErlNifPid  owner;
    slot_t*    buf;
    size_t     len;
    size_t     cap;
    ErlNifEnv* env;
    void**     keeps;
    size_t     nkeeps;
    size_t     kcap;
    uint64_t   nops;
    uint64_t   nswaps;
    uint64_t   submits;
} stream_t;

static ErlNifResourceType* ctx_rt;
static ErlNifResourceType* stream_rt;
static ErlNifResourceType* data_rt;

/* ------------------------------------------------------------------ */
/* atoms                                                               */
/* ------------------------------------------------------------------ */
#define ATOMS \
    A(ok) A(error) A(undefined) A(true) A(false) A(null) A(badarg) \
    A(notsup) A(no_context) A(not_owner) A(closed) A(glp_reply) \
    A(glp_error) A(glp_event) A(resize) A(close) A(key) A(button) \
    A(expose) A(visible) A(window) A(width) A(height) A(title) A(debug) A(tag) \
    A(swap_interval) A(display) A(float) A(double) A(byte) A(ubyte) \
    A(short) A(ushort) A(int) A(uint) A(gl) A(x11) A(missing) A(glp) A(glp_frame) A(wait) A(glp_closed) A(destroyed) A(platform) A(egl) A(glx) A(auto) A(wayland) A(wayland_sub) \
    A(cocoa) A(profile) A(core) A(legacy)

#define A(x) static ERL_NIF_TERM atm_##x;
ATOMS
#undef A
#define ATOM(x) atm_##x

/* ------------------------------------------------------------------ */
/* op table                                                            */
/* ------------------------------------------------------------------ */
enum {
#define OP(n,s,f,code) OP_##n,
#include "glp_ops.h"
#undef OP
    OP_COUNT
};

typedef struct {
    const char*  name;
    const char*  sig;
    int          nargs;
    int          sync;
    int          submit;   /* submit stream after this op */
    void**       fp;
    ERL_NIF_TERM atom;
} opinfo_t;

static opinfo_t ops[OP_COUNT] = {
#define OP(n,s,f,code) { #n, s, sizeof(s)-1, 0, 0, (void**) &fp_##f, 0 },
#include "glp_ops.h"
#undef OP
};

/* open addressing, kept at most half full: a power of two >= 2*OP_COUNT */
#define OP_HASH_SIZE \
    ((OP_COUNT) <= 256 ? 512 : (OP_COUNT) <= 512 ? 1024 :		\
     (OP_COUNT) <= 1024 ? 2048 : (OP_COUNT) <= 2048 ? 4096 : 8192)
_Static_assert(2*OP_COUNT <= OP_HASH_SIZE, "op hash too small");
static int op_hash[OP_HASH_SIZE];    /* atom -> op, -1 = empty */

static void op_hash_init(void)
{
    int i;
    for (i = 0; i < OP_HASH_SIZE; i++) op_hash[i] = -1;
    for (i = 0; i < OP_COUNT; i++) {
	unsigned h = (unsigned)((ops[i].atom >> 6) * 2654435761u) % OP_HASH_SIZE;
	while (op_hash[h] >= 0) h = (h + 1) % OP_HASH_SIZE;
	op_hash[h] = i;
    }
}

static int op_lookup(ERL_NIF_TERM a)
{
    unsigned h = (unsigned)((a >> 6) * 2654435761u) % OP_HASH_SIZE;
    while (op_hash[h] >= 0) {
	if (ops[op_hash[h]].atom == a) return op_hash[h];
	h = (h + 1) % OP_HASH_SIZE;
    }
    return -1;
}

/* ------------------------------------------------------------------ */
/* X error handling (shared with other X users in the VM, e.g. epx)    */
/* ------------------------------------------------------------------ */
static ErlNifMutex*  xerr_mtx;
#ifdef GLP_X11
static XErrorHandler xerr_prev = NULL;
static int           xerr_installed = 0;
static Display*      xerr_dpy[MAX_DISPLAYS];

static int glp_x_error(Display* d, XErrorEvent* e)
{
    int i, ours = 0;
    for (i = 0; i < MAX_DISPLAYS; i++)
	if (xerr_dpy[i] == d) { ours = 1; break; }
    if (ours) {
	char buf[128];
	xf_XGetErrorText(d, e->error_code, buf, sizeof(buf));
	fprintf(stderr, "glp: X error: %s (request %d)\r\n",
		buf, e->request_code);
	return 0;
    }
    if (xerr_prev) return xerr_prev(d, e);
    return 0;
}

static void xerr_register(Display* d, int add)
{
    int i;
    enif_mutex_lock(xerr_mtx);
    if (add) {
	/* (re)install, someone (e.g. epx) may have replaced us: chain */
	XErrorHandler old = xf_XSetErrorHandler(glp_x_error);
	if (old != glp_x_error) xerr_prev = old;
	xerr_installed = 1;
    }
    for (i = 0; i < MAX_DISPLAYS; i++) {
	if (add && xerr_dpy[i] == NULL) { xerr_dpy[i] = d; break; }
	if (!add && xerr_dpy[i] == d) { xerr_dpy[i] = NULL; break; }
    }
    enif_mutex_unlock(xerr_mtx);
}
#endif

/* ------------------------------------------------------------------ */
/* helpers used by op code (GL thread)                                 */
/* ------------------------------------------------------------------ */
#define AF(k)   (a[k].f)
#define AD(k)   (a[k].d)
#define AI(k)   ((GLint) a[k].i)
#define AU(k)   ((GLuint) a[k].u)
#define AFV(k)  ((const GLfloat*) &a[a[k].v.off])
#define AUV(k)  ((const GLuint*) &a[a[k].v.off])
#define ALEN(k) ((GLsizei) a[k].v.len)
#define ADV(k)  ((const GLdouble*) &a[a[k].v.off])
#define AIV(k)  ((const GLint*) &a[a[k].v.off])
#define AQV(k)  ((const void*) &a[a[k].v.off])
#define ASTR(k) ((const GLchar*) &a[a[k].v.off])
#define ASV(k)  arg_strs(a, (k))
#define AP(k)   (a[a[k].v.off].p)
#define APSZ(k) (a[a[k].v.off+1].u)
#define APRES(k) ((data_t*) a[a[k].v.off+2].p)
#define AREF(k) (a[k].t)
#define HOLD(ix,k) ctx_hold(c, (ix), APRES(k))
#define REPLY(k, expr) do {						\
	ErlNifEnv* E = enif_alloc_env();				\
	reply_send(bt, E, AREF(k), (expr));				\
    } while(0)

static void reply_send(batch_t* bt, ErlNifEnv* E, ERL_NIF_TERM ref,
		       ERL_NIF_TERM res)
{
    ERL_NIF_TERM msg = enif_make_tuple3(E, ATOM(glp_reply),
					enif_make_copy(E, ref), res);
    enif_send(NULL, &bt->owner, E, msg);
    enif_free_env(E);
}

static ERL_NIF_TERM make_cstr(ErlNifEnv* E, const char* s)
{
    ERL_NIF_TERM bin;
    size_t n;
    if (s == NULL) return ATOM(undefined);
    n = strlen(s);
    memcpy(enif_make_new_binary(E, n, &bin), s, n);
    return bin;
}

/* 'S' argument: n byte offsets, then the NUL terminated strings;
   returns an allocated pointer array, enif_free it after the call */
static const GLchar** arg_strs(slot_t* a, int k)
{
    size_t n = a[k].v.len, i;
    slot_t* base = &a[a[k].v.off];
    const char* chars = (const char*) &base[n];
    const GLchar** v = enif_alloc((n ? n : 1) * sizeof(GLchar*));
    for (i = 0; i < n; i++) v[i] = chars + base[i].u;
    return v;
}

/* zeroed scratch memory for output arguments */
static void* glp_tmp(size_t size)
{
    void* p = enif_alloc(size ? size : 1);
    memset(p, 0, size ? size : 1);
    return p;
}

/* replies: element i of an output array of kind
   i GLint, u GLuint/GLenum, f GLfloat, d GLdouble, q GLint64,
   Q GLuint64, b GLboolean */
static ERL_NIF_TERM mk_num(ErlNifEnv* E, const void* p, size_t i, char kind)
{
    switch (kind) {
    case 'i': return enif_make_int(E, ((const GLint*) p)[i]);
    case 'u': return enif_make_uint(E, ((const GLuint*) p)[i]);
    case 'f': return enif_make_double(E, ((const GLfloat*) p)[i]);
    case 'd': return enif_make_double(E, ((const GLdouble*) p)[i]);
    case 'q': return enif_make_int64(E, ((const int64_t*) p)[i]);
    case 'Q': return enif_make_uint64(E, ((const uint64_t*) p)[i]);
    case 'b': return ((const GLboolean*) p)[i] ? ATOM(true) : ATOM(false);
    default:  return ATOM(undefined);
    }
}

static ERL_NIF_TERM mk_nums(ErlNifEnv* E, const void* p, size_t n, char kind,
			    int as_tuple)
{
    size_t i;
    if (as_tuple) {
	ERL_NIF_TERM buf[16] = {0};
	ERL_NIF_TERM* el = (n <= 16) ? buf : enif_alloc(n*sizeof(ERL_NIF_TERM));
	ERL_NIF_TERM t;
	for (i = 0; i < n; i++) el[i] = mk_num(E, p, i, kind);
	t = enif_make_tuple_from_array(E, el, (unsigned) n);
	if (el != buf) enif_free(el);
	return t;
    }
    else {
	ERL_NIF_TERM list = enif_make_list(E, 0);
	for (i = n; i > 0; i--)
	    list = enif_make_list_cell(E, mk_num(E, p, i-1, kind), list);
	return list;
    }
}

static ERL_NIF_TERM mk_strn(ErlNifEnv* E, const GLchar* str, GLsizei len)
{
    ERL_NIF_TERM bin;
    if (str == NULL || len < 0) len = 0;
    memcpy(enif_make_new_binary(E, (size_t) len, &bin), str, (size_t) len);
    return bin;
}

#include "glp_pname.h"
/* generated: one getter call per pname op (gen_src/glp_gen_gl.erl) */
#include "glp_pget_gl.h"

static ERL_NIF_TERM gen_names(ErlNifEnv* E,
			      void (APIENTRY *gen)(GLsizei, GLuint*), int n)
{
    GLuint buf[64];
    GLuint* names = (n <= 64) ? buf : enif_alloc(n*sizeof(GLuint));
    ERL_NIF_TERM list = enif_make_list(E, 0);
    int i;
    if (n <= 0) return list;
    gen(n, names);
    for (i = n-1; i >= 0; i--)
	list = enif_make_list_cell(E, enif_make_uint(E, names[i]), list);
    if (names != buf) enif_free(names);
    return list;
}

/* GL rows come bottom first; top_first turns them (image file order) */
static ERL_NIF_TERM read_pixels_(ErlNifEnv* E, GLint x, GLint y,
				 GLsizei w, GLsizei h, GLenum fmt, GLenum type,
				 int top_first);

static ERL_NIF_TERM read_pixels(ErlNifEnv* E, GLint x, GLint y,
				GLsizei w, GLsizei h, GLenum fmt, GLenum type)
{
    return read_pixels_(E, x, y, w, h, fmt, type, 0);
}

static ERL_NIF_TERM read_image(ErlNifEnv* E, GLint x, GLint y,
			       GLsizei w, GLsizei h, GLenum fmt, GLenum type)
{
    return read_pixels_(E, x, y, w, h, fmt, type, 1);
}

static ERL_NIF_TERM read_pixels_(ErlNifEnv* E, GLint x, GLint y,
				 GLsizei w, GLsizei h, GLenum fmt, GLenum type,
				 int top_first)
{
    int comps, bs;
    size_t sz;
    ERL_NIF_TERM bin;
    void* p;
    switch (fmt) {
    case GL_RGBA: case GL_BGRA: comps = 4; break;
    case GL_RGB:  case GL_BGR:  comps = 3; break;
    default: comps = 1; break;
    }
    switch (type) {
    case GL_FLOAT: case GL_INT: case GL_UNSIGNED_INT: bs = 4; break;
    case GL_SHORT: case GL_UNSIGNED_SHORT: bs = 2; break;
    default: bs = 1; break;
    }
    if (w <= 0 || h <= 0) w = h = 0;
    sz = (size_t) w * h * comps * bs;
    p = enif_make_new_binary(E, sz, &bin);
    if (sz) {
	fp_glPixelStorei(GL_PACK_ALIGNMENT, 1);
	fp_glReadPixels(x, y, w, h, fmt, type, p);
	if (top_first && h > 1) {
	    size_t row = sz / h;
	    unsigned char* tmp = enif_alloc(row);
	    unsigned char* a = p;
	    unsigned char* b = a + (size_t)(h - 1) * row;
	    for (; a < b; a += row, b -= row) {
		memcpy(tmp, a, row);
		memcpy(a, b, row);
		memcpy(b, tmp, row);
	    }
	    enif_free(tmp);
	}
    }
    return bin;
}

static void ctx_hold(ctx_t* c, int ix, data_t* d)
{
    if (d) enif_keep_resource(d);
    if (c->hold[ix]) enif_release_resource(c->hold[ix]);
    c->hold[ix] = d;
}

static void ctx_release_waiters(ctx_t* c, int all)
{
    waiter_t** pp = &c->waiters;
    while (*pp) {
	waiter_t* w = *pp;
	if (all || c->swaps_done >= w->target) {
	    ERL_NIF_TERM msg = enif_make_tuple2(w->env, atm_glp_frame, w->ref);
	    enif_send(NULL, &w->pid, w->env, msg);
	    enif_free_env(w->env);
	    *pp = w->next;
	    enif_free(w);
	}
	else
	    pp = &w->next;
    }
}

#ifdef _WIN32
static void wgl_swap(ctx_t* c);
#elif defined(__APPLE__)
static void cgl_swap(ctx_t* c);
#endif

static void ctx_swap(ctx_t* c)
{
#ifdef _WIN32
    wgl_swap(c);
#elif defined(__APPLE__)
    cgl_swap(c);
#else
    if (c->egl) {               /* hidden surfaceless: nothing to show */
	if (c->esurf) xf_eglSwapBuffers(c->edpy, c->esurf);
    }
    else
	xf_glXSwapBuffers(c->dpy, c->win);
#endif
    enif_mutex_lock(c->mtx);
    c->swaps_done++;
    if (c->waiters) ctx_release_waiters(c, 0);
    enif_mutex_unlock(c->mtx);
}

/* the window changed size: an X window's GL drawable follows by itself,
   a wl_egl_window must be told (takes effect at the next swap) */
static void ctx_resize(ctx_t* c, int w, int h)
{
    if (w <= 0 || h <= 0) return;
    c->width = w;
    c->height = h;
#ifdef GLP_X11
    if (c->wl_ewin)
        xf_wl_egl_window_resize(c->wl_ewin, w * c->scale, h * c->scale, 0, 0);
#endif
}

/* the window moved inside its toplevel (wayland subsurface, else no-op) */
static void ctx_move(ctx_t* c, int x, int y)
{
    c->sub_x = x;
    c->sub_y = y;
#ifdef GLP_X11
    if (c->wl_sub) glp_wlsub_move(c->wl_sub, x, y);
#endif
}

static ERL_NIF_TERM ctx_stats(ErlNifEnv* E, ctx_t* c)
{
    return enif_make_tuple3(E, enif_make_uint64(E, c->n_batches),
			    enif_make_uint64(E, c->n_ops),
			    enif_make_uint64(E, c->exec_ns));
}

static uint64_t now_ns(void)
{
#ifdef _WIN32
    static LARGE_INTEGER freq;
    LARGE_INTEGER t;
    if (freq.QuadPart == 0) QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&t);
    return (uint64_t) ((double) t.QuadPart * 1e9 / (double) freq.QuadPart);
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t) ts.tv_sec * 1000000000ull + ts.tv_nsec;
#endif
}

/* ------------------------------------------------------------------ */
/* batch execution (GL thread)                                         */
/* ------------------------------------------------------------------ */
static void ctx_unref(ctx_t* c);

static void batch_free(batch_t* b)
{
    size_t i;
    for (i = 0; i < b->nkeeps; i++)
	enif_release_resource(b->keeps[i]);
    if (b->keeps) enif_free(b->keeps);
    if (b->env) enif_free_env(b->env);
    enif_free(b->buf);
    enif_free(b);
}

/* drop a batch without executing it, synchronous callers get
   {glp_closed, Ref} so they do not wait forever */
static void batch_drop_from(batch_t* b, slot_t* p)
{
    slot_t* end = b->buf + b->len;
    while (p < end) {
	uint32_t op = p->h.op;
	if (ops[op].sync) {
	    slot_t* a = p + 1;
	    ErlNifEnv* E = enif_alloc_env();
	    ERL_NIF_TERM msg = enif_make_tuple2(E, ATOM(glp_closed),
		enif_make_copy(E, AREF(ops[op].nargs - 1)));
	    enif_send(NULL, &b->owner, E, msg);
	    enif_free_env(E);
	}
	p += p->h.n;
    }
    batch_free(b);
}

static void batch_drop(batch_t* b) { batch_drop_from(b, b->buf); }

static void send_event(ctx_t* c, ErlNifEnv* E, ERL_NIF_TERM ev)
{
    ERL_NIF_TERM msg = enif_make_tuple3(E, ATOM(glp_event),
					enif_make_copy(E, c->tag), ev);
    enif_send(NULL, &c->owner, E, msg);
}

static void check_gl_error(ctx_t* c, batch_t* bt, int op)
{
    GLenum err;
    if (c->in_begin || op == OP_getError) return;
    while ((err = fp_glGetError()) != GL_NO_ERROR) {
	ErlNifEnv* E = enif_alloc_env();
	ERL_NIF_TERM msg = enif_make_tuple4(E, ATOM(glp_error),
					    enif_make_copy(E, c->tag),
					    ops[op].atom,
					    enif_make_uint(E, err));
	enif_send(NULL, &bt->owner, E, msg);
	enif_free_env(E);
    }
}

/* returns NULL when done, or where it stopped because of close */
static slot_t* exec_batch(ctx_t* c, batch_t* bt)
{
    slot_t* p   = bt->buf;
    slot_t* end = p + bt->len;

    while (p < end) {
	uint32_t op = p->h.op;
	uint32_t n  = p->h.n;
	slot_t*  a  = p + 1;
	(void) a;
	switch (op) {
#define OP(nm,s,f,code) case OP_##nm: { code; } break;
#include "glp_ops.h"
#undef OP
	default: break;
	}
	if (c->debug) check_gl_error(c, bt, op);
	p += n;
	/* a swap may block (vsync), react to close between frames */
	if (op == OP_swapBuffers && __atomic_load_n(&c->quit, __ATOMIC_RELAXED))
	    return p;
    }
    return NULL;
}

/* ------------------------------------------------------------------ */
/* context thread                                                      */
/* ------------------------------------------------------------------ */

static int ctx_fail(ctx_t* c, const char* msg)
{
    snprintf(c->errbuf, sizeof(c->errbuf), "%s", msg);
    return -1;
}

#ifdef _WIN32
static void* ctx_main(void* arg);
#include "glp_wgl.h"
#elif defined(__APPLE__)
static void* ctx_main(void* arg);
#include "glp_cgl.h"
#else
static GLXFBConfig pick_config_for_visual(ctx_t* c, int scr, VisualID vid,
					  GLXFBConfig** cfgs_out)
{
    int n, i, best = -1, best_score = -1;
    GLXFBConfig* cfgs = xf_glXGetFBConfigs(c->dpy, scr, &n);
    *cfgs_out = cfgs;
    if (!cfgs) return NULL;
    for (i = 0; i < n; i++) {
	int v, rt, dt, db, depth, stencil, score;
	xf_glXGetFBConfigAttrib(c->dpy, cfgs[i], GLX_VISUAL_ID, &v);
	if ((VisualID) v != vid) continue;
	xf_glXGetFBConfigAttrib(c->dpy, cfgs[i], GLX_RENDER_TYPE, &rt);
	xf_glXGetFBConfigAttrib(c->dpy, cfgs[i], GLX_DRAWABLE_TYPE, &dt);
	if (!(rt & GLX_RGBA_BIT) || !(dt & GLX_WINDOW_BIT)) continue;
	xf_glXGetFBConfigAttrib(c->dpy, cfgs[i], GLX_DOUBLEBUFFER, &db);
	xf_glXGetFBConfigAttrib(c->dpy, cfgs[i], GLX_DEPTH_SIZE, &depth);
	xf_glXGetFBConfigAttrib(c->dpy, cfgs[i], GLX_STENCIL_SIZE, &stencil);
	score = db*10000 + depth*10 + (stencil ? 1 : 0);
	if (score > best_score) { best_score = score; best = i; }
    }
    return (best >= 0) ? cfgs[best] : NULL;
}

static int ctx_init_x(ctx_t* c)
{
    GLXFBConfig cfg = NULL;
    GLXFBConfig* cfgs = NULL;
    int scr;

    if (!gl_handle || !x11_handle)
	return ctx_fail(c, "libGL/libX11 not loaded");
    c->dpy = xf_XOpenDisplay(c->display_name[0] ? c->display_name : NULL);
    if (!c->dpy)
	return ctx_fail(c, "cannot open display");
    xerr_register(c->dpy, 1);
    scr = DefaultScreen(c->dpy);

    if (c->foreign) {
	XWindowAttributes wa;
	if (!xf_XGetWindowAttributes(c->dpy, c->foreign, &wa))
	    return ctx_fail(c, "bad window");
	cfg = pick_config_for_visual(c, scr, wa.visual->visualid, &cfgs);
	if (!cfg) {
	    if (cfgs) xf_XFree(cfgs);
	    return ctx_fail(c, "no GLX config for window visual");
	}
	c->win = c->foreign;
	c->width = wa.width;
	c->height = wa.height;
    }
    else {
	static const int attrs[] = {
	    GLX_X_RENDERABLE, True,
	    GLX_DRAWABLE_TYPE, GLX_WINDOW_BIT,
	    GLX_RENDER_TYPE, GLX_RGBA_BIT,
	    GLX_RED_SIZE, 8, GLX_GREEN_SIZE, 8, GLX_BLUE_SIZE, 8,
	    GLX_DEPTH_SIZE, 24,
	    GLX_DOUBLEBUFFER, True,
	    None
	};
	int n;
	XVisualInfo* vi;
	XSetWindowAttributes swa;
	Window root;
	XEvent ev;

	cfgs = xf_glXChooseFBConfig(c->dpy, scr, attrs, &n);
	if (!cfgs || n == 0)
	    return ctx_fail(c, "no matching GLX config");
	cfg = cfgs[0];
	vi = xf_glXGetVisualFromFBConfig(c->dpy, cfg);
	if (!vi) {
	    xf_XFree(cfgs);
	    return ctx_fail(c, "no visual for GLX config");
	}
	root = RootWindow(c->dpy, vi->screen);
	memset(&swa, 0, sizeof(swa));
	c->cmap = xf_XCreateColormap(c->dpy, root, vi->visual, AllocNone);
	swa.colormap = c->cmap;
	swa.border_pixel = 0;
	swa.event_mask = StructureNotifyMask | ExposureMask |
	    KeyPressMask | ButtonPressMask;
	c->win = xf_XCreateWindow(c->dpy, root, 0, 0, c->width, c->height,
				  0, vi->depth, InputOutput, vi->visual,
				  CWColormap | CWBorderPixel | CWEventMask,
				  &swa);
	xf_XFree(vi);
	if (!c->win) {
	    xf_XFree(cfgs);
	    return ctx_fail(c, "cannot create window");
	}
	c->own_window = 1;
	xf_XStoreName(c->dpy, c->win, c->title[0] ? c->title : "glp");
	c->wm_delete = xf_XInternAtom(c->dpy, "WM_DELETE_WINDOW", False);
	xf_XSetWMProtocols(c->dpy, c->win, &c->wm_delete, 1);
	if (!c->hidden) {
	    xf_XMapWindow(c->dpy, c->win);
	    do {
		xf_XNextEvent(c->dpy, &ev);
	    } while (!(ev.type == MapNotify && ev.xmap.window == c->win));
	}
    }

    c->glx = xf_glXCreateNewContext(c->dpy, cfg, GLX_RGBA_TYPE, NULL, True);
    xf_XFree(cfgs);
    if (!c->glx)
	return ctx_fail(c, "cannot create GLX context");
    if (!xf_glXMakeCurrent(c->dpy, c->win, c->glx))
	return ctx_fail(c, "glXMakeCurrent failed");

    if (c->swap_interval >= 0) {
	int (*mesa)(unsigned) = (int (*)(unsigned))
	    xf_glXGetProcAddressARB((const GLubyte*) "glXSwapIntervalMESA");
	void (*ext)(Display*, GLXDrawable, int) =
	    (void (*)(Display*, GLXDrawable, int))
	    xf_glXGetProcAddressARB((const GLubyte*) "glXSwapIntervalEXT");
	if (ext) ext(c->dpy, c->win, c->swap_interval);
	else if (mesa) mesa((unsigned) c->swap_interval);
    }
    return 0;
}

static int has_ext(const char* list, const char* ext)
{
    size_t n = strlen(ext);
    const char* p = list;
    while (p && (p = strstr(p, ext)) != NULL) {
	if ((p == list || p[-1] == ' ') && (p[n] == ' ' || p[n] == '\0'))
	    return 1;
	p += n;
    }
    return 0;
}

/* the shared EGL display: the surfaceless platform needs no window
   system (no X, no Wayland), only a render node */
static int egl_display(char* err, size_t len)
{
    int r = 0;
    enif_mutex_lock(egl_mtx);
    if (egl_dpy == EGL_NO_DISPLAY) {
	const char* cext = xf_eglQueryString(EGL_NO_DISPLAY, EGL_EXTENSIONS);
	PFNEGLGETPLATFORMDISPLAYEXTPROC gpd = (PFNEGLGETPLATFORMDISPLAYEXTPROC)
	    xf_eglGetProcAddress("eglGetPlatformDisplayEXT");
	EGLint maj, min;
	EGLDisplay d;
	if (!gpd || !cext || !has_ext(cext, "EGL_MESA_platform_surfaceless")) {
	    snprintf(err, len, "EGL: no surfaceless platform");
	    r = -1;
	}
	else if ((d = gpd(EGL_PLATFORM_SURFACELESS_MESA, EGL_DEFAULT_DISPLAY,
			  NULL)) == EGL_NO_DISPLAY ||
		 !xf_eglInitialize(d, &maj, &min)) {
	    snprintf(err, len, "eglInitialize failed (0x%x)", xf_eglGetError());
	    r = -1;
	}
	else {
	    const char* ext = xf_eglQueryString(d, EGL_EXTENSIONS);
	    egl_no_config = has_ext(ext, "EGL_KHR_no_config_context");
	    egl_surfaceless = has_ext(ext, "EGL_KHR_surfaceless_context");
	    egl_dpy = d;
	}
    }
    enif_mutex_unlock(egl_mtx);
    return r;
}

/* EGL on epx's wl_surface: the display is epx's connection (wayland
   objects belong to one connection), Mesa uses a private event queue on
   it, so epx's backend thread keeps dispatching the default queue */
static int ctx_init_wayland(ctx_t* c)
{
    char err[128];
    PFNEGLGETPLATFORMDISPLAYEXTPROC gpd = (PFNEGLGETPLATFORMDISPLAYEXTPROC)
	xf_eglGetProcAddress("eglGetPlatformDisplayEXT");
    const char* cext = xf_eglQueryString(EGL_NO_DISPLAY, EGL_EXTENSIONS);
    static const EGLint attrs[] = {
	EGL_RENDERABLE_TYPE, EGL_OPENGL_BIT, EGL_SURFACE_TYPE, EGL_WINDOW_BIT,
	EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8,
	EGL_DEPTH_SIZE, 24, EGL_NONE };
    EGLConfig cfgs[64], cfg = NULL;
    EGLint maj, min, n = 0, i, best = -1;

    if (!wlegl_handle)
	return ctx_fail(c, "libwayland-egl not loaded");
    if (!gpd || !cext || !has_ext(cext, "EGL_EXT_platform_wayland"))
	return ctx_fail(c, "EGL: no wayland platform");
    c->edpy = gpd(EGL_PLATFORM_WAYLAND_EXT, c->wl_display, NULL);
    /* initialising again is a no-op, it is never terminated: another
       context (or epx) may use the same display */
    if (c->edpy == EGL_NO_DISPLAY || !xf_eglInitialize(c->edpy, &maj, &min)) {
	snprintf(err, sizeof(err), "eglInitialize failed (0x%x)",
		 xf_eglGetError());
	return ctx_fail(c, err);
    }
    if (!xf_eglBindAPI(EGL_OPENGL_API))
	return ctx_fail(c, "eglBindAPI(EGL_OPENGL_API) failed");
    if (!xf_eglChooseConfig(c->edpy, attrs, cfgs, 64, &n) || n < 1)
	return ctx_fail(c, "eglChooseConfig: no config");
    /* no alpha: an alpha channel would make the window translucent */
    for (i = 0; i < n; i++) {
	EGLint a = 0, st = 0;
	xf_eglGetConfigAttrib(c->edpy, cfgs[i], EGL_ALPHA_SIZE, &a);
	xf_eglGetConfigAttrib(c->edpy, cfgs[i], EGL_STENCIL_SIZE, &st);
	if (a == 0 && (best < 0 || st > 0)) { best = i; if (st > 0) break; }
    }
    cfg = cfgs[best < 0 ? 0 : best];
    if (c->wl_parent) {
        /* another toolkit's window (wx): a subsurface of our own on it */
        c->wl_sub = glp_wlsub_create(c->wl_display, c->wl_parent,
                                     c->sub_x, c->sub_y, c->scale,
                                     err, sizeof(err));
        if (!c->wl_sub)
            return ctx_fail(c, err);
        c->wl_surface = glp_wlsub_surface(c->wl_sub);
    }
    c->wl_ewin = xf_wl_egl_window_create(c->wl_surface, c->width * c->scale,
                                         c->height * c->scale);
    if (!c->wl_ewin)
	return ctx_fail(c, "wl_egl_window_create failed");
    c->esurf = xf_eglCreateWindowSurface(c->edpy, cfg,
					 (EGLNativeWindowType) c->wl_ewin, NULL);
    if (c->esurf == EGL_NO_SURFACE) {
	snprintf(err, sizeof(err), "eglCreateWindowSurface failed (0x%x)",
		 xf_eglGetError());
	return ctx_fail(c, err);
    }
    c->ectx = xf_eglCreateContext(c->edpy, cfg, EGL_NO_CONTEXT, NULL);
    if (c->ectx == EGL_NO_CONTEXT) {
	snprintf(err, sizeof(err), "eglCreateContext failed (0x%x)",
		 xf_eglGetError());
	return ctx_fail(c, err);
    }
    if (!xf_eglMakeCurrent(c->edpy, c->esurf, c->esurf, c->ectx)) {
	snprintf(err, sizeof(err), "eglMakeCurrent failed (0x%x)",
		 xf_eglGetError());
	return ctx_fail(c, err);
    }
    if (c->swap_interval >= 0)
	xf_eglSwapInterval(c->edpy, c->swap_interval);
    return 0;
}

static int ctx_init_egl(ctx_t* c)
{
    char err[128];
    EGLConfig cfg = (EGLConfig) 0;      /* EGL_NO_CONFIG_KHR */

    if (c->wl_surface)
	return ctx_init_wayland(c);
    if (egl_display(err, sizeof(err)) < 0)
	return ctx_fail(c, err);
    c->edpy = egl_dpy;
    if (!xf_eglBindAPI(EGL_OPENGL_API))
	return ctx_fail(c, "eglBindAPI(EGL_OPENGL_API) failed");
    if (!egl_no_config || !egl_surfaceless) {
	static const EGLint attrs[] = {
	    EGL_RENDERABLE_TYPE, EGL_OPENGL_BIT,
	    EGL_SURFACE_TYPE, EGL_PBUFFER_BIT,
	    EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8,
	    EGL_DEPTH_SIZE, 24, EGL_NONE };
	EGLint n = 0;
	if (!xf_eglChooseConfig(c->edpy, attrs, &cfg, 1, &n) || n < 1)
	    return ctx_fail(c, "eglChooseConfig: no config");
    }
    c->ectx = xf_eglCreateContext(c->edpy, cfg, EGL_NO_CONTEXT, NULL);
    if (c->ectx == EGL_NO_CONTEXT) {
	snprintf(err, sizeof(err), "eglCreateContext failed (0x%x)",
		 xf_eglGetError());
	return ctx_fail(c, err);
    }
    if (!egl_surfaceless) {     /* a pbuffer stands in for a surface */
	EGLint pb[] = { EGL_WIDTH, c->width, EGL_HEIGHT, c->height, EGL_NONE };
	c->esurf = xf_eglCreatePbufferSurface(c->edpy, cfg, pb);
	if (c->esurf == EGL_NO_SURFACE)
	    return ctx_fail(c, "eglCreatePbufferSurface failed");
    }
    if (!xf_eglMakeCurrent(c->edpy, c->esurf, c->esurf, c->ectx)) {
	snprintf(err, sizeof(err), "eglMakeCurrent failed (0x%x)",
		 xf_eglGetError());
	return ctx_fail(c, err);
    }
    return 0;
}

static void ctx_cleanup_egl(ctx_t* c)
{
    if (c->edpy == EGL_NO_DISPLAY) return;
    xf_eglMakeCurrent(c->edpy, EGL_NO_SURFACE, EGL_NO_SURFACE,
		      EGL_NO_CONTEXT);
    if (c->esurf) xf_eglDestroySurface(c->edpy, c->esurf);
    if (c->ectx) xf_eglDestroyContext(c->edpy, c->ectx);
    if (c->wl_ewin) xf_wl_egl_window_destroy(c->wl_ewin);
    c->esurf = EGL_NO_SURFACE;
    c->ectx = EGL_NO_CONTEXT;
    c->wl_ewin = NULL;
    if (c->wl_sub) glp_wlsub_destroy(c->wl_sub);
    c->wl_sub = NULL;
}

static void ctx_cleanup_x(ctx_t* c)
{
    int i;
    for (i = 0; i < 4; i++) ctx_hold(c, i, NULL);
    if (c->egl) { ctx_cleanup_egl(c); return; }
    if (!c->dpy) return;
    if (c->glx) {
	xf_glXMakeCurrent(c->dpy, None, NULL);
	xf_glXDestroyContext(c->dpy, c->glx);
	c->glx = NULL;
    }
    if (c->own_window && c->win) xf_XDestroyWindow(c->dpy, c->win);
    if (c->cmap) xf_XFreeColormap(c->dpy, c->cmap);
    xf_XSync(c->dpy, False);
    xerr_register(c->dpy, 0);
    xf_XCloseDisplay(c->dpy);
    c->dpy = NULL;
}

static void handle_x_events(ctx_t* c)
{
    while (xf_XPending(c->dpy)) {
	XEvent ev;
	ErlNifEnv* E;
	xf_XNextEvent(c->dpy, &ev);
	E = enif_alloc_env();
	switch (ev.type) {
	case ConfigureNotify:
	    if (ev.xconfigure.width != c->width ||
		ev.xconfigure.height != c->height) {
		c->width = ev.xconfigure.width;
		c->height = ev.xconfigure.height;
		send_event(c, E, enif_make_tuple3(E, ATOM(resize),
						  enif_make_int(E, c->width),
						  enif_make_int(E, c->height)));
	    }
	    break;
	case Expose:
	    if (ev.xexpose.count == 0) send_event(c, E, ATOM(expose));
	    break;
	case ClientMessage:
	    if ((Atom) ev.xclient.data.l[0] == c->wm_delete)
		send_event(c, E, ATOM(close));
	    break;
	case KeyPress: {
	    KeySym ks = xf_XLookupKeysym(&ev.xkey, 0);
	    char* name = xf_XKeysymToString(ks);
	    send_event(c, E, enif_make_tuple3(E, ATOM(key),
					      enif_make_uint(E, (unsigned) ks),
					      make_cstr(E, name)));
	    break;
	}
	case ButtonPress:
	    send_event(c, E, enif_make_tuple4(E, ATOM(button),
					      enif_make_int(E, ev.xbutton.button),
					      enif_make_int(E, ev.xbutton.x),
					      enif_make_int(E, ev.xbutton.y)));
	    break;
	default:
	    break;
	}
	enif_free_env(E);
    }
}

/* until ctx_wake, or an X event for our own window */
static void ctx_wait(ctx_t* c)
{
    struct pollfd fds[2];
    fds[0].fd = c->dpy ? ConnectionNumber(c->dpy) : -1;
    fds[0].events = POLLIN;
    fds[1].fd = c->efd;
    fds[1].events = POLLIN;
    if (poll(fds, 2, -1) > 0 && (fds[1].revents & POLLIN)) {
	uint64_t v;
	if (read(c->efd, &v, sizeof(v)) < 0) { /* ignore */ }
    }
}
#endif /* GLP_X11 */

static void* ctx_main(void* arg)
{
    ctx_t* c = (ctx_t*) arg;
    int r = c->egl ? ctx_init_egl(c) : ctx_init_x(c);

    enif_mutex_lock(c->mtx);
    c->init_done = 1;
    c->init_err = r;
    enif_cond_broadcast(c->cnd);
    enif_mutex_unlock(c->mtx);
    if (r < 0) {
	ctx_cleanup_x(c);
	ctx_unref(c);
	return NULL;
    }

    for (;;) {
	batch_t* list;
	int quit, empty;

	enif_mutex_lock(c->mtx);
	list = c->head;
	c->head = NULL;
	c->tail = &c->head;
	quit = c->quit;
	enif_mutex_unlock(c->mtx);

	while (list && quit) {        /* closed: drop, do not execute */
	    batch_t* next = list->next;
	    batch_drop(list);
	    list = next;
	}
	while (list) {
	    batch_t* next = list->next;
	    uint64_t t0 = now_ns();
	    slot_t* stop = exec_batch(c, list);
	    c->exec_ns += now_ns() - t0;
	    c->n_batches++;
	    c->n_ops += list->nops;
	    if (stop) batch_drop_from(list, stop);
	    else batch_free(list);
	    list = next;
	    if (list && __atomic_load_n(&c->quit, __ATOMIC_RELAXED)) {
		quit = 1;
		while (list) {
		    next = list->next;
		    batch_drop(list);
		    list = next;
		}
	    }
	}
	if (quit) break;
	if (c->own_window) handle_x_events(c);

	enif_mutex_lock(c->mtx);
	empty = (c->head == NULL) && !c->quit;
	enif_mutex_unlock(c->mtx);
	if (empty) ctx_wait(c);
    }
    ctx_cleanup_x(c);
    enif_mutex_lock(c->mtx);
    ctx_release_waiters(c, 1);
    enif_mutex_unlock(c->mtx);
    {   /* tell the creator that the window/context is gone */
	ErlNifEnv* E = enif_alloc_env();
	send_event(c, E, ATOM(destroyed));
	enif_free_env(E);
    }
    ctx_unref(c);
    return NULL;
}

#ifndef _WIN32
static void ctx_wake(ctx_t* c)
{
    uint64_t one = 1;
    /* eventfd: the counter, a pipe: bytes; full: awake anyway */
    if (write(c->efd_w, &one, sizeof(one)) < 0) { /* awake */ }
}
#endif

static void ctx_stop(ctx_t* c)
{
    enif_mutex_lock(c->mtx);
    __atomic_store_n(&c->quit, 1, __ATOMIC_RELAXED);
    enif_mutex_unlock(c->mtx);
    ctx_wake(c);
}

static void ctx_enqueue(ctx_t* c, batch_t* b)
{
    enif_mutex_lock(c->mtx);
    if (c->quit) {
	enif_mutex_unlock(c->mtx);
	batch_drop(b);
	return;
    }
    c->swaps_queued += b->nswaps;
    *c->tail = b;
    c->tail = &b->next;
    enif_mutex_unlock(c->mtx);
    ctx_wake(c);
}

static void ctx_free(ctx_t* c)
{
    batch_t* b;
    while ((b = c->head) != NULL) {
	c->head = b->next;
	batch_drop(b);
    }
    ctx_release_waiters(c, 1);
#ifdef _WIN32
    if (c->wake) CloseHandle(c->wake);
#else
    if (c->efd_w >= 0 && c->efd_w != c->efd) close(c->efd_w);
    if (c->efd >= 0) close(c->efd);
#endif
    if (c->tag_env) enif_free_env(c->tag_env);
    enif_cond_destroy(c->cnd);
    enif_mutex_destroy(c->mtx);
    enif_free(c);
}

/* the context is shared by its handle and its (detached) GL thread,
   the last one to let go frees it; nobody ever waits for the thread */
static void ctx_unref(ctx_t* c)
{
    if (__atomic_sub_fetch(&c->refc, 1, __ATOMIC_ACQ_REL) == 0)
	ctx_free(c);
}

static void ctx_handle_dtor(ErlNifEnv* env, void* obj)
{
    ctx_handle_t* h = (ctx_handle_t*) obj;
    (void) env;
    if (h->c) {
	ctx_stop(h->c);
	ctx_unref(h->c);
    }
}

/* ------------------------------------------------------------------ */
/* streams (scheduler side)                                            */
/* ------------------------------------------------------------------ */

static void stream_reset(stream_t* s)
{
    s->cap = STREAM_INIT_SLOTS;
    s->buf = enif_alloc(s->cap * sizeof(slot_t));
    s->len = 0;
    s->env = enif_alloc_env();
    s->keeps = NULL;
    s->nkeeps = s->kcap = 0;
    s->nops = 0;
    s->nswaps = 0;
}

static void stream_dtor(ErlNifEnv* env, void* obj)
{
    stream_t* s = (stream_t*) obj;
    size_t i;
    (void) env;
    for (i = 0; i < s->nkeeps; i++) enif_release_resource(s->keeps[i]);
    if (s->keeps) enif_free(s->keeps);
    if (s->env) enif_free_env(s->env);
    if (s->buf) enif_free(s->buf);
    if (s->handle) enif_release_resource(s->handle);
}

static void data_dtor(ErlNifEnv* env, void* obj)
{
    (void) env; (void) obj;   /* memory is part of the resource */
}

static void stream_submit(stream_t* s)
{
    batch_t* b;
    if (s->len == 0) return;
    b = enif_alloc(sizeof(batch_t));
    b->next   = NULL;
    b->buf    = s->buf;
    b->len    = s->len;
    b->env    = s->env;
    b->keeps  = s->keeps;
    b->nkeeps = s->nkeeps;
    b->nops   = s->nops;
    b->nswaps = s->nswaps;
    b->owner  = s->owner;
    s->submits++;
    stream_reset(s);
    ctx_enqueue(s->ctx, b);
}

static inline void stream_ensure(stream_t* s, size_t n)
{
    if (s->len + n > s->cap) {
	size_t cap = s->cap * 2;
	while (cap < s->len + n) cap *= 2;
	s->buf = enif_realloc(s->buf, cap * sizeof(slot_t));
	s->cap = cap;
    }
}

static inline size_t stream_payload(stream_t* s, size_t n)
{
    size_t ix;
    stream_ensure(s, n);
    ix = s->len;
    s->len += n;
    return ix;
}

static void stream_keep(stream_t* s, void* res)
{
    if (s->nkeeps == s->kcap) {
	s->kcap = s->kcap ? 2*s->kcap : 8;
	s->keeps = enif_realloc(s->keeps, s->kcap * sizeof(void*));
    }
    enif_keep_resource(res);
    s->keeps[s->nkeeps++] = res;
}

/* number decoding */
#define get_num(env, t, d) fast_get_num((env), (t), (d))

static inline int dec_uint(ErlNifEnv* env, ERL_NIF_TERM t, uint64_t* v)
{
    if (t == ATOM(true)) { *v = 1; return 1; }
    if (t == ATOM(false)) { *v = 0; return 1; }
    return fast_get_uint64(env, t, v);
}

static int get_floats(ErlNifEnv* env, ERL_NIF_TERM t, float* out,
		      int max, int* n)
{
    const ERL_NIF_TERM* el;
    int ar, i;
    double d;
    ErlNifBinary bin;
    if (fast_get_tuple(env, t, &ar, &el)) {
	if (ar > max) return 0;
	for (i = 0; i < ar; i++) {
	    if (!get_num(env, el[i], &d)) return 0;
	    out[i] = (float) d;
	}
	*n = ar;
	return 1;
    }
    else if (fast_is_list(env, t)) {
	ERL_NIF_TERM h;
	i = 0;
	while (fast_get_list_cell(env, t, &h, &t)) {
	    if (i >= max || !get_num(env, h, &d)) return 0;
	    out[i++] = (float) d;
	}
	*n = i;
	return fast_is_nil(env, t);
    }
    else if (enif_inspect_binary(env, t, &bin)) {
	if ((bin.size % 4) || (bin.size / 4 > (size_t) max)) return 0;
	memcpy(out, bin.data, bin.size);
	*n = bin.size / 4;
	return 1;
    }
    return 0;
}

/* data argument: binary (p only) | data() | integer offset | null */
static int get_ptr(ErlNifEnv* env, stream_t* s, ERL_NIF_TERM t,
		   int allow_binary, void** ptr, size_t* size, void** res)
{
    data_t* d;
    ErlNifSInt64 off;
    ErlNifBinary bin;
    *res = NULL;
    if (enif_get_resource(env, t, data_rt, (void**) &d)) {
	stream_keep(s, d);
	*ptr = d->ptr;
	*size = d->size;
	*res = d;
	return 1;
    }
    if (enif_get_int64(env, t, &off)) {
	*ptr = (void*)(intptr_t) off;
	*size = 0;
	return 1;
    }
    if (t == ATOM(null) || t == ATOM(undefined)) {
	*ptr = NULL;
	*size = 0;
	return 1;
    }
    if (allow_binary && enif_is_binary(env, t)) {
	/* copy the term (refc binaries are not copied) */
	ERL_NIF_TERM t2 = enif_make_copy(s->env, t);
	if (!enif_inspect_binary(s->env, t2, &bin)) return 0;
	*ptr = bin.data;
	*size = bin.size;
	return 1;
    }
    return 0;
}

/* numeric array arguments (F float, D double, I int32, L uint32,
   Q int64): a list, a tuple, a list of tuples (flattened, as for
   glUniform3fv) or a binary of packed native values */
static size_t arr_elem_size(char kind)
{
    return (kind == 'F' || kind == 'I' || kind == 'L') ? 4 : 8;
}

static int arr_put(ErlNifEnv* env, char kind, ERL_NIF_TERM t, void* out,
		   size_t i)
{
    switch (kind) {
    case 'F': {
	double d;
	if (!get_num(env, t, &d)) return 0;
	((GLfloat*) out)[i] = (GLfloat) d;
	return 1;
    }
    case 'D': {
	double d;
	if (!get_num(env, t, &d)) return 0;
	((GLdouble*) out)[i] = d;
	return 1;
    }
    case 'I': {
	ErlNifSInt64 v;
	if (!enif_get_int64(env, t, &v)) return 0;
	((GLint*) out)[i] = (GLint) v;
	return 1;
    }
    case 'L': {
	uint64_t v;
	if (!dec_uint(env, t, &v)) return 0;
	((GLuint*) out)[i] = (GLuint) v;
	return 1;
    }
    case 'Q': {
	ErlNifSInt64 v;
	ErlNifUInt64 uv;
	if (enif_get_int64(env, t, &v)) ((int64_t*) out)[i] = v;
	else if (enif_get_uint64(env, t, &uv)) ((uint64_t*) out)[i] = uv;
	else return 0;
	return 1;
    }
    default:
	return 0;
    }
}

/* one item: a number or a tuple of numbers; out == NULL only counts */
static int arr_item(ErlNifEnv* env, char kind, ERL_NIF_TERM t, void* out,
		    size_t* n)
{
    const ERL_NIF_TERM* el;
    int ar, j;
    if (enif_get_tuple(env, t, &ar, &el)) {
	for (j = 0; j < ar; j++) {
	    if (out && !arr_put(env, kind, el[j], out, *n)) return 0;
	    (*n)++;
	}
	return 1;
    }
    if (out && !arr_put(env, kind, t, out, *n)) return 0;
    (*n)++;
    return 1;
}

static int arr_walk(ErlNifEnv* env, char kind, ERL_NIF_TERM t, void* out,
		    size_t* n)
{
    ERL_NIF_TERM h;
    *n = 0;
    if (enif_is_tuple(env, t))
	return arr_item(env, kind, t, out, n);
    if (!enif_is_list(env, t))
	return 0;
    while (enif_get_list_cell(env, t, &h, &t))
	if (!arr_item(env, kind, h, out, n)) return 0;
    return 1;
}

/* append one command; returns 0, -2 (notsup) or failing arg index (1..) */
static int emit(ErlNifEnv* env, stream_t* s, int op, const ERL_NIF_TERM* argv)
{
    opinfo_t* oi = &ops[op];
    int n = oi->nargs;
    size_t start;
    int i;

    if (*oi->fp == NULL) return -2;
    if (s->len >= STREAM_SUBMIT_SLOTS) stream_submit(s);
    start = s->len;
    stream_ensure(s, 1 + n);
    s->len += 1 + n;
#define ARG(k) s->buf[start+1+(k)]
    for (i = 0; i < n; i++) {
	ERL_NIF_TERM t = argv[i];
	switch (oi->sig[i]) {
	case 'f': {
	    double d;
	    if (!get_num(env, t, &d)) goto bad;
	    ARG(i).f = (float) d;
	    break;
	}
	case 'd': {
	    double d;
	    if (!get_num(env, t, &d)) goto bad;
	    ARG(i).d = d;
	    break;
	}
	case 'i':
	    if (!fast_get_int64(env, t, &ARG(i).i)) goto bad;
	    break;
	case 'u':
	    if (!dec_uint(env, t, &ARG(i).u)) goto bad;
	    break;
	case 'M':
	case 'v': {
	    float f[16];
	    int k;
	    size_t pay;
	    if (!get_floats(env, t, f, 16, &k)) goto bad;
	    if ((oi->sig[i] == 'M') ? (k != 16) : (k < 1)) goto bad;
	    pay = stream_payload(s, (k + 1) / 2);
	    memcpy(&s->buf[pay], f, k * sizeof(float));
	    ARG(i).v.off = (uint32_t)(pay - (start + 1));
	    ARG(i).v.len = k;
	    break;
	}
	case 'F':
	case 'D':
	case 'I':
	case 'Q':
	case 'L': {
	    char kind = oi->sig[i];
	    size_t es = arr_elem_size(kind);
	    size_t cnt, m;
	    size_t pay;
	    ErlNifBinary bin;
	    if (enif_is_binary(env, t)) {
		if (!enif_inspect_binary(env, t, &bin) || (bin.size % es))
		    goto bad;
		cnt = bin.size / es;
		pay = stream_payload(s, (bin.size + 7) / 8);
		memcpy(&s->buf[pay], bin.data, bin.size);
	    }
	    else {
		if (!arr_walk(env, kind, t, NULL, &cnt)) goto bad;
		pay = stream_payload(s, (cnt * es + 7) / 8);
		if (!arr_walk(env, kind, t, &s->buf[pay], &m)) goto bad;
	    }
	    ARG(i).v.off = (uint32_t)(pay - (start + 1));
	    ARG(i).v.len = (uint32_t) cnt;
	    break;
	}
	case 's': {          /* string: iodata, passed NUL terminated */
	    ErlNifBinary bin;
	    size_t pay;
	    char* p;
	    if (!enif_inspect_iolist_as_binary(env, t, &bin)) goto bad;
	    pay = stream_payload(s, (bin.size + 1 + 7) / 8);
	    p = (char*) &s->buf[pay];
	    memcpy(p, bin.data, bin.size);
	    p[bin.size] = '\0';
	    ARG(i).v.off = (uint32_t)(pay - (start + 1));
	    ARG(i).v.len = (uint32_t) bin.size;
	    break;
	}
	case 'S': {          /* list of strings (glShaderSource) */
	    unsigned n, j = 0;
	    size_t total = 0, pay, off = 0;
	    ErlNifBinary* bins;
	    ERL_NIF_TERM h, l = t;
	    char* chars;
	    if (!enif_get_list_length(env, t, &n)) goto bad;
	    bins = enif_alloc((n ? n : 1) * sizeof(ErlNifBinary));
	    while (enif_get_list_cell(env, l, &h, &l)) {
		if (!enif_inspect_iolist_as_binary(env, h, &bins[j])) {
		    enif_free(bins);
		    goto bad;
		}
		total += bins[j++].size + 1;
	    }
	    pay = stream_payload(s, n + (total + 7) / 8);
	    chars = (char*) &s->buf[pay + n];
	    for (j = 0; j < n; j++) {
		s->buf[pay + j].u = off;
		memcpy(chars + off, bins[j].data, bins[j].size);
		off += bins[j].size;
		chars[off++] = '\0';
	    }
	    enif_free(bins);
	    ARG(i).v.off = (uint32_t)(pay - (start + 1));
	    ARG(i).v.len = n;
	    break;
	}
	case 'p':
	case 'P': {
	    void* ptr; size_t sz; void* res;
	    size_t pay;
	    if (!get_ptr(env, s, t, oi->sig[i] == 'p', &ptr, &sz, &res))
		goto bad;
	    pay = stream_payload(s, 3);
	    s->buf[pay].p = ptr;
	    s->buf[pay+1].u = sz;
	    s->buf[pay+2].p = res;
	    ARG(i).v.off = (uint32_t)(pay - (start + 1));
	    ARG(i).v.len = 0;
	    break;
	}
	case 'R':
	    if (!enif_is_ref(env, t)) goto bad;
	    ARG(i).t = enif_make_copy(s->env, t);
	    break;
	default:
	    goto bad;
	}
    }
#undef ARG
    s->buf[start].h.op = op;
    s->buf[start].h.n = (uint32_t)(s->len - start);
    s->nops++;
    return 0;
bad:
    s->len = start;
    return i + 1;
}

static ERL_NIF_TERM raise2(ErlNifEnv* env, ERL_NIF_TERM a, ERL_NIF_TERM b)
{
    return enif_raise_exception(env, enif_make_tuple2(env, a, b));
}

/* stream argument check: 0 ok, else exception term in *err */
static int get_stream_x(ErlNifEnv* env, ERL_NIF_TERM t, stream_t** sp,
			ERL_NIF_TERM* err, int allow_closed)
{
    stream_t* s;
    ErlNifPid self;
    if (!enif_get_resource(env, t, stream_rt, (void**) &s)) {
	*err = (t == ATOM(undefined)) ?
	    enif_raise_exception(env, ATOM(no_context)) :
	    enif_make_badarg(env);
	return 0;
    }
    if (!enif_self(env, &self) || enif_compare_pids(&self, &s->owner) != 0) {
	*err = enif_raise_exception(env, ATOM(not_owner));
	return 0;
    }
    if (!allow_closed && __atomic_load_n(&s->ctx->quit, __ATOMIC_RELAXED)) {
	*err = enif_raise_exception(env, ATOM(closed));
	return 0;
    }
    *sp = s;
    return 1;
}

#define get_stream(env, t, sp, err) get_stream_x((env), (t), (sp), (err), 0)

/* reserve header + n argument slots, returns the argument slots */
static inline slot_t* stream_op(stream_t* s, int op, int n)
{
    slot_t* h;
    if (*ops[op].fp == NULL) return NULL;
    if (s->len >= STREAM_SUBMIT_SLOTS) stream_submit(s);
    stream_ensure(s, 1 + n);
    h = &s->buf[s->len];
    h->h.op = op;
    h->h.n = 1 + n;
    return h + 1;
}

static inline void stream_commit(stream_t* s, int n)
{
    s->len += 1 + n;
    s->nops++;
}

/* specialized encoders, enc_<op>() and enc_tab[] */
#include "glp_enc.i"

static ERL_NIF_TERM enc_error(ErlNifEnv* env, int op, int r)
{
    if (r == -2) return raise2(env, ATOM(notsup), ops[op].atom);
    return enif_make_badarg(env);
}

#define OP(nm,sg,f,code)						\
    static ERL_NIF_TERM nif_##nm(ErlNifEnv* env, int argc,		\
				 const ERL_NIF_TERM argv[])		\
    {									\
	stream_t* s; ERL_NIF_TERM err; int r;				\
	(void) argc;							\
	if (!get_stream(env, argv[0], &s, &err)) return err;		\
	if ((r = enc_##nm(env, s, argv + 1)) != 0)			\
	    return enc_error(env, OP_##nm, r);				\
	if (OP_##nm == OP_swapBuffers) s->nswaps++;			\
	if (ops[OP_##nm].submit) stream_submit(s);			\
	return ATOM(ok);						\
    }
#include "glp_ops.h"
#undef OP

/* exec(Stream, DeepList)
 *
 * Iterative walk with an explicit stack of list tails.  When the time
 * slice is used up the remaining work is itself a deep list
 * [CurrentTail, ParentTail, ..., RootTail] and exec is rescheduled
 * with it, so huge lists never block a scheduler.  On error the
 * commands appended by this slice are rolled back (unless the stream
 * was auto submitted meanwhile).
 */
#define EXEC_MAX_DEPTH 64
#define EXEC_CHUNK     256     /* commands between timeslice checks */

static ERL_NIF_TERM nif_exec_cont(ErlNifEnv* env, int argc,
				  const ERL_NIF_TERM argv[]);

static ERL_NIF_TERM exec_run(ErlNifEnv* env, ERL_NIF_TERM sterm, stream_t* s,
			     ERL_NIF_TERM cur, ERL_NIF_TERM* stack, int d)
{
    ERL_NIF_TERM h, bad = ATOM(undefined);
    int k = 0, reason = 0;
    long idx = 0;
    size_t len0 = s->len;
    uint64_t nops0 = s->nops, nswaps0 = s->nswaps, submits0 = s->submits;

    for (;;) {
	const ERL_NIF_TERM* el;
	int ar, op, r;

	if (!fast_get_list_cell(env, cur, &h, &cur)) {
	    if (!fast_is_nil(env, cur)) { bad = cur; goto error; }
	    if (d == 0) break;
	    cur = stack[--d];
	    continue;
	}
	if (fast_is_list(env, h)) {
	    if (d == EXEC_MAX_DEPTH) { bad = h; goto error; }
	    stack[d++] = cur;
	    cur = h;
	    continue;
	}
	idx++;
	bad = h;
	if (enif_is_atom(env, h)) {
	    op = op_lookup(h);
	    if (op < 0 || ops[op].nargs != 0) goto error;
	    el = NULL;
	}
	else {
	    if (!fast_get_tuple(env, h, &ar, &el) || ar < 1) goto error;
	    op = op_lookup(el[0]);
	    if (op < 0 || ops[op].sync || ops[op].nargs != ar - 1) goto error;
	    el++;
	}
	if ((r = enc_tab[op](env, s, el)) != 0) { reason = r; goto error; }
	if (op == OP_swapBuffers) s->nswaps++;

	if (++k == EXEC_CHUNK) {
	    k = 0;
	    if (enif_consume_timeslice(env, 1)) {
		/* continuation: [Cur, Parent, ..., Root] (flat, not nested) */
		ERL_NIF_TERM cont = enif_make_list(env, 0);
		ERL_NIF_TERM nargv[2];
		int i;
		for (i = 0; i < d; i++)
		    cont = enif_make_list_cell(env, stack[i], cont);
		cont = enif_make_list_cell(env, cur, cont);
		nargv[0] = sterm;
		nargv[1] = cont;
		return enif_schedule_nif(env, "exec_", 0, nif_exec_cont, 2, nargv);
	    }
	}
    }
    return ATOM(ok);

error:
    if (s->submits == submits0) {
	s->len = len0;
	s->nops = nops0;
	s->nswaps = nswaps0;
    }
    if (reason == -2)
	return raise2(env, ATOM(notsup), bad);
    return enif_raise_exception(env,
	enif_make_tuple3(env, ATOM(badarg), enif_make_long(env, idx), bad));
}

static ERL_NIF_TERM nif_exec(ErlNifEnv* env, int argc, const ERL_NIF_TERM argv[])
{
    stream_t* s;
    ERL_NIF_TERM err;
    ERL_NIF_TERM stack[EXEC_MAX_DEPTH];
    (void) argc;
    if (!get_stream(env, argv[0], &s, &err))
	return err;
    return exec_run(env, argv[0], s, argv[1], stack, 0);
}

/* resume: argv[1] = [Cur, Parent, ..., Root] */
static ERL_NIF_TERM nif_exec_cont(ErlNifEnv* env, int argc,
				  const ERL_NIF_TERM argv[])
{
    stream_t* s;
    ERL_NIF_TERM err, h, t = argv[1];
    ERL_NIF_TERM tmp[EXEC_MAX_DEPTH + 1];
    ERL_NIF_TERM stack[EXEC_MAX_DEPTH];
    int n = 0, i;
    (void) argc;
    if (!get_stream(env, argv[0], &s, &err))
	return err;
    while (n <= EXEC_MAX_DEPTH && enif_get_list_cell(env, t, &h, &t))
	tmp[n++] = h;
    for (i = 0; i < n - 1; i++)
	stack[i] = tmp[n - 1 - i];
    return exec_run(env, argv[0], s, tmp[0], stack, n - 1);
}

/* submit(Stream): a closed context silently drops the commands */
static ERL_NIF_TERM nif_submit(ErlNifEnv* env, int argc, const ERL_NIF_TERM argv[])
{
    stream_t* s;
    ERL_NIF_TERM err;
    (void) argc;
    if (!get_stream_x(env, argv[0], &s, &err, 1))
	return err;
    stream_submit(s);
    return ATOM(ok);
}

/* frame_fence(Stream, Max, Ref) -> ok | wait
 * ok when less than Max swaps are queued but not yet done, otherwise
 * {glp_frame, Ref} is sent when enough swaps have completed. */
static ERL_NIF_TERM nif_frame_fence(ErlNifEnv* env, int argc, const ERL_NIF_TERM argv[])
{
    stream_t* s;
    ctx_t* c;
    ERL_NIF_TERM err;
    unsigned max;
    waiter_t* w;
    (void) argc;
    if (!get_stream_x(env, argv[0], &s, &err, 1))
	return err;
    if (!enif_get_uint(env, argv[1], &max) || max < 1 || !enif_is_ref(env, argv[2]))
	return enif_make_badarg(env);
    c = s->ctx;
    stream_submit(s);
    enif_mutex_lock(c->mtx);
    if (c->quit || c->swaps_queued - c->swaps_done < max) {
	enif_mutex_unlock(c->mtx);
	return ATOM(ok);
    }
    w = enif_alloc(sizeof(waiter_t));
    w->pid = s->owner;
    w->env = enif_alloc_env();
    w->ref = enif_make_copy(w->env, argv[2]);
    w->target = c->swaps_queued - max + 1;
    w->next = c->waiters;
    c->waiters = w;
    enif_mutex_unlock(c->mtx);
    return ATOM(wait);
}

static int get_ctx(ErlNifEnv* env, ERL_NIF_TERM t, ctx_handle_t** hp)
{
    return enif_get_resource(env, t, ctx_rt, (void**) hp);
}

static ERL_NIF_TERM nif_stream_new(ErlNifEnv* env, int argc, const ERL_NIF_TERM argv[])
{
    ctx_handle_t* h;
    stream_t* s;
    ERL_NIF_TERM r;
    (void) argc;
    if (!get_ctx(env, argv[0], &h))
	return enif_make_badarg(env);
    if (__atomic_load_n(&h->c->quit, __ATOMIC_RELAXED))
	return enif_raise_exception(env, ATOM(closed));
    s = enif_alloc_resource(stream_rt, sizeof(stream_t));
    memset(s, 0, sizeof(*s));
    enif_keep_resource(h);
    s->handle = h;
    s->ctx = h->c;
    enif_self(env, &s->owner);
    stream_reset(s);
    r = enif_make_resource(env, s);
    enif_release_resource(s);
    return r;
}

/* ------------------------------------------------------------------ */
/* contexts                                                            */
/* ------------------------------------------------------------------ */

static int map_int(ErlNifEnv* env, ERL_NIF_TERM m, ERL_NIF_TERM k, int* v)
{
    ERL_NIF_TERM t;
    return enif_get_map_value(env, m, k, &t) && enif_get_int(env, t, v);
}

static void map_str(ErlNifEnv* env, ERL_NIF_TERM m, ERL_NIF_TERM k,
		    char* buf, size_t sz)
{
    ERL_NIF_TERM t;
    ErlNifBinary bin;
    if (enif_get_map_value(env, m, k, &t) && enif_inspect_binary(env, t, &bin)) {
	size_t n = bin.size < sz - 1 ? bin.size : sz - 1;
	memcpy(buf, bin.data, n);
	buf[n] = '\0';
    }
}

#ifndef _WIN32
static int start_thread(ctx_t* c)
{
    pthread_t tid;
    pthread_attr_t attr;
    int r;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
#ifdef __APPLE__
    r = pthread_create(&tid, &attr, cgl_thread, c);   /* names itself */
#else
    r = pthread_create(&tid, &attr, ctx_main, c);
#endif
    pthread_attr_destroy(&attr);
#ifndef __APPLE__
    if (r == 0) pthread_setname_np(tid, "glp_ctx");
#endif
    return r;
}
#endif

/* create_context_(#{window, width, height, title, debug, tag,
                     swap_interval, display}) */
static ERL_NIF_TERM nif_create_context(ErlNifEnv* env, int argc,
				       const ERL_NIF_TERM argv[])
{
    ctx_t* c;
    ctx_handle_t* h;
    ERL_NIF_TERM m = argv[0], t, r;
    ErlNifUInt64 win;
    int err, bad = 0;
    const char* why = NULL;
    (void) argc;

    if (!enif_is_map(env, m))
	return enif_make_badarg(env);
    if (!gl_handle)
	return enif_make_tuple2(env, ATOM(error),
				enif_make_tuple2(env, ATOM(notsup),
						 make_cstr(env, dl_error)));
    c = enif_alloc(sizeof(ctx_t));
    memset(c, 0, sizeof(*c));
    c->refc = 1;                /* the handle */
    c->mtx = enif_mutex_create("glp_ctx");
    c->cnd = enif_cond_create("glp_ctx");
    c->tail = &c->head;
#ifdef _WIN32
    c->wake = CreateEventA(NULL, FALSE, FALSE, NULL);    /* auto reset */
#elif defined(__APPLE__)
    c->efd = c->efd_w = -1;
    {
	int fds[2], i;
	if (pipe(fds) == 0) {
	    for (i = 0; i < 2; i++) {
		fcntl(fds[i], F_SETFD, FD_CLOEXEC);
		fcntl(fds[i], F_SETFL, O_NONBLOCK);
	    }
	    c->efd = fds[0];
	    c->efd_w = fds[1];
	}
    }
#else
    c->efd = c->efd_w = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
#endif
    c->width = 640;
    c->height = 480;
    c->swap_interval = -1;
    c->scale = 1;
    c->tag_env = enif_alloc_env();
    c->tag = ATOM(glp);
    enif_self(env, &c->owner);

    h = enif_alloc_resource(ctx_rt, sizeof(ctx_handle_t));
    h->c = c;

    if (enif_get_map_value(env, m, ATOM(window), &t) &&
	enif_get_uint64(env, t, &win))
	c->foreign = win;
    map_int(env, m, ATOM(width), &c->width);
    map_int(env, m, ATOM(height), &c->height);
    map_int(env, m, ATOM(swap_interval), &c->swap_interval);
    map_str(env, m, ATOM(title), c->title, sizeof(c->title));
    map_str(env, m, ATOM(display), c->display_name, sizeof(c->display_name));
    if (enif_get_map_value(env, m, ATOM(debug), &t))
	c->debug = (t == ATOM(true));
    if (enif_get_map_value(env, m, ATOM(visible), &t))
	c->hidden = (t == ATOM(false));
    if (enif_get_map_value(env, m, ATOM(tag), &t))
	c->tag = enif_make_copy(c->tag_env, t);
    if (enif_get_map_value(env, m, ATOM(wayland), &t)) {
	const ERL_NIF_TERM* tv;
	int ar;
	ErlNifUInt64 d, sf;
	if (enif_get_tuple(env, t, &ar, &tv) && ar == 2 &&
	    enif_get_uint64(env, tv[0], &d) && enif_get_uint64(env, tv[1], &sf)
	    && d && sf) {
	    c->wl_display = (void*) (uintptr_t) d;
	    c->wl_surface = (void*) (uintptr_t) sf;
	}
	else
	    bad = 1;
    }
    /* {Display, ParentSurface, X, Y, Scale}: a subsurface of our own */
    if (enif_get_map_value(env, m, ATOM(wayland_sub), &t)) {
	const ERL_NIF_TERM* tv;
	int ar;
	ErlNifUInt64 d, sf;
	if (enif_get_tuple(env, t, &ar, &tv) && ar == 5 &&
	    enif_get_uint64(env, tv[0], &d) && enif_get_uint64(env, tv[1], &sf)
	    && d && sf && enif_get_int(env, tv[2], &c->sub_x) &&
	    enif_get_int(env, tv[3], &c->sub_y) &&
	    enif_get_int(env, tv[4], &c->scale) && c->scale >= 1) {
	    c->wl_display = (void*) (uintptr_t) d;
	    c->wl_parent = (void*) (uintptr_t) sf;
	    c->wl_surface = c->wl_parent;   /* replaced by our own at init */
	}
	else
	    bad = 1;
    }
    if (enif_get_map_value(env, m, ATOM(platform), &t)) {
	if (t == ATOM(egl)) c->platform = PLATFORM_EGL;
	else if (t == ATOM(glx)) c->platform = PLATFORM_GLX;
	else if (t != ATOM(auto)) bad = 1;
    }
#ifdef _WIN32
    /* WGL only: a window of our own (hidden or not) or someone's HWND */
    c->egl = 0;
    if (!bad && (c->wl_surface || c->platform == PLATFORM_EGL ||
		 c->platform == PLATFORM_GLX))
	why = "Windows: WGL only (no egl, glx or wayland)";
#elif defined(__APPLE__)
    /* CGL only: a hidden context (no window system, no main thread),
       an own window or someone's NSView/NSWindow (wx, epx); windows and
       views are made by the main thread, which must run a Cocoa run
       loop (as it does when wx or epx has it) */
    c->egl = 0;
    if (enif_get_map_value(env, m, ATOM(profile), &t)) {
	if (t == ATOM(core)) c->profile = 1;
	else if (t != ATOM(legacy)) bad = 1;
    }
    if (!bad && (c->wl_surface || c->platform == PLATFORM_EGL ||
		 c->platform == PLATFORM_GLX))
	why = "macOS: CGL only (no egl, glx or wayland)";
#else
    /* auto: EGL for a wayland surface and for hidden contexts (no window
       system needed), else GLX */
    c->egl = (c->platform == PLATFORM_EGL) || (c->wl_surface != NULL) ||
	(c->platform == PLATFORM_AUTO && c->hidden && !c->foreign &&
	 egl_handle);
    if (!bad && c->wl_surface && (c->foreign || c->platform == PLATFORM_GLX))
	bad = 1;
    else if (!bad && c->egl &&
	     (!egl_handle || (c->wl_surface && !wlegl_handle) ||
	      (!c->wl_surface && (c->foreign || !c->hidden)))) {
	why = !egl_handle ? (egl_error[0] ? egl_error : "libEGL not loaded")
	    : (c->wl_surface ? "libwayland-egl not loaded"
	       : "egl: a wayland window or a hidden context (visible => false)");
    }
    else if (!bad && !c->egl && (!x11_handle || !glx_ok))
	why = x11_handle ? "libGL has no GLX" : dl_error;
#endif
    if (bad || why) {
	c->quit = 1;
	enif_release_resource(h);
	if (bad) return enif_make_badarg(env);
	return enif_make_tuple2(env, ATOM(error),
				enif_make_tuple2(env, ATOM(notsup),
						 make_cstr(env, why)));
    }

    c->refc++;                  /* the thread */
#ifdef _WIN32
    if (!c->wake || start_thread(c) != 0) {
#else
    if (c->efd < 0 || start_thread(c) != 0) {
#endif
	c->refc--;
	c->quit = 1;
	enif_release_resource(h);
	return enif_make_tuple2(env, ATOM(error),
				make_cstr(env, "cannot create thread"));
    }

    enif_mutex_lock(c->mtx);
    while (!c->init_done)
	enif_cond_wait(c->cnd, c->mtx);
    err = c->init_err;
    enif_mutex_unlock(c->mtx);

    if (err < 0) {
	c->quit = 1;
	r = enif_make_tuple2(env, ATOM(error), make_cstr(env, c->errbuf));
	enif_release_resource(h);
	return r;
    }
    r = enif_make_resource(env, h);
    enif_release_resource(h);
    return enif_make_tuple2(env, ATOM(ok), r);
}

static ERL_NIF_TERM nif_close(ErlNifEnv* env, int argc, const ERL_NIF_TERM argv[])
{
    ctx_handle_t* h;
    (void) argc;
    if (!get_ctx(env, argv[0], &h))
	return enif_make_badarg(env);
    ctx_stop(h->c);
    return ATOM(ok);
}

/* ------------------------------------------------------------------ */
/* data() resources                                                    */
/* ------------------------------------------------------------------ */

static data_t* data_alloc(size_t size)
{
    data_t* d = enif_alloc_resource(data_rt, sizeof(data_t) + size + 15);
    d->size = size;
    d->ptr = (uint8_t*)(((uintptr_t)(d + 1) + 15) & ~(uintptr_t)15);
    return d;
}

static ERL_NIF_TERM data_term(ErlNifEnv* env, data_t* d)
{
    ERL_NIF_TERM r = enif_make_resource(env, d);
    enif_release_resource(d);
    return r;
}

/* data(Binary) */
static ERL_NIF_TERM nif_data1(ErlNifEnv* env, int argc, const ERL_NIF_TERM argv[])
{
    ErlNifBinary bin;
    data_t* d;
    (void) argc;
    if (!enif_inspect_iolist_as_binary(env, argv[0], &bin))
	return enif_make_badarg(env);
    d = data_alloc(bin.size);
    memcpy(d->ptr, bin.data, bin.size);
    return data_term(env, d);
}

typedef enum { T_FLOAT, T_DOUBLE, T_BYTE, T_UBYTE, T_SHORT, T_USHORT,
	       T_INT, T_UINT } ptype_t;

static int ptype_size(ptype_t t)
{
    switch (t) {
    case T_DOUBLE: return 8;
    case T_FLOAT: case T_INT: case T_UINT: return 4;
    case T_SHORT: case T_USHORT: return 2;
    default: return 1;
    }
}

/* count numbers in nested lists/tuples */
static int count_nums(ErlNifEnv* env, ERL_NIF_TERM t, size_t* n)
{
    const ERL_NIF_TERM* el;
    int ar, i;
    ERL_NIF_TERM h;
    if (enif_is_number(env, t)) { (*n)++; return 1; }
    if (enif_get_tuple(env, t, &ar, &el)) {
	for (i = 0; i < ar; i++)
	    if (!count_nums(env, el[i], n)) return 0;
	return 1;
    }
    if (enif_is_list(env, t)) {
	while (enif_get_list_cell(env, t, &h, &t))
	    if (!count_nums(env, h, n)) return 0;
	return 1;
    }
    return 0;
}

static void pack_nums(ErlNifEnv* env, ERL_NIF_TERM t, ptype_t ty,
		      uint8_t** p)
{
    const ERL_NIF_TERM* el;
    int ar, i;
    ERL_NIF_TERM h;
    if (enif_is_number(env, t)) {
	double d = 0.0;
	get_num(env, t, &d);
	switch (ty) {
	case T_FLOAT:  *(float*)*p = (float) d; break;
	case T_DOUBLE: *(double*)*p = d; break;
	case T_BYTE:   *(int8_t*)*p = (int8_t) d; break;
	case T_UBYTE:  *(uint8_t*)*p = (uint8_t) d; break;
	case T_SHORT:  *(int16_t*)*p = (int16_t) d; break;
	case T_USHORT: *(uint16_t*)*p = (uint16_t) d; break;
	case T_INT:    *(int32_t*)*p = (int32_t) d; break;
	case T_UINT:   *(uint32_t*)*p = (uint32_t) d; break;
	}
	*p += ptype_size(ty);
	return;
    }
    if (enif_get_tuple(env, t, &ar, &el)) {
	for (i = 0; i < ar; i++) pack_nums(env, el[i], ty, p);
	return;
    }
    while (enif_get_list_cell(env, t, &h, &t))
	pack_nums(env, h, ty, p);
}

/* data(Type, DeepListOfNumbersOrTuples) */
static ERL_NIF_TERM nif_data2(ErlNifEnv* env, int argc, const ERL_NIF_TERM argv[])
{
    ptype_t ty;
    size_t n = 0;
    data_t* d;
    uint8_t* p;
    ERL_NIF_TERM a = argv[0];
    (void) argc;
    if (a == ATOM(float)) ty = T_FLOAT;
    else if (a == ATOM(double)) ty = T_DOUBLE;
    else if (a == ATOM(byte)) ty = T_BYTE;
    else if (a == ATOM(ubyte)) ty = T_UBYTE;
    else if (a == ATOM(short)) ty = T_SHORT;
    else if (a == ATOM(ushort)) ty = T_USHORT;
    else if (a == ATOM(int)) ty = T_INT;
    else if (a == ATOM(uint)) ty = T_UINT;
    else return enif_make_badarg(env);
    if (!count_nums(env, argv[1], &n))
	return enif_make_badarg(env);
    d = data_alloc(n * ptype_size(ty));
    p = d->ptr;
    pack_nums(env, argv[1], ty, &p);
    return data_term(env, d);
}

static ERL_NIF_TERM nif_data_size(ErlNifEnv* env, int argc, const ERL_NIF_TERM argv[])
{
    data_t* d;
    (void) argc;
    if (!enif_get_resource(env, argv[0], data_rt, (void**) &d))
	return enif_make_badarg(env);
    return enif_make_uint64(env, d->size);
}

/* zero copy binary view, keeps the data alive */
static ERL_NIF_TERM nif_data_to_binary(ErlNifEnv* env, int argc, const ERL_NIF_TERM argv[])
{
    data_t* d;
    (void) argc;
    if (!enif_get_resource(env, argv[0], data_rt, (void**) &d))
	return enif_make_badarg(env);
    return enif_make_resource_binary(env, d, d->ptr, d->size);
}

/* micro benchmark helpers */
static ERL_NIF_TERM nif_bench_nop(ErlNifEnv* env, int argc, const ERL_NIF_TERM argv[])
{
    return ATOM(ok);
}

static ERL_NIF_TERM nif_bench_stream(ErlNifEnv* env, int argc, const ERL_NIF_TERM argv[])
{
    stream_t* s;
    ERL_NIF_TERM err;
    if (!get_stream(env, argv[0], &s, &err)) return err;
    return ATOM(ok);
}

static ERL_NIF_TERM nif_bench_res(ErlNifEnv* env, int argc, const ERL_NIF_TERM argv[])
{
    stream_t* s;
    if (!enif_get_resource(env, argv[0], stream_rt, (void**) &s))
	return enif_make_badarg(env);
    return ATOM(ok);
}

static ERL_NIF_TERM nif_bench_self(ErlNifEnv* env, int argc, const ERL_NIF_TERM argv[])
{
    ErlNifPid self;
    enif_self(env, &self);
    return ATOM(ok);
}

static ERL_NIF_TERM nif_bench_dbl(ErlNifEnv* env, int argc, const ERL_NIF_TERM argv[])
{
    double d;
    if (!enif_get_double(env, argv[1], &d)) return enif_make_badarg(env);
    if (!enif_get_double(env, argv[2], &d)) return enif_make_badarg(env);
    if (!enif_get_double(env, argv[3], &d)) return enif_make_badarg(env);
    return ATOM(ok);
}

/* native_window_(GtkWidgetPointer) ->
     {x11, Xid, W, H} | {wayland, Display, Surface, X, Y, W, H, Scale}
   | {error, Reason} */
static ERL_NIF_TERM nif_native_window(ErlNifEnv* env, int argc,
                                      const ERL_NIF_TERM argv[])
{
    ErlNifUInt64 w;
#ifdef _WIN32
    RECT r;
    (void) argc;
    /* wxMSW: getHandle is the HWND itself */
    if (!enif_get_uint64(env, argv[0], &w)) return enif_make_badarg(env);
    if (!IsWindow((HWND) (uintptr_t) w) ||
	!GetClientRect((HWND) (uintptr_t) w, &r))
	return enif_make_tuple2(env, ATOM(error), make_cstr(env, "bad window"));
    return enif_make_tuple4(env, enif_make_atom(env, "win32"),
			    enif_make_uint64(env, w),
			    enif_make_int(env, r.right),
			    enif_make_int(env, r.bottom));
#elif defined(__APPLE__)
    int vw, vh;
    char err[128];
    (void) argc;
    /* wxOSX: getHandle is the window's NSView */
    if (!enif_get_uint64(env, argv[0], &w)) return enif_make_badarg(env);
    if (glp_mac_view_size((void*) (uintptr_t) w, &vw, &vh,
			  err, sizeof(err)) < 0)
	return enif_make_tuple2(env, ATOM(error), make_cstr(env, err));
    return enif_make_tuple4(env, ATOM(cocoa), enif_make_uint64(env, w),
			    enif_make_int(env, vw), enif_make_int(env, vh));
#else
    glp_native_t n;
    char err[128];
    (void) argc;
    if (!enif_get_uint64(env, argv[0], &w)) return enif_make_badarg(env);
    if (glp_native_gtk((void*) (uintptr_t) w, &n, err, sizeof(err)) < 0)
        return enif_make_tuple2(env, ATOM(error), make_cstr(env, err));
    if (n.kind == GLP_NATIVE_X11)
        return enif_make_tuple4(env, ATOM(x11), enif_make_uint64(env, n.xid),
                                enif_make_int(env, n.width),
                                enif_make_int(env, n.height));
    {
        ERL_NIF_TERM t[8];
        t[0] = ATOM(wayland);
        t[1] = enif_make_uint64(env, (uintptr_t) n.wl_display);
        t[2] = enif_make_uint64(env, (uintptr_t) n.wl_surface);
        t[3] = enif_make_int(env, n.x);
        t[4] = enif_make_int(env, n.y);
        t[5] = enif_make_int(env, n.width);
        t[6] = enif_make_int(env, n.height);
        t[7] = enif_make_int(env, n.scale);
        return enif_make_tuple_from_array(env, t, 8);
    }
#endif
}

static ERL_NIF_TERM nif_info(ErlNifEnv* env, int argc, const ERL_NIF_TERM argv[])
{
    ERL_NIF_TERM missing = enif_make_list(env, 0);
    ERL_NIF_TERM keys[7], vals[7], m;
    int i;
    (void) argc; (void) argv;
    for (i = 0; gl_tab[i].name; i++)
	if (*gl_tab[i].fp == NULL)
	    missing = enif_make_list_cell(env,
					  enif_make_atom(env, gl_tab[i].name),
					  missing);
    keys[0] = ATOM(gl);      vals[0] = gl_handle ? ATOM(true) : ATOM(false);
    keys[1] = ATOM(x11);     vals[1] = x11_handle ? ATOM(true) : ATOM(false);
    keys[2] = ATOM(missing); vals[2] = missing;
    keys[3] = ATOM(error);   vals[3] = make_cstr(env, dl_error);
    keys[4] = enif_make_atom(env, "fast_terms");
    vals[4] = fast_ok ? ATOM(true) : ATOM(false);
    keys[5] = ATOM(egl);     vals[5] = egl_handle ? ATOM(true) : ATOM(false);
    keys[6] = ATOM(glx);     vals[6] = glx_ok ? ATOM(true) : ATOM(false);
    enif_make_map_from_arrays(env, keys, vals, 7, &m);
    return m;
}

/* ------------------------------------------------------------------ */
/* load                                                                */
/* ------------------------------------------------------------------ */

#ifdef GLP_X11
static void* dl_open_first(const char** names)
{
    void* h;
    for (; *names; names++)
	if ((h = dlopen(*names, RTLD_NOW | RTLD_LOCAL)) != NULL)
	    return h;
    snprintf(dl_error, sizeof(dl_error), "%s", dlerror());
    return NULL;
}

static void load_libs(void)
{
    static const char* x11_names[] = { "libX11.so.6", "libX11.so", NULL };
    static const char* gl_names[]  = { "libGL.so.1", "libGL.so", NULL };
    int i;

    if ((x11_handle = dl_open_first(x11_names)) != NULL) {
	for (i = 0; x11_tab[i].name; i++)
	    *x11_tab[i].fp = dlsym(x11_handle, x11_tab[i].name);
	for (i = 0; x11_tab[i].name; i++)
	    if (*x11_tab[i].fp == NULL) {
		snprintf(dl_error, sizeof(dl_error), "missing %s",
			 x11_tab[i].name);
		dlclose(x11_handle);
		x11_handle = NULL;
		break;
	    }
    }
    static const char* egl_names[] = { "libEGL.so.1", "libEGL.so", NULL };

    /* libEGL is optional; with libglvnd the GL entry points of libGL
       dispatch to the current context whether GLX or EGL made it */
    if ((egl_handle = dlopen(egl_names[0], RTLD_NOW | RTLD_LOCAL)) == NULL &&
	(egl_handle = dlopen(egl_names[1], RTLD_NOW | RTLD_LOCAL)) == NULL)
	snprintf(egl_error, sizeof(egl_error), "%s", dlerror());
    else {
	for (i = 0; egl_tab[i].name; i++)
	    *egl_tab[i].fp = dlsym(egl_handle, egl_tab[i].name);
	for (i = 0; egl_tab[i].name; i++)
	    if (*egl_tab[i].fp == NULL) {
		snprintf(egl_error, sizeof(egl_error), "missing %s",
			 egl_tab[i].name);
		dlclose(egl_handle);
		egl_handle = NULL;
		break;
	    }
    }
    if (egl_handle &&
	((wlegl_handle = dlopen("libwayland-egl.so.1", RTLD_NOW|RTLD_LOCAL))
	 != NULL)) {
	for (i = 0; wlegl_tab[i].name; i++)
	    if ((*wlegl_tab[i].fp = dlsym(wlegl_handle, wlegl_tab[i].name))
		== NULL) {
		dlclose(wlegl_handle);
		wlegl_handle = NULL;
		break;
	    }
    }
    if ((gl_handle = dl_open_first(gl_names)) != NULL) {
	for (i = 0; glx_tab[i].name; i++)
	    *glx_tab[i].fp = dlsym(gl_handle, glx_tab[i].name);
	glx_ok = 1;
	for (i = 0; glx_tab[i].name; i++)
	    if (*glx_tab[i].fp == NULL) {
		snprintf(dl_error, sizeof(dl_error), "missing %s",
			 glx_tab[i].name);
		glx_ok = 0;
		break;
	    }
	for (i = 0; gl_tab[i].name; i++) {
	    void* f = dlsym(gl_handle, gl_tab[i].name);
	    if (!f && glx_ok)
		f = xf_glXGetProcAddressARB((const GLubyte*) gl_tab[i].name);
	    if (!f && egl_handle)
		f = (void*) xf_eglGetProcAddress(gl_tab[i].name);
	    *gl_tab[i].fp = f;
	}
    }
}
#endif

static int load(ErlNifEnv* env, void** priv, ERL_NIF_TERM info)
{
    int i;
    (void) priv; (void) info;
#define A(x) atm_##x = enif_make_atom(env, #x);
    ATOMS
#undef A
    for (i = 0; i < OP_COUNT; i++) {
	ops[i].atom = enif_make_atom(env, ops[i].name);
	ops[i].sync = (strchr(ops[i].sig, 'R') != NULL);
	ops[i].submit = ops[i].sync || i == OP_swapBuffers || i == OP_flush;
    }
    fast_selftest(env);
    op_hash_init();
    ctx_rt = enif_open_resource_type(env, NULL, "glp_ctx", ctx_handle_dtor,
				     ERL_NIF_RT_CREATE, NULL);
    stream_rt = enif_open_resource_type(env, NULL, "glp_stream", stream_dtor,
					ERL_NIF_RT_CREATE, NULL);
    data_rt = enif_open_resource_type(env, NULL, "glp_data", data_dtor,
				      ERL_NIF_RT_CREATE, NULL);
    xerr_mtx = enif_mutex_create("glp_xerr");
    egl_mtx = enif_mutex_create("glp_egl");
#ifdef _WIN32
    wgl_mtx = enif_mutex_create("glp_wgl");
#endif
    load_libs();
    return 0;
}

static ErlNifFunc nif_funcs[] = {
#define OP(nm,s,f,code) { #nm, sizeof(s), nif_##nm, 0 },
#include "glp_ops.h"
#undef OP
    { "create_context_", 1, nif_create_context, ERL_NIF_DIRTY_JOB_IO_BOUND },
    { "close_",         1, nif_close, 0 },
    { "stream_new",     1, nif_stream_new, 0 },
    { "submit",         1, nif_submit, 0 },
    { "frame_fence",    3, nif_frame_fence, 0 },
    { "exec_",          2, nif_exec, 0 },
    { "data",           1, nif_data1, 0 },
    { "data",           2, nif_data2, 0 },
    { "data_size",      1, nif_data_size, 0 },
    { "data_to_binary", 1, nif_data_to_binary, 0 },
    { "info",           0, nif_info, 0 },
    { "native_window_", 1, nif_native_window, ERL_NIF_DIRTY_JOB_IO_BOUND },
    { "bench_nop",      4, nif_bench_nop, 0 },
    { "bench_stream",   4, nif_bench_stream, 0 },
    { "bench_res",      4, nif_bench_res, 0 },
    { "bench_self",     4, nif_bench_self, 0 },
    { "bench_dbl",      4, nif_bench_dbl, 0 },
};

ERL_NIF_INIT(glp, nif_funcs, load, NULL, NULL, NULL)
