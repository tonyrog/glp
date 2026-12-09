/* Native windows of other toolkits, see glp_native.h.
 *
 * GTK: the toolkit is already loaded into the process (by wx), but its
 * driver is loaded RTLD_LOCAL, so the libraries are found with
 * dlopen(..., RTLD_NOLOAD).  The GTK calls are plain getters, made from
 * the calling (scheduler) thread.
 *
 * Wayland: the requests are sent with wl_proxy_marshal_flags and the
 * opcodes of wayland.xml, so no wayland headers or -lwayland-client
 * are needed, only the library at run time.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pthread.h>
#include "glp_native.h"

/* ------------------------------------------------------------------ */
/* GTK 3 / GDK 3                                                       */
/* ------------------------------------------------------------------ */

typedef struct { int x, y, width, height; } gtk_alloc_t;

static struct {
    int   loaded;
    void* (*widget_get_window)(void*);
    int   (*widget_get_has_window)(void*);
    void  (*widget_get_allocation)(void*, gtk_alloc_t*);
    void* (*window_get_toplevel)(void*);
    void* (*window_get_display)(void*);
    void  (*window_get_origin)(void*, int*, int*);
    int   (*window_get_scale_factor)(void*);
    unsigned long (*x11_window_get_xid)(void*);
    unsigned long (*x11_window_get_type)(void);
    unsigned long (*wl_window_get_type)(void);
    void* (*wl_window_get_wl_surface)(void*);
    void* (*wl_display_get_wl_display)(void*);
    int   (*type_check_instance_is_a)(void*, unsigned long);
} gtk;

static int gtk_load(char* err, int errlen)
{
    void *g, *d, *o;
    if (gtk.loaded) return 0;
    g = dlopen("libgtk-3.so.0", RTLD_LAZY | RTLD_NOLOAD);
    d = dlopen("libgdk-3.so.0", RTLD_LAZY | RTLD_NOLOAD);
    o = dlopen("libgobject-2.0.so.0", RTLD_LAZY | RTLD_NOLOAD);
    if (!g || !d || !o) {
        snprintf(err, errlen, "GTK 3 is not loaded in this process");
        return -1;
    }
#define S(lib, f, n) *(void**) &gtk.f = dlsym(lib, n)
    S(g, widget_get_window, "gtk_widget_get_window");
    S(g, widget_get_has_window, "gtk_widget_get_has_window");
    S(g, widget_get_allocation, "gtk_widget_get_allocation");
    S(d, window_get_toplevel, "gdk_window_get_toplevel");
    S(d, window_get_display, "gdk_window_get_display");
    S(d, window_get_origin, "gdk_window_get_origin");
    S(d, window_get_scale_factor, "gdk_window_get_scale_factor");
    S(d, x11_window_get_xid, "gdk_x11_window_get_xid");
    S(d, x11_window_get_type, "gdk_x11_window_get_type");
    S(d, wl_window_get_type, "gdk_wayland_window_get_type");
    S(d, wl_window_get_wl_surface, "gdk_wayland_window_get_wl_surface");
    S(d, wl_display_get_wl_display, "gdk_wayland_display_get_wl_display");
    S(o, type_check_instance_is_a, "g_type_check_instance_is_a");
#undef S
    if (!gtk.widget_get_window || !gtk.widget_get_has_window ||
        !gtk.widget_get_allocation || !gtk.window_get_toplevel ||
        !gtk.window_get_display || !gtk.window_get_origin ||
        !gtk.window_get_scale_factor || !gtk.type_check_instance_is_a) {
        snprintf(err, errlen, "GTK 3: missing functions");
        return -1;
    }
    gtk.loaded = 1;
    return 0;
}

int glp_native_gtk(void* widget, glp_native_t* out, char* err, int errlen)
{
    void* win;
    gtk_alloc_t a;
    int has_window;

    memset(out, 0, sizeof(*out));
    if (gtk_load(err, errlen) < 0) return -1;
    if (!widget || !(win = gtk.widget_get_window(widget))) {
        snprintf(err, errlen, "the widget is not realized (not shown yet)");
        return -1;
    }
    has_window = gtk.widget_get_has_window(widget);
    gtk.widget_get_allocation(widget, &a);
    out->width = a.width;
    out->height = a.height;
    out->scale = gtk.window_get_scale_factor(win);
    if (out->scale < 1) out->scale = 1;

    if (gtk.x11_window_get_type && gtk.x11_window_get_xid &&
        gtk.type_check_instance_is_a(win, gtk.x11_window_get_type())) {
        if (!has_window) {
            /* its GdkWindow is the parent's: GL would cover the parent */
            snprintf(err, errlen, "the widget has no window of its own "
                     "(use a wxGLCanvas or a wxPanel)");
            return -1;
        }
        out->kind = GLP_NATIVE_X11;
        out->xid = gtk.x11_window_get_xid(win);   /* makes it native */
        return 0;
    }
    if (gtk.wl_window_get_type && gtk.wl_window_get_wl_surface &&
        gtk.wl_display_get_wl_display &&
        gtk.type_check_instance_is_a(win, gtk.wl_window_get_type())) {
        int x = 0, y = 0;
        void* top = gtk.window_get_toplevel(win);
        out->kind = GLP_NATIVE_WAYLAND;
        out->wl_surface = gtk.wl_window_get_wl_surface(top);
        out->wl_display =
            gtk.wl_display_get_wl_display(gtk.window_get_display(win));
        /* child windows are not native on wayland: their origin is in
           the toplevel's surface coordinates (what wxGLCanvas uses) */
        gtk.window_get_origin(win, &x, &y);
        if (!has_window) { x += a.x; y += a.y; }
        out->x = x;
        out->y = y;
        if (!out->wl_surface || !out->wl_display) {
            snprintf(err, errlen, "no wayland surface (not mapped yet?)");
            return -1;
        }
        return 0;
    }
    snprintf(err, errlen, "neither an X11 nor a wayland GDK window");
    return -1;
}

/* ------------------------------------------------------------------ */
/* wayland subsurface                                                  */
/* ------------------------------------------------------------------ */

struct wl_proxy;
struct wl_interface { const char* name; int version; /* ... */ };

#define WL_MARSHAL_FLAG_DESTROY 1

static struct {
    int loaded;
    void* (*display_create_queue)(void*);
    void  (*event_queue_destroy)(void*);
    void* (*proxy_create_wrapper)(void*);
    void  (*proxy_wrapper_destroy)(void*);
    void  (*proxy_set_queue)(void*, void*);
    int   (*display_roundtrip_queue)(void*, void*);
    int   (*display_dispatch_queue_pending)(void*, void*);
    int   (*display_flush)(void*);
    struct wl_proxy* (*proxy_marshal_flags)(struct wl_proxy*, uint32_t,
                                            const struct wl_interface*,
                                            uint32_t, uint32_t, ...);
    int   (*proxy_add_listener)(void*, void (**)(void), void*);
    uint32_t (*proxy_get_version)(void*);
    void  (*proxy_destroy)(void*);
    const struct wl_interface *registry_if, *compositor_if, *subcompositor_if,
        *surface_if, *subsurface_if, *region_if;
} wl;

static pthread_once_t wl_once = PTHREAD_ONCE_INIT;
static char wl_error[96];

static void wl_load_once(void)
{
    void* h = dlopen("libwayland-client.so.0", RTLD_NOW | RTLD_LOCAL);
    if (!h) { snprintf(wl_error, sizeof(wl_error), "%s", dlerror()); return; }
#define S(f, n) *(void**) &wl.f = dlsym(h, n)
    S(display_create_queue, "wl_display_create_queue");
    S(event_queue_destroy, "wl_event_queue_destroy");
    S(proxy_create_wrapper, "wl_proxy_create_wrapper");
    S(proxy_wrapper_destroy, "wl_proxy_wrapper_destroy");
    S(proxy_set_queue, "wl_proxy_set_queue");
    S(display_roundtrip_queue, "wl_display_roundtrip_queue");
    S(display_dispatch_queue_pending, "wl_display_dispatch_queue_pending");
    S(display_flush, "wl_display_flush");
    S(proxy_marshal_flags, "wl_proxy_marshal_flags");
    S(proxy_add_listener, "wl_proxy_add_listener");
    S(proxy_get_version, "wl_proxy_get_version");
    S(proxy_destroy, "wl_proxy_destroy");
    S(registry_if, "wl_registry_interface");
    S(compositor_if, "wl_compositor_interface");
    S(subcompositor_if, "wl_subcompositor_interface");
    S(surface_if, "wl_surface_interface");
    S(subsurface_if, "wl_subsurface_interface");
    S(region_if, "wl_region_interface");
#undef S
    if (!wl.display_create_queue || !wl.event_queue_destroy ||
        !wl.proxy_create_wrapper || !wl.proxy_wrapper_destroy ||
        !wl.proxy_set_queue || !wl.display_roundtrip_queue ||
        !wl.display_dispatch_queue_pending || !wl.display_flush ||
        !wl.proxy_marshal_flags || !wl.proxy_add_listener ||
        !wl.proxy_get_version || !wl.proxy_destroy || !wl.registry_if ||
        !wl.compositor_if || !wl.subcompositor_if || !wl.surface_if ||
        !wl.subsurface_if || !wl.region_if) {
        snprintf(wl_error, sizeof(wl_error),
                 "libwayland-client: missing functions (need >= 1.20)");
        return;
    }
    wl.loaded = 1;
}

struct glp_wlsub {
    void* display;
    void* queue;
    void* wrapper;       /* display wrapper on our queue */
    void* registry;
    void* compositor;
    void* subcompositor;
    void* surface;
    void* subsurface;
};

/* opcodes from wayland.xml */
#define M(p, op, iface, flags, ...) \
    wl.proxy_marshal_flags((struct wl_proxy*) (p), op, iface, \
                           wl.proxy_get_version(p), flags, ##__VA_ARGS__)

static void reg_global(void* data, void* reg, uint32_t name,
                       const char* iface, uint32_t version)
{
    glp_wlsub_t* s = data;
    if (strcmp(iface, "wl_compositor") == 0 && !s->compositor) {
        uint32_t v = version < 4 ? version : 4;
        s->compositor = wl.proxy_marshal_flags(
            reg, 0, wl.compositor_if, v, 0, name, wl.compositor_if->name,
            v, NULL);
    }
    else if (strcmp(iface, "wl_subcompositor") == 0 && !s->subcompositor) {
        s->subcompositor = wl.proxy_marshal_flags(
            reg, 0, wl.subcompositor_if, 1, 0, name,
            wl.subcompositor_if->name, 1, NULL);
    }
}

static void reg_global_remove(void* data, void* reg, uint32_t name) {}

static void (*reg_listener[2])(void) = {
    (void (*)(void)) reg_global, (void (*)(void)) reg_global_remove
};

glp_wlsub_t* glp_wlsub_create(void* display, void* parent,
                              int x, int y, int scale,
                              char* err, int errlen)
{
    glp_wlsub_t* s;
    void* region;

    pthread_once(&wl_once, wl_load_once);
    if (!wl.loaded) {
        snprintf(err, errlen, "%s", wl_error[0] ? wl_error
                 : "libwayland-client not loaded");
        return NULL;
    }
    if (!(s = calloc(1, sizeof(*s)))) {
        snprintf(err, errlen, "out of memory");
        return NULL;
    }
    s->display = display;
    s->queue = wl.display_create_queue(display);
    s->wrapper = wl.proxy_create_wrapper(display);
    if (!s->queue || !s->wrapper) {
        snprintf(err, errlen, "wayland: no event queue");
        glp_wlsub_destroy(s);
        return NULL;
    }
    wl.proxy_set_queue(s->wrapper, s->queue);
    /* wl_display.get_registry */
    s->registry = M(s->wrapper, 1, wl.registry_if, 0, NULL);
    wl.proxy_add_listener(s->registry, reg_listener, s);
    wl.display_roundtrip_queue(display, s->queue);
    if (!s->compositor || !s->subcompositor) {
        snprintf(err, errlen, "wayland: no wl_compositor/wl_subcompositor");
        glp_wlsub_destroy(s);
        return NULL;
    }
    /* wl_compositor.create_surface, .create_region */
    s->surface = M(s->compositor, 0, wl.surface_if, 0, NULL);
    region = M(s->compositor, 1, wl.region_if, 0, NULL);
    /* an empty input region: the pointer goes to the toolkit below */
    M(s->surface, 5, NULL, 0, region);            /* set_input_region */
    M(region, 0, NULL, WL_MARSHAL_FLAG_DESTROY);  /* wl_region.destroy */
    if (scale > 1 && wl.proxy_get_version(s->surface) >= 3)
        M(s->surface, 8, NULL, 0, scale);         /* set_buffer_scale */
    /* wl_subcompositor.get_subsurface */
    s->subsurface = M(s->subcompositor, 1, wl.subsurface_if, 0, NULL,
                      s->surface, parent);
    M(s->subsurface, 5, NULL, 0);                 /* set_desync */
    M(s->subsurface, 1, NULL, 0, x, y);           /* set_position */
    M(s->surface, 6, NULL, 0);                    /* commit */
    wl.display_flush(display);
    return s;
}

void* glp_wlsub_surface(glp_wlsub_t* s) { return s ? s->surface : NULL; }

/* applied at the parent's next commit (the toolkit commits when it
   draws, as it does after a layout change) */
void glp_wlsub_move(glp_wlsub_t* s, int x, int y)
{
    if (!s || !s->subsurface) return;
    M(s->subsurface, 1, NULL, 0, x, y);
    wl.display_dispatch_queue_pending(s->display, s->queue);
    wl.display_flush(s->display);
}

void glp_wlsub_destroy(glp_wlsub_t* s)
{
    if (!s) return;
    if (s->subsurface) M(s->subsurface, 0, NULL, WL_MARSHAL_FLAG_DESTROY);
    if (s->surface) M(s->surface, 0, NULL, WL_MARSHAL_FLAG_DESTROY);
    if (s->subcompositor)
        M(s->subcompositor, 0, NULL, WL_MARSHAL_FLAG_DESTROY);
    if (s->compositor) wl.proxy_destroy(s->compositor);
    if (s->registry) wl.proxy_destroy(s->registry);
    if (s->wrapper) wl.proxy_wrapper_destroy(s->wrapper);
    if (s->display) wl.display_flush(s->display);
    if (s->queue) wl.event_queue_destroy(s->queue);
    free(s);
}
