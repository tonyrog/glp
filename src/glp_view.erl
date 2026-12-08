%%% @doc 3ds viewer
%%%
%%%   glp_view:show("/home/tony/3DS/teapot.3ds").
%%%   glp_view:show(File, Opts).
%%%   erl -pa ebin -run glp_view main /home/tony/3DS/clock-gauge.3ds
%%%   glp_view:snapshot(File, "out.png", Opts).
%%%
%%% Opts (all optional):
%%%   seconds => S            quit after S seconds
%%%   view    => {Azim, Elev} start camera angles (degrees)
%%%   spin    => DegPerSec    auto rotation, 0 = off (default 20)
%%%   hide    => [NodeName]
%%%   animate => fun(NodeName, T) -> Matrix | identity end
%%%              (default: gauge needles swing, clock hands turn)
%%%   t       => T            time for snapshot/3
%%%   texture_path => [Dir]   where to look for texture maps after the
%%%                           model's own directory
%%%   window  => epx | glp    window system (default epx, glp = the
%%%                           prototype's own X window, keys only)
%%%
%%% Mouse: left drag orbit, right/middle drag pan, wheel zoom.
%%% Keys:  see help/0, printed at start.
%%% The viewer process also takes {glp_view, Event}, Event as the
%%% internal events below, e.g. Pid ! {glp_view, {key, $w}}.
-module(glp_view).
-export([show/1, show/2, main/1, snapshot/3, help/0]).
-export([needles/2]).
%% for embedding (e.g. offscreen in an epxw window), see glp_epxw
-export([load/2, setup/2, scene/1, input/2, tick/2, free/1]).

-include("../include/gl.hrl").

-define(W, 900).
-define(H, 700).
-define(TAN, 0.42).                     %% tan(half vertical fov)

help() ->
    io:format(
      "mouse  left drag: orbit   right/middle drag: pan   wheel: zoom~n"
      "space  pause/resume       t  auto spin on/off      r  reset view~n"
      "w      wireframe          g  grid                  b  bounding box~n"
      "o / i  solo next/prev object                       a  all objects~n"
      "m      needle animation   n / p  next/prev file in the directory~n"
      "c      save PNG           h  this help             q / Esc  quit~n").

main([File | _]) ->
    show(File),
    halt(0);
main([]) ->
    io:format("usage: glp_view main File.3ds~n"),
    halt(1).

show(File) -> show(File, #{}).

show(File, Opts) ->
    {Ctx, Win} = open_window(File, maps:get(window, Opts, epx)),
    glp:make_current(Ctx),
    help(),
    S1 = (initial(Opts))#{ctx => Ctx, win => Win},
    case open(File, S1) of
        {ok, S2} ->
            setup(?W, ?H),
            try loop(S2, now_ms())
            after close_window(Ctx, Win)
            end;
        Error ->
            close_window(Ctx, Win),
            Error
    end.

initial(Opts) ->
    reset_view(#{ctx => undefined, win => undefined, opts => Opts,
                 w => ?W, h => ?H, t => maps:get(t, Opts, 0.0), paused => false,
                 spin => maps:get(spin, Opts, 20.0) /= 0,
                 wire => false, grid => maps:get(grid, Opts, true), box => false,
                 needles => true, drag => none,
                 fps => {now_ms(), 0, 0.0}}).

%% ---------------------------------------------------------------------
%% embedding API: the caller owns the context and the drawable
%%
%%   {ok, V} = glp_view:load(File, Opts),     % current glp context
%%   glp_view:setup(W, H),                    % GL state, once per context
%%   glp:exec(glp_view:scene(V#{w => W, h => H})),
%%   glp:exec(glp_view:scene(V#{w => W, h => H, sub => {X, Y, SW, SH}})),
%%       renders only the SW x SH part at X,Y (from the top left) of the
%%       W x H image, into a SW x SH viewport
%%   V1 = glp_view:input(Event, V),           % internal events, see event/2
%%   V2 = glp_view:tick(V1, Seconds),         % animation and spin
%% ---------------------------------------------------------------------

load(File, Opts) ->
    open(File, initial(Opts)).

free(V) -> close_model(V).

input(Ev, V) ->
    case event(Ev, V) of
        quit -> V;
        V1 -> V1
    end.

tick(V, Dt) -> advance(V, Dt).

%% ---------------------------------------------------------------------
%% window: epx makes the window and delivers the input events, glp only
%% puts a GL context on it
%% ---------------------------------------------------------------------

open_window(File, epx) ->
    epx:start(),
    %% the buttons must be listed: with only wheel in the mask epx lets
    %% the wheel through and drops left/middle/right (and drag motion)
    Win = epx:window_create(60, 60, ?W, ?H,
                            [key_press, button_press, button_release, motion,
                             left, middle, right, wheel, resize]),
    epx:window_attach(Win),
    %% GL redraws the whole window: no X background, or every resize
    %% (and the time before the first frame) flashes white
    epx:window_adjust(Win, [{name, filename:basename(File)}, {background, none}]),
    Xid = wait_xid(Win, 100),
    {ok, Ctx} = glp:create_context(#{window => Xid, swap_interval => 1}),
    blank(Ctx),
    {Ctx, Win};
open_window(File, glp) ->
    {ok, Ctx} = glp:create_context(#{width => ?W, height => ?H,
                                     title => filename:basename(File),
                                     swap_interval => 1}),
    blank(Ctx),
    {Ctx, undefined}.

%% a first, empty frame in the background colour while the model loads
blank(Ctx) ->
    glp:with(Ctx, fun() ->
                          glp:exec([{clearColor, 0.12, 0.13, 0.16, 1.0},
                                    {clear, ?GL_COLOR_BUFFER_BIT}]),
                          glp:swapBuffers()
                  end).

%% the backend creates the X window asynchronously
wait_xid(_Win, 0) -> error(no_window);
wait_xid(Win, N) ->
    case epx:window_info(Win, window) of
        <<0:64>> -> timer:sleep(20), wait_xid(Win, N - 1);
        Bin when is_binary(Bin) -> Bin;
        _ -> timer:sleep(20), wait_xid(Win, N - 1)
    end.

close_window(Ctx, undefined) ->
    glp:release_current(), glp:close(Ctx);
close_window(Ctx, Win) ->
    glp:release_current(), glp:close(Ctx),
    %% let the GL thread let go of the window before epx destroys it
    receive {glp_event, _, destroyed} -> ok after 2000 -> ok end,
    epx:window_detach(Win).

set_title(#{win := undefined}, _Title) -> ok;
set_title(#{win := Win}, Title) -> epx:window_adjust(Win, [{name, Title}]).

snapshot(File, Png, Opts) ->
    {ok, Ctx} = glp:create_context(#{width => ?W, height => ?H, debug => true,
                                     title => filename:basename(File)}),
    glp:make_current(Ctx),
    S0 = (initial(Opts#{spin => 0}))#{ctx => Ctx, paused => true},
    {ok, S} = open(File, S0),
    setup(?W, ?H),
    glp:exec(scene(S)),
    Pixels = glp:readPixels(0, 0, ?W, ?H, ?GL_RGB, ?GL_UNSIGNED_BYTE),
    glp:swapBuffers(),
    ok = glp_demo:write_png(Png, ?W, ?H, Pixels),
    Errors = flush_errors(),
    glp:close(Ctx),
    {ok, Errors}.

%% ---------------------------------------------------------------------
%% model handling
%% ---------------------------------------------------------------------

open(File, S) ->
    TexPath = maps:get(texture_path, maps:get(opts, S), []),
    case glp_model:load(File, #{texture_path => TexPath}) of
        {ok, Model} ->
            print_info(File, Model),
            Info = glp_model:info(Model),
            Objects = [N || {N, _, _} <- maps:get(objects, Info)],
            Tris = lists:sum([C div 3 || #{groups := Gs} <- maps:values(maps:get(gpu, Model)),
                                         #{count := C} <- Gs]),
            S1 = S#{file => File, model => Model, objects => Objects,
                    tris => Tris, solo => none,
                    hide => maps:get(hide, maps:get(opts, S), [])},
            {ok, frame_model(S1)};
        Error ->
            io:format("~s: ~p~n", [File, Error]),
            Error
    end.

close_model(#{model := Model}) -> glp_model:free(Model);
close_model(_) -> ok.

%% next/previous .3ds file in the same directory
step_file(S = #{file := File}, Step) ->
    Dir = filename:dirname(File),
    Files = lists:sort([filename:join(Dir, F) || F <- element(2, file:list_dir(Dir)),
                                                 string:lowercase(filename:extension(F)) =:= ".3ds"]),
    case Files of
        [] -> S;
        _ ->
            I = index_of(File, Files),
            Next = lists:nth((I - 1 + Step + 10 * length(Files)) rem length(Files) + 1, Files),
            close_model(S),
            case open(Next, S) of
                {ok, S1} -> reset_view(S1);
                _ -> S#{file => Next}
            end
    end.

index_of(X, L) -> index_of(X, L, 1).
index_of(_, [], _) -> 1;
index_of(X, [X | _], I) -> I;
index_of(X, [_ | T], I) -> index_of(X, T, I + 1).

print_info(File, Model) ->
    Info = glp_model:info(Model),
    io:format("~s~n  objects: ~ts~n", [File, join([N || {N, _, _} <- maps:get(objects, Info)])]),
    [io:format("  warning: ~s~n", [W]) || W <- maps:get(warnings, Info)],
    ok.

join(Bins) -> lists:join(", ", [string:trim(B) || B <- Bins]).

%% visible objects, bounding box and grid of the current selection
frame_model(S = #{model := Model}) ->
    Hide = hidden(S),
    {{X0, Y0, Z0}, {X1, Y1, Z1}} = Box = glp_model:bbox(Model, Hide),
    C = {(X0 + X1) / 2, (Y0 + Y1) / 2, (Z0 + Z1) / 2},
    R = max(1.0e-3, 0.5 * math:sqrt((X1 - X0) * (X1 - X0) + (Y1 - Y0) * (Y1 - Y0)
                                    + (Z1 - Z0) * (Z1 - Z0))),
    S#{bbox => Box, center => C, radius => R,
       grid_cmds => grid_cmds(C, R, Z0), box_cmds => box_cmds(Box)}.

hidden(#{solo := none, hide := Hide}) -> Hide;
hidden(#{solo := Name, objects := Objects}) -> [N || N <- Objects, N =/= Name].

solo(S = #{objects := []}, _) -> S;
solo(S = #{solo := Cur, objects := Objects}, Step) ->
    N = length(Objects),
    I = case Cur of
            none when Step > 0 -> 1;
            none -> N;
            _ -> (index_of(Cur, Objects) - 1 + Step + N) rem N + 1
        end,
    Name = lists:nth(I, Objects),
    io:format("solo: ~ts~n", [string:trim(Name)]),
    frame_model(S#{solo => Name}).

%% ---------------------------------------------------------------------
%% main loop
%% ---------------------------------------------------------------------

loop(S = #{ctx := Ctx, opts := Opts}, Last) ->
    Now = now_ms(),
    Dt = (Now - Last) / 1000,
    S1 = advance(S, Dt),
    glp:frame(Ctx, fun() -> glp:exec(scene(S1)) end),
    S2 = fps(S1, Now),
    case events(S2) of
        quit -> ok;
        S3 = #{t := T} ->
            case maps:get(seconds, Opts, infinity) of
                Secs when Secs =/= infinity, T >= Secs -> ok;
                _ -> loop(S3, Now)
            end
    end.

advance(S = #{paused := true}, _Dt) -> S;
advance(S = #{t := T, spin := Spin, azim := A, opts := Opts}, Dt) ->
    A1 = case Spin of
             true -> A + maps:get(spin, Opts, 20.0) * Dt;
             false -> A
         end,
    S#{t => T + Dt, azim => A1}.

fps(S = #{fps := {T0, N, Fps}}, Now) when Now - T0 < 500 ->
    S#{fps => {T0, N + 1, Fps}};
fps(S = #{fps := {T0, N, _}}, Now) ->
    Fps = (N + 1) * 1000 / (Now - T0),
    S1 = S#{fps => {Now, 0, Fps}},
    set_title(S1, title(S1)),
    S1.

title(#{file := File, objects := Objs, tris := Tris, fps := {_, _, Fps},
        paused := Paused, solo := Solo}) ->
    unicode:characters_to_list(
      [filename:basename(File),
       io_lib:format("  ~w objects  ~w triangles  ~w fps", [length(Objs), Tris, round(Fps)]),
       [["  solo: ", string:trim(Solo)] || Solo =/= none],
       ["  [paused]" || Paused]]).

events(S = #{win := Win}) ->
    receive
        {epx_event, Win, Ev} -> dispatch(epx_event(Ev), S);
        {glp_event, _, Ev} -> dispatch(glp_event(Ev), S);
        {glp_view, Ev} -> dispatch(Ev, S)      %% remote control, same form
    after 0 -> S
    end.

dispatch(Ev, S) ->
    case event(Ev, S) of
        quit -> quit;
        S1 -> events(S1)
    end.

%% internal events: close | {resize,W,H} | {key,K} | {press,B,X,Y}
%% | {release,X,Y} | {motion,X,Y}, B = left|middle|right|wheel_up|wheel_down
%% K = character code or atom (escape, pageup, pagedown)
epx_event(close) -> close;
epx_event({resize, {W, H, _}}) -> {resize, W, H};
epx_event({key_press, 27, _, _}) -> {key, escape};
epx_event({key_press, Sym, _, _}) -> {key, Sym};
epx_event({button_press, Bs, {X, Y, _}}) -> {press, button(Bs), X, Y};
epx_event({button_release, _, {X, Y, _}}) -> {release, X, Y};
epx_event({motion, _, {X, Y, _}}) -> {motion, X, Y};
epx_event(_) -> ignore.

button(Bs) ->
    hd([B || B <- [wheel_up, wheel_down, left, middle, right],
             lists:member(B, Bs)] ++ [none]).

%% the glp window has no motion events: keys and the wheel only
glp_event(close) -> close;
glp_event({resize, W, H}) -> {resize, W, H};
glp_event({key, _, <<"Escape">>}) -> {key, escape};
glp_event({key, _, <<"space">>}) -> {key, $\s};
glp_event({key, _, <<"Next">>}) -> {key, pagedown};
glp_event({key, _, <<"Prior">>}) -> {key, pageup};
glp_event({key, _, <<C>>}) -> {key, C};
glp_event({button, 4, X, Y}) -> {press, wheel_up, X, Y};
glp_event({button, 5, X, Y}) -> {press, wheel_down, X, Y};
glp_event(_) -> ignore.

event(close, _S) -> quit;
event({resize, W, H}, S) -> setup(W, H), S#{w => W, h => H};
event({key, K}, S) -> key(K, S);
event({press, wheel_up, _, _}, S = #{zoom := Z}) -> S#{zoom => max(0.05, Z * 0.9)};
event({press, wheel_down, _, _}, S = #{zoom := Z}) -> S#{zoom => min(20.0, Z / 0.9)};
event({press, B, X, Y}, S) when B =/= none -> S#{drag => {B, X, Y}, spin => false};
event({release, _, _}, S) -> S#{drag => none};
event({motion, X, Y}, S = #{drag := {B, X0, Y0}}) ->
    drag(B, X - X0, Y - Y0, S#{drag => {B, X, Y}});
event(_, S) -> S.

drag(left, DX, DY, S = #{azim := A, elev := E}) ->
    S#{azim => A + DX * 0.4, elev => max(-89.0, min(89.0, E + DY * 0.4))};
drag(_, DX, DY, S = #{pan := {PX, PY}, h := H, zoom := Z}) ->
    %% one pixel is 2*tan*D/H world units at the orbit centre, D = 2.4*R*Z
    K = 2 * ?TAN * 2.4 * Z / max(1, H),
    S#{pan => {PX + DX * K, PY - DY * K}}.

key(K, _S) when K =:= $q; K =:= escape -> quit;
key($\s, S = #{paused := P}) -> S#{paused => not P};
key($t, S = #{spin := Sp}) -> S#{spin => not Sp};
key($r, S) -> frame_model(reset_view(S#{solo => none}));
key($w, S = #{wire := W}) -> S#{wire => not W};
key($g, S = #{grid := G}) -> S#{grid => not G};
key($b, S = #{box := B}) -> S#{box => not B};
key($m, S = #{needles := N}) -> S#{needles => not N};
key($o, S) -> solo(S, 1);
key($i, S) -> solo(S, -1);
key($a, S) -> frame_model(S#{solo => none});
key(K, S) when K =:= $n; K =:= pagedown -> step_file(S, 1);
key(K, S) when K =:= $p; K =:= pageup -> step_file(S, -1);
key($c, S) -> save_png(S), S;
key($h, S) -> help(), S;
key(_, S) -> S.

reset_view(S = #{opts := Opts}) ->
    {Azim, Elev} = maps:get(view, Opts, {30.0, 25.0}),
    S#{azim => Azim, elev => Elev, zoom => 1.0, pan => {0.0, 0.0}}.

save_png(S = #{file := File, w := W, h := H}) ->
    Png = unique_name(filename:rootname(filename:basename(File)), 1),
    glp:exec(scene(S)),
    Pixels = glp:readPixels(0, 0, W, H, ?GL_RGB, ?GL_UNSIGNED_BYTE),
    ok = glp_demo:write_png(Png, W, H, Pixels),
    io:format("saved ~s~n", [filename:absname(Png)]).

unique_name(Base, N) ->
    Name = lists:flatten(io_lib:format("~s-~w.png", [Base, N])),
    case filelib:is_file(Name) of
        true -> unique_name(Base, N + 1);
        false -> Name
    end.

%% ---------------------------------------------------------------------
%% rendering
%% ---------------------------------------------------------------------

setup(W, H) ->
    glp:viewport(0, 0, W, H),
    glp:exec([{enable, ?GL_DEPTH_TEST}, {enable, ?GL_LIGHTING},
              {enable, ?GL_LIGHT0}, {enable, ?GL_LIGHT1},
              {enable, ?GL_NORMALIZE}, {disable, ?GL_CULL_FACE},
              {enable, ?GL_LINE_SMOOTH},
              {lightModelfv, ?GL_LIGHT_MODEL_TWO_SIDE, {1.0}},
              {lightModelfv, ?GL_LIGHT_MODEL_AMBIENT, {0.25, 0.25, 0.25, 1.0}},
              {lightfv, ?GL_LIGHT0, ?GL_DIFFUSE, {0.8, 0.8, 0.8, 1.0}},
              {lightfv, ?GL_LIGHT0, ?GL_SPECULAR, {0.6, 0.6, 0.6, 1.0}},
              {lightfv, ?GL_LIGHT1, ?GL_DIFFUSE, {0.35, 0.35, 0.4, 1.0}},
              {enableClientState, ?GL_VERTEX_ARRAY},
              {enableClientState, ?GL_NORMAL_ARRAY}]).

scene(S = #{model := Model, t := T, w := W, h := H, center := {CX, CY, CZ},
            radius := R, azim := Azim, elev := Elev, zoom := Zoom,
            pan := {PX, PY}, opts := Opts}) ->
    D = R * 2.4 * Zoom,
    Near = max(R * 0.01, D - 3 * R),
    Far = D + 4 * R,
    A = W / max(1, H),
    Top = Near * ?TAN,
    {L, Rt, B, Tp} = sub_frustum(maps:get(sub, S, none), -Top * A, Top * A, -Top, Top, W, H),
    Animate = animate_fun(S, Opts),
    {Start, End} = maps:get(frames, maps:get(m3, Model)),
    Frame = Start + (End - Start) * frac(T / 4),
    [{clearColor, 0.12, 0.13, 0.16, 1.0},
     {clear, ?GL_COLOR_BUFFER_BIT bor ?GL_DEPTH_BUFFER_BIT},
     {matrixMode, ?GL_PROJECTION}, loadIdentity,
     {frustum, L, Rt, B, Tp, Near, Far},
     {matrixMode, ?GL_MODELVIEW}, loadIdentity,
     %% head lights, in eye space
     {lightfv, ?GL_LIGHT0, ?GL_POSITION, {0.4, 0.6, 1.0, 0.0}},
     {lightfv, ?GL_LIGHT1, ?GL_POSITION, {-0.6, -0.3, 0.4, 0.0}},
     {translatef, PX * R, PY * R, -D},
     {rotatef, Elev, 1.0, 0.0, 0.0},
     {rotatef, -90.0, 1.0, 0.0, 0.0},       %% 3ds is Z up
     {rotatef, -Azim, 0.0, 0.0, 1.0},
     {translatef, -CX, -CY, -CZ},
     overlay(S),
     case maps:get(wire, S) of
         true -> {polygonMode, ?GL_FRONT_AND_BACK, ?GL_LINE};
         false -> []
     end,
     glp_model:render(Model, #{frame => Frame, hide => hidden(S),
                               override => fun(N, _F) -> Animate(N, T) end}),
     {polygonMode, ?GL_FRONT_AND_BACK, ?GL_FILL}].

%% the part {X, Y, SW, SH} (pixels, from the top left) of a W x H image
sub_frustum(none, L, R, B, T, _W, _H) -> {L, R, B, T};
sub_frustum({X, Y, SW, SH}, L, R, B, T, W, H) ->
    FX = (R - L) / W, FY = (T - B) / H,
    {L + X * FX, L + (X + SW) * FX, T - (Y + SH) * FY, T - Y * FY}.

animate_fun(#{needles := true}, Opts) ->
    maps:get(animate, Opts, fun needles/2);
animate_fun(_, _) ->
    fun(_, _) -> identity end.

%% default animation for the gauges: a pointer swings over its scale, the
%% clock hands turn (minute hand once every 12 s), around the node's local Z
needles(<<"pointer">>, T) -> glp_mat:rotate(40.0 * math:sin(T * 1.3), 0.0, 0.0, 1.0);
needles(<<"minute han">>, T) -> glp_mat:rotate(-30.0 * T, 0.0, 0.0, 1.0);
needles(<<"hour hand">>, T) -> glp_mat:rotate(-2.5 * T, 0.0, 0.0, 1.0);
needles(_, _) -> identity.

overlay(S) ->
    case [Cmds || {Key, Cmds} <- [{grid, maps:get(grid_cmds, S)},
                                  {box, maps:get(box_cmds, S)}],
                  maps:get(Key, S)] of
        [] -> [];
        Cmds -> [{disable, ?GL_LIGHTING}, Cmds, {enable, ?GL_LIGHTING}]
    end.

%% floor grid under the model, a little larger than it
grid_cmds({CX, CY, _}, R, Z0) ->
    Step = nice_step(R / 4),
    N = ceil(1.6 * R / Step),
    X0 = Step * round(CX / Step), Y0 = Step * round(CY / Step),
    E = N * Step,
    Z = Z0 - R * 0.002,
    Lines = lists:append(
              [[{vertex3f, X0 + I * Step, Y0 - E, Z}, {vertex3f, X0 + I * Step, Y0 + E, Z},
                {vertex3f, X0 - E, Y0 + I * Step, Z}, {vertex3f, X0 + E, Y0 + I * Step, Z}]
               || I <- lists:seq(-N, N)]),
    [{color3f, 0.3, 0.32, 0.36}, {'begin', ?GL_LINES}, Lines, 'end'].

nice_step(X) ->
    P = math:pow(10, math:floor(math:log10(X))),
    M = X / P,
    if M < 1.5 -> P; M < 3.5 -> 2 * P; M < 7.5 -> 5 * P; true -> 10 * P end.

box_cmds({{X0, Y0, Z0}, {X1, Y1, Z1}}) ->
    C = [{X, Y, Z} || X <- [X0, X1], Y <- [Y0, Y1], Z <- [Z0, Z1]],
    Edges = [{P, Q} || P <- C, Q <- C, P < Q, differ1(P, Q)],
    [{color3f, 0.9, 0.75, 0.2}, {'begin', ?GL_LINES},
     [[{vertex3f, AX, AY, AZ}, {vertex3f, BX, BY, BZ}] || {{AX, AY, AZ}, {BX, BY, BZ}} <- Edges],
     'end'].

differ1({A, B, C}, {D, E, F}) ->
    length([x || false <- [A == D, B == E, C == F]]) =:= 1.

flush_errors() ->
    receive {glp_error, _, Op, Code} -> [{Op, Code} | flush_errors()]
    after 0 -> []
    end.

now_ms() -> erlang:monotonic_time(millisecond).

frac(X) -> X - math:floor(X).
