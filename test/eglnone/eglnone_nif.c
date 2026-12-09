/* Test: OpenGL with no window system at all (EGL surfaceless platform),
   rendering into an FBO, pixels back to Erlang (epx pixmaps / PNG).
     eglnone:init() -> map()                 context on a dirty thread
     eglnone:render(W, H, Angle) -> RGBA     rows top first
     eglnone:bench(W, H, N) -> {Seconds, N}  N frames render+readback */
#include <erl_nif.h>
#include <string.h>
#include <stdio.h>
#include <time.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GL/gl.h>
#include <GL/glext.h>

static EGLDisplay dpy = EGL_NO_DISPLAY;
static EGLContext ctx = EGL_NO_CONTEXT;
static GLuint fbo, rb_color, rb_depth;
static int fw = 0, fh = 0;
static PFNGLGENFRAMEBUFFERSPROC GenFramebuffers;
static PFNGLBINDFRAMEBUFFERPROC BindFramebuffer;
static PFNGLGENRENDERBUFFERSPROC GenRenderbuffers;
static PFNGLBINDRENDERBUFFERPROC BindRenderbuffer;
static PFNGLRENDERBUFFERSTORAGEPROC RenderbufferStorage;
static PFNGLFRAMEBUFFERRENDERBUFFERPROC FramebufferRenderbuffer;
static PFNGLCHECKFRAMEBUFFERSTATUSPROC CheckFramebufferStatus;
static ErlNifMutex* mtx;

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
static ERL_NIF_TERM str(ErlNifEnv* env, const char* s) {
    return enif_make_string(env, s ? s : "?", ERL_NIF_LATIN1);
}

/* dirty NIFs run on any dirty thread: make the context current on the
   calling one each time (a GL context is current in one thread at a time) */
static int use(void) {
    return eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, ctx);
}
static void unuse(void) {
    eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
}

static void fbo_size(int w, int h) {
    if (w == fw && h == fh) return;
    BindRenderbuffer(GL_RENDERBUFFER, rb_color);
    RenderbufferStorage(GL_RENDERBUFFER, GL_RGBA8, w, h);
    BindRenderbuffer(GL_RENDERBUFFER, rb_depth);
    RenderbufferStorage(GL_RENDERBUFFER, GL_DEPTH_COMPONENT24, w, h);
    fw = w; fh = h;
}

static ERL_NIF_TERM init(ErlNifEnv* env, int argc, const ERL_NIF_TERM argv[])
{
    (void) argc; (void) argv;
    PFNEGLGETPLATFORMDISPLAYEXTPROC gpd = (PFNEGLGETPLATFORMDISPLAYEXTPROC)
        eglGetProcAddress("eglGetPlatformDisplayEXT");
    EGLint maj, min;
    if (!gpd) return err(env, "no eglGetPlatformDisplayEXT");
    dpy = gpd(EGL_PLATFORM_SURFACELESS_MESA, EGL_DEFAULT_DISPLAY, NULL);
    if (dpy == EGL_NO_DISPLAY || !eglInitialize(dpy, &maj, &min)) return err(env, "eglInitialize");
    if (!eglBindAPI(EGL_OPENGL_API)) return err(env, "eglBindAPI");
    /* no config, no surface: EGL_KHR_no_config_context + surfaceless_context */
    ctx = eglCreateContext(dpy, (EGLConfig) 0, EGL_NO_CONTEXT, NULL);
    if (ctx == EGL_NO_CONTEXT) return err(env, "eglCreateContext");
    if (!use()) return err(env, "eglMakeCurrent");
#define L(v, n) v = (void*) eglGetProcAddress(n)
    L(GenFramebuffers, "glGenFramebuffers"); L(BindFramebuffer, "glBindFramebuffer");
    L(GenRenderbuffers, "glGenRenderbuffers"); L(BindRenderbuffer, "glBindRenderbuffer");
    L(RenderbufferStorage, "glRenderbufferStorage");
    L(FramebufferRenderbuffer, "glFramebufferRenderbuffer");
    L(CheckFramebufferStatus, "glCheckFramebufferStatus");
    GenFramebuffers(1, &fbo); GenRenderbuffers(1, &rb_color); GenRenderbuffers(1, &rb_depth);
    fbo_size(64, 64);
    BindFramebuffer(GL_FRAMEBUFFER, fbo);
    FramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, rb_color);
    FramebufferRenderbuffer(GL_FRAMEBUFFER, GL_DEPTH_ATTACHMENT, GL_RENDERBUFFER, rb_depth);
    GLenum st = CheckFramebufferStatus(GL_FRAMEBUFFER);
    ERL_NIF_TERM m = enif_make_new_map(env);
#define PUT(k, v) enif_make_map_put(env, m, enif_make_atom(env, k), v, &m)
    PUT("egl", enif_make_tuple2(env, enif_make_int(env, maj), enif_make_int(env, min)));
    PUT("gl_version", str(env, (const char*) glGetString(GL_VERSION)));
    PUT("renderer", str(env, (const char*) glGetString(GL_RENDERER)));
    PUT("fbo_complete", enif_make_atom(env, st == GL_FRAMEBUFFER_COMPLETE ? "true" : "false"));
    unuse();
    return m;
}

static void draw(int w, int h, double angle) {
    fbo_size(w, h);
    BindFramebuffer(GL_FRAMEBUFFER, fbo);
    glViewport(0, 0, w, h);
    glClearColor(0.12f, 0.13f, 0.16f, 1.0f);
    glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT);
    glEnable(GL_DEPTH_TEST);
    glMatrixMode(GL_PROJECTION); glLoadIdentity();
    glFrustum(-1.0 * w / h, 1.0 * w / h, -1, 1, 2, 10);
    glMatrixMode(GL_MODELVIEW); glLoadIdentity();
    glTranslatef(0, 0, -4); glRotatef(angle, 0.3f, 1, 0);
    glBegin(GL_TRIANGLES);   /* a tetrahedron, one colour per face */
    static const float v[4][3] = {{1,1,1},{-1,-1,1},{-1,1,-1},{1,-1,-1}};
    static const int f[4][3] = {{0,1,2},{0,3,1},{0,2,3},{1,3,2}};
    static const float c[4][3] = {{1,.3f,.3f},{.3f,1,.3f},{.3f,.5f,1},{1,.9f,.3f}};
    for (int i = 0; i < 4; i++) {
        glColor3fv(c[i]);
        for (int j = 0; j < 3; j++) glVertex3fv(v[f[i][j]]);
    }
    glEnd();
}

static void read_top_first(int w, int h, unsigned char* out) {
    glPixelStorei(GL_PACK_ALIGNMENT, 1);
    glReadPixels(0, 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE, out);
    /* GL rows are bottom first */
    size_t row = (size_t) w * 4;
    unsigned char tmp[row];
    for (int y = 0; y < h / 2; y++) {
        memcpy(tmp, out + y * row, row);
        memcpy(out + y * row, out + (h - 1 - y) * row, row);
        memcpy(out + (h - 1 - y) * row, tmp, row);
    }
}

static ERL_NIF_TERM render(ErlNifEnv* env, int argc, const ERL_NIF_TERM argv[])
{
    int w, h; double a;
    ERL_NIF_TERM bin;
    (void) argc;
    if (!enif_get_int(env, argv[0], &w) || !enif_get_int(env, argv[1], &h) ||
        !enif_get_double(env, argv[2], &a) || w <= 0 || h <= 0 || w > 4096 || h > 4096)
        return enif_make_badarg(env);
    unsigned char* p = enif_make_new_binary(env, (size_t) w * h * 4, &bin);
    enif_mutex_lock(mtx);
    if (!use()) { enif_mutex_unlock(mtx); return err(env, "eglMakeCurrent"); }
    draw(w, h, a);
    read_top_first(w, h, p);
    unuse();
    enif_mutex_unlock(mtx);
    return bin;
}

static ERL_NIF_TERM bench(ErlNifEnv* env, int argc, const ERL_NIF_TERM argv[])
{
    int w, h, n;
    (void) argc;
    if (!enif_get_int(env, argv[0], &w) || !enif_get_int(env, argv[1], &h) ||
        !enif_get_int(env, argv[2], &n))
        return enif_make_badarg(env);
    unsigned char* p = enif_alloc((size_t) w * h * 4);
    enif_mutex_lock(mtx);
    use();
    double t0 = now();
    for (int i = 0; i < n; i++) { draw(w, h, i * 3.0); read_top_first(w, h, p); }
    double t = now() - t0;
    unuse();
    enif_mutex_unlock(mtx);
    enif_free(p);
    return enif_make_tuple2(env, enif_make_double(env, t), enif_make_int(env, n));
}

static int load(ErlNifEnv* env, void** priv, ERL_NIF_TERM info) {
    (void) env; (void) priv; (void) info;
    mtx = enif_mutex_create("eglnone");
    return 0;
}

static ErlNifFunc funcs[] = {
    { "init",   0, init,   ERL_NIF_DIRTY_JOB_CPU_BOUND },
    { "render", 3, render, ERL_NIF_DIRTY_JOB_CPU_BOUND },
    { "bench",  3, bench,  ERL_NIF_DIRTY_JOB_CPU_BOUND }
};
ERL_NIF_INIT(eglnone, funcs, load, NULL, NULL, NULL)
