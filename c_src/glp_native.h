/* Native windows of other toolkits (GTK, as used by wx), and a wayland
   subsurface of our own on another toolkit's surface.  Everything is
   found with dlopen/dlsym at run time; nothing here is linked. */
#ifndef GLP_NATIVE_H
#define GLP_NATIVE_H

#define GLP_NATIVE_X11     1
#define GLP_NATIVE_WAYLAND 2

typedef struct {
    int           kind;        /* GLP_NATIVE_X11 | GLP_NATIVE_WAYLAND */
    unsigned long xid;         /* x11: the widget's X window */
    void*         wl_display;  /* wayland: the toolkit's connection */
    void*         wl_surface;  /* wayland: the toplevel's surface */
    int x, y;                  /* wayland: widget in surface coordinates */
    int width, height;         /* widget size (logical pixels) */
    int scale;                 /* buffer scale */
} glp_native_t;

/* A GtkWidget* (wxWindow:getHandle/1 on wxGTK).  0 or -1 and a reason. */
int glp_native_gtk(void* widget, glp_native_t* out, char* err, int errlen);

/* our own surface, a desynchronised subsurface of parent at x,y, that
   takes no input (it goes to the toolkit underneath).  The objects live
   on a private event queue of the toolkit's connection, so that the
   toolkit's thread keeps dispatching its own queue undisturbed. */
typedef struct glp_wlsub glp_wlsub_t;
glp_wlsub_t* glp_wlsub_create(void* wl_display, void* parent,
                              int x, int y, int scale,
                              char* err, int errlen);
void* glp_wlsub_surface(glp_wlsub_t* s);
void  glp_wlsub_move(glp_wlsub_t* s, int x, int y);
void  glp_wlsub_destroy(glp_wlsub_t* s);

#endif
