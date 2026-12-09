%%% Test: glp's own wayland subsurface on another toolkit's surface (an
%%% epx window here; a wx panel in glp_wx), see PORTING.md, "glp in a wx
%%% window".  make -C test/wlsub run   (a wayland session)
-module(wlsub).
-export([run/0]).
-include_lib("wx/include/gl.hrl").
%% glp's own subsurface on an epx (wayland) window: the path glp uses
%% for a wx window when wxGTK runs on wayland
run() ->
    os:putenv("EPX_BACKEND", "wayland"),
    application:ensure_all_started(epx),
    io:format("epx backend: ~p~n", [epx_backend:default()]),
    W = 480, H = 320,
    Win = epx:window_create(100, 100, W, H, []),
    epx:window_attach(Win),
    epx:window_adjust(Win, [{name, "wlsub test"}]),
    Pix = epx:pixmap_create(W, H, argb),
    epx:pixmap_fill(Pix, {255, 200, 200, 200}),
    epx:pixmap_attach(Pix),
    epx:pixmap_draw(Pix, Win, 0, 0, 0, 0, W, H),
    epx:sync(Pix, Win),
    <<Surf:64/native>> = wait(fun() -> epx:window_info(Win, window) end, 100),
    <<Dpy:64/native>> = epx:window_info(Win, display),
    {ok, Ctx} = glp:create_context(#{wayland_sub => {Dpy, Surf, 60, 40, 1},
                                     width => 240, height => 160}),
    %% a new subsurface shows at the parent's next commit
    epx:pixmap_draw(Pix, Win, 0, 0, 0, 0, W, H),
    epx:sync(Pix, Win),
    glp:make_current(Ctx),
    io:format("glp GL: ~s~n", [glp:getString(?GL_VERSION)]),
    {N1, F1} = loop(240, 160, 2000),
    io:format("at (60,40): ~w frames ~.1f fps~n", [N1, F1]),
    glp:moveSurface(200, 120),
    epx:pixmap_draw(Pix, Win, 0, 0, 0, 0, W, H),   % parent commit applies the move
    epx:sync(Pix, Win),
    {N2, F2} = loop(240, 160, 2000),
    io:format("at (200,120): ~w frames ~.1f fps~n", [N2, F2]),
    glp:close(Ctx),
    receive {glp_event, _, destroyed} -> io:format("closed~n") after 1000 -> io:format("no destroyed event~n") end,
    timer:sleep(300),
    halt(0).

loop(W, H, Ms) ->
    T0 = erlang:monotonic_time(millisecond),
    N = loop(W, H, Ms, 0, T0),
    {N, N * 1000 / (erlang:monotonic_time(millisecond) - T0)}.
loop(W, H, Ms, N, T0) ->
    case erlang:monotonic_time(millisecond) - T0 > Ms of
        true -> N;
        false ->
            glp:exec([{viewport, 0, 0, W, H},
                      {clearColor, 0.1, 0.1, 0.3, 1.0}, {clear, ?GL_COLOR_BUFFER_BIT},
                      {matrixMode, ?GL_MODELVIEW}, loadIdentity, {rotatef, N * 2.0, 0.0, 0.0, 1.0},
                      {'begin', ?GL_TRIANGLES},
                      {color3f, 1.0, 0.0, 0.0}, {vertex2f, 0.0, 0.8},
                      {color3f, 0.0, 1.0, 0.0}, {vertex2f, -0.7, -0.5},
                      {color3f, 0.0, 0.0, 1.0}, {vertex2f, 0.7, -0.5},
                      'end']),
            glp:swapBuffers(),
            0 = glp:getError(),
            loop(W, H, Ms, N + 1, T0)
    end.

wait(_F, 0) -> error(no_surface);
wait(F, N) ->
    case F() of
        <<0:64>> -> timer:sleep(20), wait(F, N - 1);
        B when is_binary(B) -> B;
        _ -> timer:sleep(20), wait(F, N - 1)
    end.
