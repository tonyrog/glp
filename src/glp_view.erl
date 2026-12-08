%%% @doc Simple 3ds viewer
%%%
%%%   glp_view:show("/home/tony/3DS/teapot.3ds").
%%%   glp_view:show(File, #{seconds => 10, view => {Azim, Elev},
%%%                         spin => DegPerSec,
%%%                         hide => [NodeName],
%%%                         animate => fun(NodeName, T) -> Matrix | identity end}).
%%%   glp_view:snapshot(File, "out.png", Opts).
-module(glp_view).
-export([show/1, show/2, snapshot/3]).

-include("../include/gl.hrl").

-define(W, 800).
-define(H, 600).

show(File) -> show(File, #{}).

show(File, Opts) ->
    {ok, Ctx} = glp:create_context(#{width => ?W, height => ?H,
                                     title => filename:basename(File),
                                     swap_interval => 1}),
    glp:make_current(Ctx),
    {ok, Model} = glp_model:load(File),
    print_info(Model),
    setup(?W, ?H),
    T0 = erlang:monotonic_time(millisecond),
    loop(Ctx, Model, Opts, T0, ?W, ?H),
    glp:close(Ctx).

snapshot(File, Png, Opts) ->
    {ok, Ctx} = glp:create_context(#{width => ?W, height => ?H, debug => true,
                                     title => filename:basename(File)}),
    glp:make_current(Ctx),
    {ok, Model} = glp_model:load(File),
    setup(?W, ?H),
    frame(Model, Opts, maps:get(t, Opts, 0.0), ?W, ?H),
    Pixels = glp:readPixels(0, 0, ?W, ?H, ?GL_RGB, ?GL_UNSIGNED_BYTE),
    glp:swapBuffers(),
    ok = glp_demo:write_png(Png, ?W, ?H, Pixels),
    Errors = flush_errors(),
    glp:close(Ctx),
    {ok, Errors}.

print_info(Model) ->
    Info = glp_model:info(Model),
    io:format("objects: ~p~nnodes: ~p~n",
              [[N || {N, _, _} <- maps:get(objects, Info)],
               [{Id, N, P} || {Id, N, P} <- maps:get(nodes, Info)]]),
    [io:format("warning: ~s~n", [W]) || W <- maps:get(warnings, Info)].

flush_errors() ->
    receive {glp_error, _, Op, Code} -> [{Op, Code} | flush_errors()]
    after 0 -> []
    end.

loop(Ctx, Model, Opts, T0, W, H) ->
    T = (erlang:monotonic_time(millisecond) - T0) / 1000,
    glp:frame(Ctx, fun() -> frame(Model, Opts, T, W, H) end),
    case events(W, H) of
        quit -> ok;
        {W1, H1} ->
            case maps:get(seconds, Opts, infinity) of
                S when S =/= infinity, T >= S -> ok;
                _ -> loop(Ctx, Model, Opts, T0, W1, H1)
            end
    end.

events(W, H) ->
    receive
        {glp_event, _, close} -> quit;
        {glp_event, _, {key, _, K}} when K =:= <<"Escape">>; K =:= <<"q">> -> quit;
        {glp_event, _, {resize, W1, H1}} -> setup(W1, H1), events(W1, H1);
        {glp_event, _, _} -> events(W, H)
    after 0 -> {W, H}
    end.

setup(W, H) ->
    glp:viewport(0, 0, W, H),
    glp:exec([{enable, ?GL_DEPTH_TEST}, {enable, ?GL_LIGHTING},
              {enable, ?GL_LIGHT0}, {enable, ?GL_LIGHT1},
              {enable, ?GL_NORMALIZE}, {disable, ?GL_CULL_FACE},
              {lightModelfv, ?GL_LIGHT_MODEL_TWO_SIDE, {1.0}},
              {lightModelfv, ?GL_LIGHT_MODEL_AMBIENT, {0.25, 0.25, 0.25, 1.0}},
              {lightfv, ?GL_LIGHT0, ?GL_DIFFUSE, {0.8, 0.8, 0.8, 1.0}},
              {lightfv, ?GL_LIGHT0, ?GL_SPECULAR, {0.6, 0.6, 0.6, 1.0}},
              {lightfv, ?GL_LIGHT1, ?GL_DIFFUSE, {0.35, 0.35, 0.4, 1.0}},
              {enableClientState, ?GL_VERTEX_ARRAY},
              {enableClientState, ?GL_NORMAL_ARRAY}]).

frame(Model, Opts, T, W, H) ->
    Hide = maps:get(hide, Opts, []),
    {{X0, Y0, Z0}, {X1, Y1, Z1}} = glp_model:bbox(Model, Hide),
    {CX, CY, CZ} = {(X0 + X1) / 2, (Y0 + Y1) / 2, (Z0 + Z1) / 2},
    R = max(1.0e-3, 0.5 * math:sqrt((X1 - X0) * (X1 - X0) + (Y1 - Y0) * (Y1 - Y0)
                                    + (Z1 - Z0) * (Z1 - Z0))),
    D = R * 2.4,
    A = W / max(1, H),
    {Azim0, Elev} = maps:get(view, Opts, {30.0, 25.0}),
    Azim = Azim0 + maps:get(spin, Opts, 20.0) * T,
    Animate = maps:get(animate, Opts, fun(_, _) -> identity end),
    {Start, End} = maps:get(frames, maps:get(m3, Model)),
    Frame = Start + (End - Start) * frac(T / 4),
    glp:exec([{clearColor, 0.12, 0.13, 0.16, 1.0},
              {clear, ?GL_COLOR_BUFFER_BIT bor ?GL_DEPTH_BUFFER_BIT},
              {matrixMode, ?GL_PROJECTION}, {loadIdentity},
              {frustum, -0.5 * A * D * 0.05, 0.5 * A * D * 0.05,
               -0.5 * D * 0.05, 0.5 * D * 0.05, D * 0.05, D + 4 * R},
              {matrixMode, ?GL_MODELVIEW}, {loadIdentity},
              %% lights in eye space
              {lightfv, ?GL_LIGHT0, ?GL_POSITION, {0.4, 0.6, 1.0, 0.0}},
              {lightfv, ?GL_LIGHT1, ?GL_POSITION, {-0.6, -0.3, 0.4, 0.0}},
              {translatef, 0.0, 0.0, -D},
              {rotatef, Elev, 1.0, 0.0, 0.0},
              {rotatef, -90.0, 1.0, 0.0, 0.0},       %% 3ds is Z up
              {rotatef, -Azim, 0.0, 0.0, 1.0},
              {translatef, -CX, -CY, -CZ},
              glp_model:render(Model, #{frame => Frame, hide => Hide,
                                        override => fun(N, _F) -> Animate(N, T) end})]).

frac(X) -> X - math:floor(X).
