/* Test: render OpenGL with EGL on a wl_surface owned by epx.
   wlgl:run(DisplayBin, SurfaceBin, W, H, Seconds) -> map()
   DisplayBin/SurfaceBin: epx:window_info(Win, display | window) with the
   epx wayland backend. Linked directly with EGL (a test, glp itself
   loads its libraries with dlopen). */
#include <erl_nif.h>
#include <string.h>
#include <stdio.h>
#include <time.h>
#include <wayland-client.h>
#include <wayland-egl.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GL/gl.h>

static double now(void) {
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec * 1e-9;
}
static ERL_NIF_TERM err(ErlNifEnv* env, const char* what) {
    char buf[128];
    snprintf(buf, sizeof(buf), "%s (egl 0x%x)", what, eglGetError());
    return enif_make_tuple2(env, enif_make_atom(env, "error"),
                            enif_make_string(env, buf, ERL_NIF_LATIN1));
}
static int get_ptr(ErlNifEnv* env, ERL_NIF_TERM t, void** p) {
    ErlNifBinary b;
    if (!enif_inspect_binary(env, t, &b) || b.size != sizeof(void*)) return 0;
    memcpy(p, b.data, sizeof(void*));
    return *p != NULL;
}

static ERL_NIF_TERM run(ErlNifEnv* env, int argc, const ERL_NIF_TERM argv[])
{
    struct wl_display* wd; struct wl_surface* ws;
    int w, h; double secs;
    (void) argc;
    if (!get_ptr(env, argv[0], (void**) &wd) || !get_ptr(env, argv[1], (void**) &ws) ||
        !enif_get_int(env, argv[2], &w) || !enif_get_int(env, argv[3], &h) ||
        !enif_get_double(env, argv[4], &secs))
        return enif_make_badarg(env);

    PFNEGLGETPLATFORMDISPLAYEXTPROC gpd = (PFNEGLGETPLATFORMDISPLAYEXTPROC)
        eglGetProcAddress("eglGetPlatformDisplayEXT");
    EGLDisplay dpy = gpd ? gpd(EGL_PLATFORM_WAYLAND_KHR, wd, NULL)
                         : eglGetDisplay((EGLNativeDisplayType) wd);
    EGLint maj, min;
    if (dpy == EGL_NO_DISPLAY || !eglInitialize(dpy, &maj, &min)) return err(env, "eglInitialize");
    if (!eglBindAPI(EGL_OPENGL_API)) return err(env, "eglBindAPI");
    static const EGLint ca[] = { EGL_SURFACE_TYPE, EGL_WINDOW_BIT,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_BIT, EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8,
        EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 0, EGL_DEPTH_SIZE, 24, EGL_NONE };
    EGLConfig cfg; EGLint n;
    if (!eglChooseConfig(dpy, ca, &cfg, 1, &n) || n < 1) return err(env, "eglChooseConfig");
    struct wl_egl_window* ew = wl_egl_window_create(ws, w, h);
    if (!ew) return err(env, "wl_egl_window_create");
    EGLSurface surf = eglCreateWindowSurface(dpy, cfg, (EGLNativeWindowType) ew, NULL);
    if (surf == EGL_NO_SURFACE) return err(env, "eglCreateWindowSurface");
    EGLContext ctx = eglCreateContext(dpy, cfg, EGL_NO_CONTEXT, NULL);
    if (ctx == EGL_NO_CONTEXT) return err(env, "eglCreateContext");
    if (!eglMakeCurrent(dpy, surf, surf, ctx)) return err(env, "eglMakeCurrent");
    eglSwapInterval(dpy, 1);

    const char* ver = (const char*) glGetString(GL_VERSION);
    const char* ren = (const char*) glGetString(GL_RENDERER);
    ERL_NIF_TERM verT = enif_make_string(env, ver ? ver : "?", ERL_NIF_LATIN1);
    ERL_NIF_TERM renT = enif_make_string(env, ren ? ren : "?", ERL_NIF_LATIN1);

    int frames = 0, swap_fail = 0;
    unsigned char px[4] = {0};
    double t0 = now(), t;
    while ((t = now() - t0) < secs) {
        /* red -> green -> blue, 1 s each */
        double ph = t - 3.0 * (int)(t / 3.0);
        float r = ph < 1 ? 1 : 0, g = (ph >= 1 && ph < 2) ? 1 : 0, b = ph >= 2 ? 1 : 0;
        glViewport(0, 0, w, h);
        glClearColor(r * 0.8f, g * 0.8f, b * 0.8f, 1.0f);
        glClear(GL_COLOR_BUFFER_BIT);
        glReadPixels(w / 2, h / 2, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
        if (!eglSwapBuffers(dpy, surf)) swap_fail++;
        frames++;
    }
    double fps = frames / (now() - t0);
    eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
    eglDestroyContext(dpy, ctx);
    eglDestroySurface(dpy, surf);
    wl_egl_window_destroy(ew);

    ERL_NIF_TERM m = enif_make_new_map(env);
#define PUT(k, v) enif_make_map_put(env, m, enif_make_atom(env, k), v, &m)
    PUT("egl", enif_make_tuple2(env, enif_make_int(env, maj), enif_make_int(env, min)));
    PUT("platform_display", enif_make_atom(env, gpd ? "true" : "false"));
    PUT("gl_version", verT);
    PUT("renderer", renT);
    PUT("frames", enif_make_int(env, frames));
    PUT("fps", enif_make_double(env, fps));
    PUT("swap_failures", enif_make_int(env, swap_fail));
    PUT("last_pixel", enif_make_tuple4(env, enif_make_int(env, px[0]), enif_make_int(env, px[1]),
                                       enif_make_int(env, px[2]), enif_make_int(env, px[3])));
    return m;
}

static ErlNifFunc funcs[] = {
    { "run", 5, run, ERL_NIF_DIRTY_JOB_IO_BOUND }
};
ERL_NIF_INIT(wlgl, funcs, NULL, NULL, NULL, NULL)
