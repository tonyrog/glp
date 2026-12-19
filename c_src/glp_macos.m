/*
 * glp_macos.m  -  the Cocoa side of glp on macOS, see glp_macos.h.
 *
 * Manual reference counting (no ARC): the objects are kept in a C
 * struct that two threads see.  Deprecated (OpenGL, NSOpenGL*) since
 * 10.14 but still there, GL_SILENCE_DEPRECATION keeps it quiet.
 *
 * Retina: the drawable is in points (wantsBestResolutionOpenGLSurface
 * NO), as the sizes wx and the events give, and is scaled up by the
 * window server.
 */
#import <Cocoa/Cocoa.h>
#import <OpenGL/OpenGL.h>
#include <dispatch/dispatch.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <erl_nif.h>
#include "glp_macos.h"

/* ERL_NIF_MAIN_THREAD_API (an Erlang VM that shares its main thread,
   NIF 2.19): main thread jobs go through enif_main_thread_call and
   _dispatch, and the main thread always takes them.  A window of our
   own, with no one (wx, epx) running NSApp, gets an event loop of ours
   on the main thread (enif_main_thread_loop_add).  Without it, the main
   dispatch queue directly, answered only when wx or epx run NSApp. */

#define MAIN_TIMEOUT_MS 5000

/* ------------------------------------------------------------------ */
/* main thread calls                                                   */
/* ------------------------------------------------------------------ */

#ifndef ERL_NIF_MAIN_THREAD_API
enum { JOB_WAITING = 0, JOB_RUNNING, JOB_CANCELLED };

typedef struct {
    void (*fn)(void*);
    void* arg;
    int state;                  /* JOB_* */
    int refc;                   /* caller + main queue */
    dispatch_semaphore_t done;
} job_t;

static void job_unref(job_t* j)
{
    if (__atomic_sub_fetch(&j->refc, 1, __ATOMIC_ACQ_REL) == 0) {
        dispatch_release(j->done);
        free(j);
    }
}

static void job_run(void* p)
{
    job_t* j = p;
    int expect = JOB_WAITING;
    if (__atomic_compare_exchange_n(&j->state, &expect, JOB_RUNNING, 0,
                                    __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
        @autoreleasepool { j->fn(j->arg); }
        dispatch_semaphore_signal(j->done);
    }
    job_unref(j);
}

#endif

#ifdef ERL_NIF_MAIN_THREAD_API

typedef struct {
    void (*fn)(void*);
    void* arg;
} call_t;

static void call_run(void* p)
{
    call_t* c = p;
    @autoreleasepool { c->fn(c->arg); }
}

int glp_main_call(void (*fn)(void*), void* arg, int timeout_ms)
{
    call_t c = { fn, arg };
    (void) timeout_ms;          /* the main thread always answers */
    return enif_main_thread_call(call_run, &c) == 0 ? 0 : -1;
}

static void main_dispatch(void (*fn)(void*), void* arg)
{
    enif_main_thread_dispatch(fn, arg);
}

/* our event loop, for our own windows when no one else runs NSApp
   (main thread only) */
static int own_windows = 0;
static int loop_added = 0;

static void glp_loop_run(void* arg)
{
    (void) arg;
    @autoreleasepool { [NSApp run]; }
}

/* in the main thread, inside [NSApp run]: stop it (looked at after the
   next event, so post one) */
static void glp_loop_stop(void* arg)
{
    (void) arg;
    [NSApp stop:nil];
    [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                        location:NSMakePoint(0, 0)
                                   modifierFlags:0
                                       timestamp:0
                                    windowNumber:0
                                         context:nil
                                         subtype:0
                                           data1:0
                                           data2:0]
             atStart:YES];
}

static int own_window_open(char* err, int errlen)
{
    if (!NSApp) {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    }
    if (!loop_added && ![NSApp isRunning]) {
        int r = enif_main_thread_loop_add(glp_loop_run, glp_loop_stop, NULL);
        if (r != 0) {
            snprintf(err, errlen, "cannot run an event loop (%d)", r);
            return -1;
        }
        loop_added = 1;
    }
    own_windows++;
    return 0;
}

static void own_window_closed(void)
{
    if (--own_windows == 0 && loop_added) {
        enif_main_thread_loop_remove(glp_loop_run, NULL);
        loop_added = 0;
    }
}

#else

static void main_dispatch(void (*fn)(void*), void* arg)
{
    dispatch_async_f(dispatch_get_main_queue(), arg, fn);
}

int glp_main_call(void (*fn)(void*), void* arg, int timeout_ms)
{
    job_t* j;
    int expect = JOB_WAITING, r = 0;

    if (pthread_main_np()) {
        @autoreleasepool { fn(arg); }
        return 0;
    }
    if (!(j = calloc(1, sizeof(*j)))) return -1;
    j->fn = fn;
    j->arg = arg;
    j->refc = 2;
    j->done = dispatch_semaphore_create(0);
    dispatch_async_f(dispatch_get_main_queue(), j, job_run);
    if (dispatch_semaphore_wait(j->done, dispatch_time(DISPATCH_TIME_NOW,
            (int64_t) timeout_ms * NSEC_PER_MSEC)) != 0) {
        /* not taken: cancel it, unless it just started (then wait) */
        if (__atomic_compare_exchange_n(&j->state, &expect, JOB_CANCELLED,
                                        0, __ATOMIC_ACQ_REL,
                                        __ATOMIC_ACQUIRE))
            r = -1;
        else
            dispatch_semaphore_wait(j->done, DISPATCH_TIME_FOREVER);
    }
    job_unref(j);
    return r;
}

#endif

static void no_main(char* err, int errlen)
{
    snprintf(err, errlen, "the main thread does not run a Cocoa event "
             "loop (start wx or epx first)");
}

/* ------------------------------------------------------------------ */
/* the view                                                            */
/* ------------------------------------------------------------------ */

struct glp_mac {
    pthread_mutex_t lock;       /* event/user, against destroy */
    glp_mac_event_fn event;
    void* user;
    NSOpenGLContext* glctx;
    CGLContextObj cgl;
    NSView* view;               /* a GLPView */
    NSWindow* window;           /* our own, or nil */
    int own;                    /* counted in own_windows */
    int width, height;          /* drawable, pixels (main thread writes) */
};

static void mac_send(glp_mac_t* m, int ev, int a, int b, int c,
                     const char* name)
{
    pthread_mutex_lock(&m->lock);
    if (m->event) m->event(m->user, ev, a, b, c, name);
    pthread_mutex_unlock(&m->lock);
}

@interface GLPView : NSView <NSWindowDelegate> {
@public
    glp_mac_t* mac;
    BOOL overlay;               /* over someone's view: no input */
}
@end

@implementation GLPView

- (BOOL)isFlipped { return YES; }         /* y down, as X and Windows */
- (BOOL)isOpaque { return YES; }
- (BOOL)acceptsFirstResponder { return !overlay; }

- (NSView*)hitTest:(NSPoint)p
{
    return overlay ? nil : [super hitTest:p];
}

/* the drawable follows the view (in the main thread, the GL thread
   swaps with the context locked) */
- (void)glpUpdate
{
    NSSize s;
    if (!mac || !mac->glctx) return;
    s = [self bounds].size;
    CGLLockContext(mac->cgl);
    if ([mac->glctx view] != self && [self window])
        [mac->glctx setView:self];
    [mac->glctx update];
    CGLUnlockContext(mac->cgl);
    if ((int) s.width != mac->width || (int) s.height != mac->height) {
        mac->width = (int) s.width;
        mac->height = (int) s.height;
        if (s.width > 0 && s.height > 0)
            mac_send(mac, GLP_MAC_RESIZE, mac->width, mac->height, 0, NULL);
    }
}

- (void)setFrameSize:(NSSize)s
{
    [super setFrameSize:s];
    [self glpUpdate];
}

- (void)viewDidMoveToWindow
{
    [super viewDidMoveToWindow];
    [self glpUpdate];
}

- (void)globalFrameChanged:(NSNotification*)n
{
    [self glpUpdate];
}

- (void)drawRect:(NSRect)r
{
    mac_send(mac, GLP_MAC_EXPOSE, 0, 0, 0, NULL);
}

- (BOOL)windowShouldClose:(NSWindow*)w
{
    mac_send(mac, GLP_MAC_CLOSE, 0, 0, 0, NULL);   /* as X: tell only */
    return NO;
}

- (void)windowDidResize:(NSNotification*)n
{
    [self glpUpdate];
}

static const char* key_name(NSEvent* e, char* buf, size_t len)
{
    NSString* s;
    switch ([e keyCode]) {     /* the X keysym names */
    case 53:  return "Escape";
    case 49:  return "space";
    case 36:  return "Return";
    case 76:  return "KP_Enter";
    case 48:  return "Tab";
    case 51:  return "BackSpace";
    case 117: return "Delete";
    case 115: return "Home";
    case 119: return "End";
    case 116: return "Prior";
    case 121: return "Next";
    case 123: return "Left";
    case 124: return "Right";
    case 125: return "Down";
    case 126: return "Up";
    case 122: return "F1";
    case 120: return "F2";
    case 99:  return "F3";
    case 118: return "F4";
    default:  break;
    }
    s = [[e charactersIgnoringModifiers] lowercaseString];
    if (s && [s length] > 0 &&
        [s getCString:buf maxLength:len encoding:NSUTF8StringEncoding])
        return buf;
    snprintf(buf, len, "key%u", (unsigned) [e keyCode]);
    return buf;
}

- (void)keyDown:(NSEvent*)e
{
    char buf[32];
    const char* name = key_name(e, buf, sizeof(buf));
    unsigned code = (unsigned) [e keyCode];
    /* a printable key: its character, as a keysym for latin-1 is */
    if (name == buf && buf[0] && !buf[1]) code = (unsigned char) buf[0];
    mac_send(mac, GLP_MAC_KEY, (int) code, 0, 0, name);
}

- (void)button:(int)b at:(NSEvent*)e
{
    NSPoint p = [self convertPoint:[e locationInWindow] fromView:nil];
    mac_send(mac, GLP_MAC_BUTTON, b, (int) p.x, (int) p.y, NULL);
}

- (void)mouseDown:(NSEvent*)e { [self button:1 at:e]; }
- (void)otherMouseDown:(NSEvent*)e { [self button:2 at:e]; }
- (void)rightMouseDown:(NSEvent*)e { [self button:3 at:e]; }

- (void)scrollWheel:(NSEvent*)e
{
    CGFloat dy = [e scrollingDeltaY];
    if (dy > 0) [self button:4 at:e];       /* as X: 4 up, 5 down */
    else if (dy < 0) [self button:5 at:e];
}

@end

/* ------------------------------------------------------------------ */
/* create / destroy (main thread)                                      */
/* ------------------------------------------------------------------ */

typedef struct {
    glp_mac_args_t* a;
    glp_mac_t* m;
    char* err;
    int errlen;
} create_t;

static void create_main(void* p)
{
    create_t* cr = p;
    glp_mac_args_t* a = cr->a;
    glp_mac_t* m = cr->m;
    NSView* parent = nil;
    GLPView* v;
    NSRect r;
    GLint one = 1;
    NSOpenGLPixelFormat* pf;
    NSOpenGLPixelFormatAttribute attrs[] = {
        NSOpenGLPFAAccelerated,
        NSOpenGLPFADoubleBuffer,
        NSOpenGLPFAColorSize, 24,
        NSOpenGLPFAAlphaSize, 8,
        NSOpenGLPFADepthSize, 24,
        NSOpenGLPFAStencilSize, 8,
        NSOpenGLPFAOpenGLProfile,
        a->profile ? NSOpenGLProfileVersion4_1Core
                   : NSOpenGLProfileVersionLegacy,
        0
    };

    if (a->parent) {
        id o = (id) a->parent;
        if ([o isKindOfClass:[NSWindow class]])
            parent = [(NSWindow*) o contentView];
        else if ([o isKindOfClass:[NSView class]])
            parent = (NSView*) o;
        if (!parent) {
            snprintf(cr->err, cr->errlen, "not an NSView or NSWindow");
            return;
        }
    }
#ifdef ERL_NIF_MAIN_THREAD_API
    else if (own_window_open(cr->err, cr->errlen) < 0)
        return;
    else
        m->own = 1;
#else
    else if (!NSApp) {
        no_main(cr->err, cr->errlen);
        return;
    }
#endif
    if (!(pf = [[NSOpenGLPixelFormat alloc] initWithAttributes:attrs])) {
        snprintf(cr->err, cr->errlen, "no OpenGL pixel format");
        return;
    }
    m->glctx = [[NSOpenGLContext alloc] initWithFormat:pf shareContext:nil];
    [pf release];
    if (!m->glctx) {
        snprintf(cr->err, cr->errlen, "cannot create NSOpenGLContext");
        return;
    }
    m->cgl = [m->glctx CGLContextObj];
    [m->glctx setValues:&one forParameter:NSOpenGLContextParameterSurfaceOpacity];

    r = parent ? [parent bounds] : NSMakeRect(0, 0, a->width, a->height);
    m->width = (int) r.size.width;      /* no resize event for this one */
    m->height = (int) r.size.height;
    v = [[GLPView alloc] initWithFrame:r];
    v->mac = m;
    v->overlay = parent != nil;
    [v setWantsBestResolutionOpenGLSurface:NO];
    [v setPostsFrameChangedNotifications:YES];
    [[NSNotificationCenter defaultCenter]
        addObserver:v selector:@selector(globalFrameChanged:)
               name:NSViewGlobalFrameDidChangeNotification object:v];
    m->view = v;

    if (parent) {
        [v setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
        [parent addSubview:v positioned:NSWindowAbove relativeTo:nil];
    }
    else {
        NSWindow* w = [[NSWindow alloc]
            initWithContentRect:r
                      styleMask:NSWindowStyleMaskTitled |
                                NSWindowStyleMaskClosable |
                                NSWindowStyleMaskMiniaturizable |
                                NSWindowStyleMaskResizable
                        backing:NSBackingStoreBuffered
                          defer:NO];
        [w setReleasedWhenClosed:NO];
        [w setTitle:[NSString stringWithUTF8String:
                     a->title && a->title[0] ? a->title : "glp"]];
        [w setContentView:v];
        [w setDelegate:v];
        [w setAcceptsMouseMovedEvents:NO];
        [w center];
        [w makeKeyAndOrderFront:nil];
        [w makeFirstResponder:v];
        m->window = w;
    }
    [m->glctx setView:v];
    m->width = (int) [v bounds].size.width;
    m->height = (int) [v bounds].size.height;
    a->cgl = m->cgl;
}

glp_mac_t* glp_mac_create(glp_mac_args_t* a, char* err, int errlen)
{
    glp_mac_t* m = calloc(1, sizeof(*m));
    create_t cr = { a, m, err, errlen };
    if (!m) {
        snprintf(err, errlen, "out of memory");
        return NULL;
    }
    pthread_mutex_init(&m->lock, NULL);
    m->event = a->event;
    m->user = a->user;
    err[0] = '\0';
    a->cgl = NULL;
    if (glp_main_call(create_main, &cr, MAIN_TIMEOUT_MS) < 0) {
        no_main(err, errlen);
        pthread_mutex_destroy(&m->lock);
        free(m);
        return NULL;
    }
    if (!a->cgl) {
        if (!err[0]) snprintf(err, errlen, "cannot create view");
        m->event = NULL;
        glp_mac_destroy(m);     /* what was made */
        return NULL;
    }
    return m;
}

void glp_mac_size(glp_mac_t* m, int* width, int* height)
{
    *width = m->width;
    *height = m->height;
}

void glp_mac_lock(glp_mac_t* m)   { CGLLockContext(m->cgl); }
void glp_mac_unlock(glp_mac_t* m) { CGLUnlockContext(m->cgl); }

static void destroy_main(void* p)
{
    glp_mac_t* m = p;
    if (m->view) {
        [[NSNotificationCenter defaultCenter] removeObserver:m->view];
        ((GLPView*) m->view)->mac = NULL;
    }
    if (m->glctx) {
        CGLLockContext(m->cgl);
        [m->glctx clearDrawable];
        CGLUnlockContext(m->cgl);
        [m->glctx release];
    }
    if (m->window) {
        [m->window setDelegate:nil];
        [m->window orderOut:nil];
        [m->window close];
        [m->window release];
    }
    else if (m->view)
        [m->view removeFromSuperview];
    if (m->view) [m->view release];
#ifdef ERL_NIF_MAIN_THREAD_API
    if (m->own)
        own_window_closed();
#endif
    pthread_mutex_destroy(&m->lock);
    free(m);
}

void glp_mac_destroy(glp_mac_t* m)
{
    if (!m) return;
    pthread_mutex_lock(&m->lock);
    m->event = NULL;
    m->user = NULL;
    pthread_mutex_unlock(&m->lock);
    if (pthread_main_np())
        destroy_main(m);
    else
        main_dispatch(destroy_main, m);
}

/* ------------------------------------------------------------------ */
/* someone's view                                                      */
/* ------------------------------------------------------------------ */

typedef struct {
    void* view;
    int w, h, ok;
} vsize_t;

static void view_size_main(void* p)
{
    vsize_t* vs = p;
    id o = (id) vs->view;
    NSView* v = nil;
    if ([o isKindOfClass:[NSWindow class]]) v = [(NSWindow*) o contentView];
    else if ([o isKindOfClass:[NSView class]]) v = (NSView*) o;
    if (v && [v window]) {
        NSSize s = [v bounds].size;
        vs->w = (int) s.width;
        vs->h = (int) s.height;
        vs->ok = 1;
    }
}

int glp_mac_view_size(void* view, int* width, int* height,
                      char* err, int errlen)
{
    vsize_t vs = { view, 0, 0, 0 };
    if (!view) {
        snprintf(err, errlen, "no view");
        return -1;
    }
    if (glp_main_call(view_size_main, &vs, MAIN_TIMEOUT_MS) < 0) {
        no_main(err, errlen);
        return -1;
    }
    if (!vs.ok) {
        snprintf(err, errlen, "not a view in a window (not shown yet?)");
        return -1;
    }
    *width = vs.w;
    *height = vs.h;
    return 0;
}
