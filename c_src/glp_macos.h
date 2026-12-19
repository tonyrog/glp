/* The Cocoa side of glp on macOS (glp_macos.m), with a C interface for
   glp_cgl.h.  AppKit objects belong to the main thread: everything that
   touches them is sent there with glp_main_call.

   Built for a VM that shares its main thread (erl_nif.h defines
   ERL_NIF_MAIN_THREAD_API): glp_main_call is enif_main_thread_call, and
   a window of glp's own runs NSApp as one of the main thread's event
   loops when no one else (wx, epx) does.  Otherwise the main dispatch
   queue directly: answered only while wx or epx have stolen the main
   thread and run NSApp, else glp_main_call gives up after its timeout.

   The GL context itself (a CGLContextObj) is current in glp's GL thread
   and draws from there, as on the other platforms. */
#ifndef GLP_MACOS_H
#define GLP_MACOS_H

/* run fn(arg) in the main thread and wait for it, at most timeout_ms
   (directly when called from the main thread).  0, or -1 when the main
   thread did not take it in time (then fn is never run). */
int glp_main_call(void (*fn)(void*), void* arg, int timeout_ms);

/* events, from the main thread, to the callback of glp_mac_create */
enum {
    GLP_MAC_CLOSE = 1,          /* the window's close button */
    GLP_MAC_RESIZE,             /* a = width, b = height */
    GLP_MAC_EXPOSE,
    GLP_MAC_KEY,                /* a = code, name */
    GLP_MAC_BUTTON              /* a = button (1 2 3, wheel 4 5), b = x, c = y */
};
typedef void (*glp_mac_event_fn)(void* user, int ev, int a, int b, int c,
                                 const char* name);

typedef struct glp_mac glp_mac_t;

typedef struct {
    void*       parent;         /* NSView* or NSWindow*: a view over it;
                                   NULL: a window of our own */
    int         width, height;  /* own window: content size (points) */
    const char* title;
    int         profile;        /* 0 legacy (GL 2.1), 1 core (GL 4.1) */
    glp_mac_event_fn event;     /* own window: events, NULL: none */
    void*       user;
    /* out */
    void*       cgl;            /* CGLContextObj of the NSOpenGLContext */
} glp_mac_args_t;

/* a view with an NSOpenGLContext on it: the content of a window of our
   own, or a subview over someone's view (it takes no input, that goes
   to the view underneath, and follows its size).  NULL and a reason. */
glp_mac_t* glp_mac_create(glp_mac_args_t* a, char* err, int errlen);

/* the drawable's size in pixels (as glViewport wants it) */
void glp_mac_size(glp_mac_t* m, int* width, int* height);

/* CGLLockContext around the swap: the main thread updates the
   drawable when the view changes (glp_cgl.h swaps) */
void glp_mac_lock(glp_mac_t* m);
void glp_mac_unlock(glp_mac_t* m);

/* no events after this returns; the views go in the main thread later
   (they are left to leak when the main thread never runs again).  The
   context must not be current in any thread. */
void glp_mac_destroy(glp_mac_t* m);

/* a view's (or window's content view's) size in points */
int glp_mac_view_size(void* view, int* width, int* height,
                      char* err, int errlen);

#endif
