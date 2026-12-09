%%% Test: OpenGL with EGL on the wl_surface of an epx window (Wayland
%%% backend), see PORTING.md, "Wayland".
%%%
%%%   make -C test/wlgl run      (or: erl -pa ../../../epx/ebin -pa . -eval 'wlgl:test().')
%%%
%%% Opens a 480x320 window that shows red, green, blue for 1 s each and
%%% prints EGL/GL versions, frames, fps, failed swaps and the last pixel
%%% read back before a swap.
-module(wlgl).
-export([run/5, test/0, test/1]).
-on_load(init/0).
init() -> erlang:load_nif(filename:join(filename:dirname(code:which(?MODULE)), "wlgl_nif"), 0).
run(_D, _S, _W, _H, _Secs) -> erlang:nif_error(not_loaded).

test() -> test(6.0).

test(Secs) ->
    os:putenv("EPX_BACKEND", "wayland"),
    application:ensure_all_started(epx),
    io:format("epx backend: ~p~n", [epx_backend:default()]),
    W = 480, H = 320,
    Win = epx:window_create(100, 100, W, H, [key_press]),
    epx:window_attach(Win),
    epx:window_adjust(Win, [{name, "wlgl test"}]),
    Surf = wait(fun() -> epx:window_info(Win, window) end, 100),
    Dpy = epx:window_info(Win, display),
    io:format("wl_display ~w  wl_surface ~w~n", [Dpy, Surf]),
    R = run(Dpy, Surf, W, H, float(Secs)),
    io:format("~p~n", [R]),
    timer:sleep(1500),
    halt(0).

wait(_F, 0) -> error(no_surface);
wait(F, N) ->
    case F() of
        <<0:64>> -> timer:sleep(20), wait(F, N - 1);
        B when is_binary(B) -> B;
        _ -> timer:sleep(20), wait(F, N - 1)
    end.
