/*
 * glp_cgl.h  -  the macOS (CGL) side of glp_nif.c, included by it.
 *
 * Same functions as the X11 and Windows sides:
 *   load_libs        OpenGL.framework with dlopen, every GL function by
 *                    dlsym (all of GL 4.1 is exported, whatever the
 *                    context: what the context has not is a GL error)
 *   ctx_init_x       hidden: a CGL context with no drawable at all (FBO
 *                    rendering, no window system, no main thread);
 *                    else an NSOpenGLContext on a view of glp's, made by
 *                    the main thread (glp_macos.m): in an own window, or
 *                    over someone's NSView/NSWindow (wx, epx)
 *   ctx_cleanup_x    the opposite
 *   handle_x_events  nothing: the events of an own window are sent by
 *                    the main thread as they come
 *   ctx_wait         a pipe, written by ctx_wake
 *
 * CGL is declared here, not taken from <OpenGL/OpenGL.h>, which would
 * pull Apple's GL types in next to the Khronos headers of include/.
 */
#include "glp_macos.h"

typedef struct _CGLContextObject*     CGLContextObj;
typedef struct _CGLPixelFormatObject* CGLPixelFormatObj;
typedef int CGLPixelFormatAttribute;
typedef int CGLContextParameter;
typedef int CGLError;

#define kCGLPFADoubleBuffer      5
#define kCGLPFAColorSize         8
#define kCGLPFAAlphaSize         11
#define kCGLPFADepthSize         12
#define kCGLPFAStencilSize       13
#define kCGLPFAAccelerated       73
#define kCGLPFAOpenGLProfile     99
#define kCGLOGLPVersion_Legacy   0x1000
#define kCGLOGLPVersion_GL4_Core 0x4100
#define kCGLCPSwapInterval       222

extern CGLError CGLChoosePixelFormat(const CGLPixelFormatAttribute*,
                                     CGLPixelFormatObj*, GLint*);
extern CGLError CGLDestroyPixelFormat(CGLPixelFormatObj);
extern CGLError CGLCreateContext(CGLPixelFormatObj, CGLContextObj,
                                 CGLContextObj*);
extern CGLError CGLDestroyContext(CGLContextObj);
extern CGLError CGLSetCurrentContext(CGLContextObj);
extern CGLError CGLFlushDrawable(CGLContextObj);
extern CGLError CGLSetParameter(CGLContextObj, CGLContextParameter,
                                const GLint*);
extern const char* CGLErrorString(CGLError);

#define OPENGL_FRAMEWORK \
    "/System/Library/Frameworks/OpenGL.framework/OpenGL"

static void load_libs(void)
{
    int i;
    if ((gl_handle = dlopen(OPENGL_FRAMEWORK, RTLD_NOW | RTLD_LOCAL)) == NULL) {
        snprintf(dl_error, sizeof(dl_error), "%s", dlerror());
        return;
    }
    for (i = 0; gl_tab[i].name; i++)
        *gl_tab[i].fp = dlsym(gl_handle, gl_tab[i].name);
}

/* events of an own window, in the main thread */
static void cgl_event(void* user, int ev, int a, int b, int cc,
                      const char* name)
{
    ctx_t* c = (ctx_t*) user;
    ErlNifEnv* E = enif_alloc_env();
    switch (ev) {
    case GLP_MAC_CLOSE:
        send_event(c, E, ATOM(close));
        break;
    case GLP_MAC_RESIZE:
        send_event(c, E, enif_make_tuple3(E, ATOM(resize),
                                          enif_make_int(E, a),
                                          enif_make_int(E, b)));
        break;
    case GLP_MAC_EXPOSE:
        send_event(c, E, ATOM(expose));
        break;
    case GLP_MAC_KEY:
        send_event(c, E, enif_make_tuple3(E, ATOM(key),
                                          enif_make_uint(E, (unsigned) a),
                                          make_cstr(E, name)));
        break;
    case GLP_MAC_BUTTON:
        send_event(c, E, enif_make_tuple4(E, ATOM(button),
                                          enif_make_int(E, a),
                                          enif_make_int(E, b),
                                          enif_make_int(E, cc)));
        break;
    }
    enif_free_env(E);
}

/* hidden: no drawable, the default framebuffer is incomplete, draw
   into framebuffer objects */
static int cgl_hidden(ctx_t* c)
{
    CGLPixelFormatAttribute attrs[] = {
        kCGLPFAAccelerated,
        kCGLPFAColorSize, 24, kCGLPFAAlphaSize, 8,
        kCGLPFADepthSize, 24, kCGLPFAStencilSize, 8,
        kCGLPFAOpenGLProfile,
        c->profile ? kCGLOGLPVersion_GL4_Core : kCGLOGLPVersion_Legacy,
        0
    };
    CGLPixelFormatObj pf = NULL;
    CGLContextObj cgl = NULL;
    GLint n = 0;
    CGLError e;

    if ((e = CGLChoosePixelFormat(attrs, &pf, &n)) != 0 || !pf) {
        /* no accelerated renderer (a VM): the software one */
        attrs[0] = kCGLPFAColorSize;
        attrs[1] = 24;
        if ((e = CGLChoosePixelFormat(attrs, &pf, &n)) != 0 || !pf)
            return ctx_fail(c, "CGLChoosePixelFormat: no pixel format");
    }
    e = CGLCreateContext(pf, NULL, &cgl);
    CGLDestroyPixelFormat(pf);
    if (e != 0 || !cgl) {
        char err[128];
        snprintf(err, sizeof(err), "CGLCreateContext: %s",
                 CGLErrorString(e));
        return ctx_fail(c, err);
    }
    c->cgl = cgl;
    return 0;
}

static int ctx_init_x(ctx_t* c)
{
    char err[128];
    CGLError e;

    if (!gl_handle)
        return ctx_fail(c, "OpenGL.framework not loaded");
    if (c->hidden && !c->foreign) {
        if (cgl_hidden(c) < 0) return -1;
    }
    else {
        glp_mac_args_t a;
        memset(&a, 0, sizeof(a));
        a.parent = (void*) (uintptr_t) c->foreign;
        a.width = c->width;
        a.height = c->height;
        a.title = c->title;
        a.profile = c->profile;
        if (!c->foreign) {      /* own window: its events */
            a.event = cgl_event;
            a.user = c;
        }
        if ((c->mac = glp_mac_create(&a, err, sizeof(err))) == NULL)
            return ctx_fail(c, err);
        c->cgl = a.cgl;
        c->own_window = !c->foreign;
        glp_mac_size(c->mac, &c->width, &c->height);
    }
    if ((e = CGLSetCurrentContext((CGLContextObj) c->cgl)) != 0) {
        snprintf(err, sizeof(err), "CGLSetCurrentContext: %s",
                 CGLErrorString(e));
        return ctx_fail(c, err);
    }
    if (c->swap_interval >= 0) {
        GLint v = c->swap_interval;
        CGLSetParameter((CGLContextObj) c->cgl, kCGLCPSwapInterval, &v);
    }
    return 0;
}

static int ctx_init_egl(ctx_t* c)
{
    return ctx_fail(c, "no EGL on macOS");
}

static void ctx_cleanup_x(ctx_t* c)
{
    int i;
    for (i = 0; i < 4; i++) ctx_hold(c, i, NULL);
    if (c->cgl) CGLSetCurrentContext(NULL);
    if (c->mac) {
        glp_mac_destroy(c->mac);        /* owns the context */
        c->mac = NULL;
    }
    else if (c->cgl)
        CGLDestroyContext((CGLContextObj) c->cgl);
    c->cgl = NULL;
}

static void cgl_swap(ctx_t* c)
{
    if (c->mac) {
        glp_mac_lock(c->mac);
        CGLFlushDrawable((CGLContextObj) c->cgl);
        glp_mac_unlock(c->mac);
    }
    else if (c->cgl)
        fp_glFlush();           /* hidden: nothing to show */
}

static void handle_x_events(ctx_t* c)
{
    (void) c;
}

static void ctx_wait(ctx_t* c)
{
    struct pollfd fd;
    fd.fd = c->efd;
    fd.events = POLLIN;
    if (poll(&fd, 1, -1) > 0 && (fd.revents & POLLIN)) {
        char buf[64];
        while (read(c->efd, buf, sizeof(buf)) > 0)
            ;
    }
}

static void* cgl_thread(void* arg)
{
    pthread_setname_np("glp_ctx");
    return ctx_main(arg);
}
