%%% Test: OpenGL with no window system (EGL surfaceless), rendered into an
%%% FBO, read back into epx pixmaps and saved as PNG. Runs without
%%% DISPLAY and WAYLAND_DISPLAY, epx with the "none" backend. See
%%% PORTING.md.
%%%
%%%   make -C test/eglnone run     writes eglnone.png here, prints the
%%%                                time per 640x480 frame with read back
-module(eglnone).
-export([init/0, render/3, bench/3, test/1]).
-on_load(load/0).
load() -> erlang:load_nif(filename:join(filename:dirname(code:which(?MODULE)), "eglnone_nif"), 0).
init() -> erlang:nif_error(not_loaded).
render(_W, _H, _A) -> erlang:nif_error(not_loaded).
bench(_W, _H, _N) -> erlang:nif_error(not_loaded).

test([Dir]) ->
    os:putenv("EPX_BACKEND", "none"),
    application:ensure_all_started(epx),
    io:format("DISPLAY=~p WAYLAND_DISPLAY=~p epx backends ~p~n",
              [os:getenv("DISPLAY"), os:getenv("WAYLAND_DISPLAY"), epx:backend_list()]),
    io:format("~p~n", [init()]),
    W = 320, H = 240,
    %% four frames into one epx pixmap (2x2), saved as PNG
    Sheet = epx:pixmap_create(2 * W, 2 * H, rgb),
    [begin
         Rgba = render(W, H, float(A)),
         P = epx:pixmap_create(W, H, rgb),
         epx:pixmap_put_pixels(P, 0, 0, W, H, rgba, Rgba),
         epx:pixmap_copy_area(P, Sheet, 0, 0, X, Y, W, H, [])
     end || {A, X, Y} <- [{0, 0, 0}, {30, W, 0}, {60, 0, H}, {90, W, H}]],
    File = filename:join(Dir, "eglnone.png"),
    io:format("png ~p ~s~n", [epx_image_png:write_file(File, Sheet), File]),
    {T, N} = bench(640, 480, 300),
    io:format("640x480 render + readback: ~.2f ms/frame (~w frames)~n", [T * 1000 / N, N]),
    halt(0).
