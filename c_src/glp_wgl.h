/*
 * glp_wgl.h  -  the Windows (WGL) side of glp_nif.c, included by it.
 *
 * Same functions as the X11 side, so the rest of glp_nif.c is shared:
 *   load_libs        opengl32.dll with LoadLibrary, GL 1.1 by GetProcAddress
 *   ctx_init_x       WGL context on a window: someone's HWND (epx, wx)
 *                    or a window of our own, made by the GL thread
 *   ctx_cleanup_x    the opposite
 *   handle_x_events  messages of our own window, as glp_event messages
 *   ctx_wait         sleep until woken or a window message arrives
 * Everything above GL 1.1 comes from wglGetProcAddress, which needs a
 * current context: the first context loads them (as wx does,
 * egl_impl.c), before create_context returns.
 */

static HMODULE gl_dll = NULL;

typedef HGLRC (WINAPI *wglCreateContext_t)(HDC);
typedef BOOL  (WINAPI *wglMakeCurrent_t)(HDC, HGLRC);
typedef BOOL  (WINAPI *wglDeleteContext_t)(HGLRC);
typedef PROC  (WINAPI *wglGetProcAddress_t)(LPCSTR);
typedef BOOL  (WINAPI *wglSwapIntervalEXT_t)(int);

static wglCreateContext_t  wf_wglCreateContext;
static wglMakeCurrent_t    wf_wglMakeCurrent;
static wglDeleteContext_t  wf_wglDeleteContext;
static wglGetProcAddress_t wf_wglGetProcAddress;

static ErlNifMutex* wgl_mtx;
static int wgl_ext_loaded = 0;

static void load_libs(void)
{
    int i;
    if ((gl_dll = LoadLibraryA("opengl32.dll")) == NULL) {
        snprintf(dl_error, sizeof(dl_error), "cannot load opengl32.dll (%lu)",
                 (unsigned long) GetLastError());
        return;
    }
    wf_wglCreateContext = (wglCreateContext_t)
        (void*) GetProcAddress(gl_dll, "wglCreateContext");
    wf_wglMakeCurrent = (wglMakeCurrent_t)
        (void*) GetProcAddress(gl_dll, "wglMakeCurrent");
    wf_wglDeleteContext = (wglDeleteContext_t)
        (void*) GetProcAddress(gl_dll, "wglDeleteContext");
    wf_wglGetProcAddress = (wglGetProcAddress_t)
        (void*) GetProcAddress(gl_dll, "wglGetProcAddress");
    if (!wf_wglCreateContext || !wf_wglMakeCurrent || !wf_wglDeleteContext ||
        !wf_wglGetProcAddress) {
        snprintf(dl_error, sizeof(dl_error), "opengl32.dll: no WGL");
        FreeLibrary(gl_dll);
        gl_dll = NULL;
        return;
    }
    for (i = 0; gl_tab[i].name; i++)
        *gl_tab[i].fp = (void*) GetProcAddress(gl_dll, gl_tab[i].name);
    gl_handle = (void*) gl_dll;
}

/* with a current context: the rest of the API (once, for all contexts) */
static void wgl_load_ext(void)
{
    int i;
    enif_mutex_lock(wgl_mtx);
    if (!wgl_ext_loaded) {
        for (i = 0; gl_tab[i].name; i++) {
            if (*gl_tab[i].fp == NULL) {
                PROC p = wf_wglGetProcAddress(gl_tab[i].name);
                /* some drivers return small integers for "no" */
                if ((intptr_t) p > 3 || (intptr_t) p < -1)
                    *gl_tab[i].fp = (void*) p;
            }
        }
        wgl_ext_loaded = 1;
    }
    enif_mutex_unlock(wgl_mtx);
}

static LRESULT CALLBACK wgl_wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp);

static const char* wgl_class(void)
{
    static ATOM cls = 0;
    if (!cls) {
        WNDCLASSEXA wc;
        memset(&wc, 0, sizeof(wc));
        wc.cbSize = sizeof(wc);
        wc.style = CS_OWNDC | CS_HREDRAW | CS_VREDRAW;
        wc.lpfnWndProc = wgl_wndproc;
        wc.hInstance = GetModuleHandleA(NULL);
        wc.hCursor = LoadCursor(NULL, IDC_ARROW);
        wc.lpszClassName = "glp_wgl";
        cls = RegisterClassExA(&wc);
    }
    return "glp_wgl";
}

static int wgl_pixel_format(ctx_t* c)
{
    PIXELFORMATDESCRIPTOR pfd;
    int pf = GetPixelFormat(c->hdc);
    if (pf > 0) return 0;       /* set already (wx's canvas): keep it */
    memset(&pfd, 0, sizeof(pfd));
    pfd.nSize = sizeof(pfd);
    pfd.nVersion = 1;
    pfd.dwFlags = PFD_DRAW_TO_WINDOW | PFD_SUPPORT_OPENGL | PFD_DOUBLEBUFFER;
    pfd.iPixelType = PFD_TYPE_RGBA;
    pfd.cColorBits = 32;
    pfd.cDepthBits = 24;
    pfd.cStencilBits = 8;
    pfd.iLayerType = PFD_MAIN_PLANE;
    if ((pf = ChoosePixelFormat(c->hdc, &pfd)) == 0)
        return ctx_fail(c, "ChoosePixelFormat failed");
    if (!SetPixelFormat(c->hdc, pf, &pfd))
        return ctx_fail(c, "SetPixelFormat failed");
    return 0;
}

static int ctx_init_x(ctx_t* c)
{
    RECT r;
    if (!gl_handle)
        return ctx_fail(c, "opengl32.dll not loaded");
    if (c->foreign) {
        c->hwnd = (HWND) (uintptr_t) c->foreign;
        if (!IsWindow(c->hwnd))
            return ctx_fail(c, "bad window");
    }
    else {
        DWORD style = WS_OVERLAPPEDWINDOW;
        RECT wr = { 0, 0, c->width, c->height };
        AdjustWindowRect(&wr, style, FALSE);
        c->hwnd = CreateWindowExA(0, wgl_class(),
                                  c->title[0] ? c->title : "glp", style,
                                  CW_USEDEFAULT, CW_USEDEFAULT,
                                  wr.right - wr.left, wr.bottom - wr.top,
                                  NULL, NULL, GetModuleHandleA(NULL), NULL);
        if (!c->hwnd)
            return ctx_fail(c, "cannot create window");
        SetWindowLongPtrA(c->hwnd, GWLP_USERDATA, (LONG_PTR) c);
        c->own_window = 1;
    }
    /* a DC of a window of another thread is fine for GL; it is released
       by this thread, the one that got it */
    if ((c->hdc = GetDC(c->hwnd)) == NULL)
        return ctx_fail(c, "GetDC failed");
    if (wgl_pixel_format(c) < 0)
        return -1;
    if ((c->hglrc = wf_wglCreateContext(c->hdc)) == NULL)
        return ctx_fail(c, "wglCreateContext failed");
    if (!wf_wglMakeCurrent(c->hdc, c->hglrc))
        return ctx_fail(c, "wglMakeCurrent failed");
    wgl_load_ext();
    if (c->swap_interval >= 0) {
        wglSwapIntervalEXT_t si = (wglSwapIntervalEXT_t)
            (void*) wf_wglGetProcAddress("wglSwapIntervalEXT");
        if (si) si(c->swap_interval);
    }
    if (GetClientRect(c->hwnd, &r) && r.right > 0) {
        c->width = r.right;
        c->height = r.bottom;
    }
    if (c->own_window && !c->hidden) {
        ShowWindow(c->hwnd, SW_SHOWNORMAL);
        UpdateWindow(c->hwnd);
    }
    return 0;
}

static int ctx_init_egl(ctx_t* c)
{
    return ctx_fail(c, "no EGL on Windows");
}

static void ctx_cleanup_x(ctx_t* c)
{
    int i;
    for (i = 0; i < 4; i++) ctx_hold(c, i, NULL);
    if (c->hglrc) {
        wf_wglMakeCurrent(NULL, NULL);
        wf_wglDeleteContext(c->hglrc);
        c->hglrc = NULL;
    }
    if (c->hdc) ReleaseDC(c->hwnd, c->hdc);
    c->hdc = NULL;
    if (c->own_window && c->hwnd) {
        SetWindowLongPtrA(c->hwnd, GWLP_USERDATA, 0);
        DestroyWindow(c->hwnd);
    }
    c->hwnd = NULL;
}

static void wgl_swap(ctx_t* c)
{
    if (c->hdc) SwapBuffers(c->hdc);
}

static ERL_NIF_TERM wgl_key_name(ErlNifEnv* E, WPARAM vk)
{
    char name[64];
    UINT sc = MapVirtualKeyA((UINT) vk, MAPVK_VK_TO_VSC);
    if (vk >= 'A' && vk <= 'Z') {                  /* as X: lower case */
        name[0] = (char) (vk - 'A' + 'a'); name[1] = 0;
    }
    else if (vk == VK_ESCAPE) strcpy(name, "Escape");
    else if (vk == VK_SPACE)  strcpy(name, "space");
    else if (vk == VK_NEXT)   strcpy(name, "Next");
    else if (vk == VK_PRIOR)  strcpy(name, "Prior");
    else if (GetKeyNameTextA((LONG) (sc << 16), name, sizeof(name)) <= 0)
        snprintf(name, sizeof(name), "vk%u", (unsigned) vk);
    return make_cstr(E, name);
}

static LRESULT CALLBACK wgl_wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    ctx_t* c = (ctx_t*) GetWindowLongPtrA(hwnd, GWLP_USERDATA);
    ErlNifEnv* E;
    int button = 0;
    if (!c) return DefWindowProcA(hwnd, msg, wp, lp);
    switch (msg) {
    case WM_CLOSE:              /* as X: tell, do not destroy */
        E = enif_alloc_env();
        send_event(c, E, ATOM(close));
        enif_free_env(E);
        return 0;
    case WM_SIZE: {
        int w = LOWORD(lp), h = HIWORD(lp);
        if (w > 0 && h > 0 && (w != c->width || h != c->height)) {
            c->width = w;
            c->height = h;
            E = enif_alloc_env();
            send_event(c, E, enif_make_tuple3(E, ATOM(resize),
                                              enif_make_int(E, w),
                                              enif_make_int(E, h)));
            enif_free_env(E);
        }
        return 0;
    }
    case WM_ERASEBKGND:
        return 1;               /* GL paints all of it */
    case WM_PAINT:
        ValidateRect(hwnd, NULL);
        E = enif_alloc_env();
        send_event(c, E, ATOM(expose));
        enif_free_env(E);
        return 0;
    case WM_KEYDOWN:
        E = enif_alloc_env();
        send_event(c, E, enif_make_tuple3(E, ATOM(key),
                                          enif_make_uint(E, (unsigned) wp),
                                          wgl_key_name(E, wp)));
        enif_free_env(E);
        return 0;
    case WM_LBUTTONDOWN: button = 1; break;
    case WM_MBUTTONDOWN: button = 2; break;
    case WM_RBUTTONDOWN: button = 3; break;
    case WM_MOUSEWHEEL:         /* as X: buttons 4 (up) and 5 (down) */
        button = GET_WHEEL_DELTA_WPARAM(wp) > 0 ? 4 : 5;
        {   /* wheel positions are in screen coordinates */
            POINT p = { (short) LOWORD(lp), (short) HIWORD(lp) };
            ScreenToClient(hwnd, &p);
            lp = MAKELPARAM(p.x, p.y);
        }
        break;
    default:
        return DefWindowProcA(hwnd, msg, wp, lp);
    }
    E = enif_alloc_env();
    send_event(c, E, enif_make_tuple4(E, ATOM(button),
                                      enif_make_int(E, button),
                                      enif_make_int(E, (short) LOWORD(lp)),
                                      enif_make_int(E, (short) HIWORD(lp))));
    enif_free_env(E);
    return 0;
}

/* the messages of our own window (it belongs to this thread) */
static void handle_x_events(ctx_t* c)
{
    MSG m;
    (void) c;
    while (PeekMessageA(&m, NULL, 0, 0, PM_REMOVE)) {
        TranslateMessage(&m);
        DispatchMessageA(&m);
    }
}

/* until ctx_wake, or a message for a window of this thread */
static void ctx_wait(ctx_t* c)
{
    MsgWaitForMultipleObjects(1, &c->wake, FALSE, INFINITE, QS_ALLINPUT);
}

static void ctx_wake(ctx_t* c)
{
    SetEvent(c->wake);
}

static unsigned __stdcall wgl_thread(void* arg)
{
    ctx_main(arg);
    return 0;
}

static int start_thread(ctx_t* c)
{
    uintptr_t h = _beginthreadex(NULL, 0, wgl_thread, c, 0, NULL);
    if (h == 0) return -1;
    CloseHandle((HANDLE) h);    /* detached */
    return 0;
}
