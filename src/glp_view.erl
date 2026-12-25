%%% @doc 3ds viewer
%%%
%%%   glp_view:show("examples/teapot.3ds").
%%%   glp_view:show(File, Opts).
%%%   erl -pa ebin -run glp_view main examples/clock-gauge.3ds
%%%   (.3ds, .glb/.gltf, .obj: see glp_scene)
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
%%%   period  => S            an OpenSCAD file that uses $t: seconds for
%%%                           $t to go from 0 to 1 (default 10)
%%%   steps   => N            ... in N steps, the file is evaluated again
%%%                           at each (default 200)
%%%   texture_path => [Dir]   where to look for texture maps after the
%%%                           model's own directory
%%%   window  => epx | glp    window system (default epx, glp = the
%%%                           prototype's own X window, keys only)
%%%
%%%   up      => y | z        the model's up axis, instead of the file's
%%%
%%%   outline => boolean()    the list window (default true)
%%%
%%% Mouse: left drag orbit, right/middle drag pan, wheel zoom, left click
%%% selects the node under the pointer.  A selected node swings back and
%%% forth around an axis of its own, its children follow.
%%%
%%% The outline window lists the model's node tree, the rig (parts, the
%%% nodes they name, unresolved ones in red) and the actions, see
%%% glp_rig and glp_ident.  Click a row to select, shift-click a node to
%%% add it to the set, click +/- to fold, drag a node onto a part to add
%%% it, drag a part onto a part (or onto the Rig heading) to re-parent.
%%% Keys:  see help/0, printed at start.
%%% The viewer process also takes {glp_view, Event}, Event as the
%%% internal events below, e.g. Pid ! {glp_view, {key, $w}}.
-module(glp_view).
-export([show/1, show/2, start/1, start/2, rig/2, main/1, snapshot/3, help/0]).
-export([needles/2]).
%% for embedding (e.g. offscreen in an epxw window), see glp_epxw
-export([load/2, setup/2, scene/1, input/2, tick/2, free/1, outline_rows/1]).
-export([tree/1, selected/1, status/2]).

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
      "c      save PNG           h  this help             q  quit~n"
      "click  select node        . / ,  next/prev node    u  parent   Esc  none~n"
      "j      swing on/off       x y z  swing axis        v  pivot: node/centre~n"
      "U      up axis Y/Z (reload)~n"
      "rig    e  node in/out of the set (or shift-click)    N  name the node~n"
      "       J  new part from the set (or the node)        C  chain on/off~n"
      "       R  rename part   k / K  next/prev part   D  delete part / action~n"
      "       x y z  part axis (pivot: its centre)   A  axis: thinnest side~n"
      "       P  pivot := selected node's centre     G  no axis (a group)~n"
      "       +  new action    E  edit action        Enter  run/stop action~n"
      "       Del  hide the node (or the set)   Shift+Del  show it again~n"
      "       H  show hidden nodes on/off (they stay hidden in the rig)~n"
      "       1..9  run/stop action   0  stop all   L  list   S  save .rig~n"
      "edit   type, Backspace, Enter done, Esc cancel; action: Name = [Step, ...]~n"
      "shell  Pid = glp_view:start(File), glp_view:rig(Pid, Cmd): list | save~n"
      "       | {rename, P, New} | {parent, P, Q | none} | {axis, P, {X,Y,Z} | none}~n"
      "       | {pivot, P, {X,Y,Z}} | {action, Name, Steps} | {delete_action, Name}~n"
      "       | {delete, P} | {run, Action} | stop~n"
      "       | {hide, Node} | {unhide, Node} | show_hidden  (Node: id or alias)~n").

%% the viewer in a process of its own, for glp_view:rig/2 from the shell
start(File) -> start(File, #{}).
start(File, Opts) ->
    spawn(fun() -> show(File, Opts) end).

rig(Pid, Cmd) ->
    Pid ! {glp_view, {rig, Cmd}},
    ok.

main([File | _]) ->
    show(File),
    halt(0);
main([]) ->
    io:format("usage: glp_view main File (.3ds .glb .gltf .obj)~n"),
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
            O = case maps:get(outline, Opts, Win =/= undefined) of
                    true -> glp_outline:new(#{x => 60 + ?W + 10, y => 60, height => ?H,
                                              title => "outline"});
                    false -> undefined
                end,
            try loop(update_outline(S2#{outline => O}), now_ms())
            after
                close_outline(O),
                close_window(Ctx, Win)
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
                 needles => true, drag => none, click => none,
                 sel => none, axis => z, swing => true, pivot => node,
                 sel_centre => {0.0, 0.0, 0.0}, pick_fbo => undefined,
                 set => [], part => none, act => none, chain => false,
                 edit => none, mods => #{}, fold => #{}, outline => undefined,
                 rows => [], rig_dirty => false,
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
%%   glp_view:input({select, NodeId | none}, V)   select a node
%%   glp_view:tree(V)      [{NodeId, ParentId | none, Label}] the node tree
%%   glp_view:selected(V)  NodeId | none
%%   glp_view:status(V, Fps)   one line: file, sizes, fps, selection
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

tree(V) ->
    [{Id, case P of '$up' -> none; _ -> P end, unicode:characters_to_list(node_label(V, Id))}
     || #{id := Id, parent := P} <- maps:get(nodes, scene_of(V)), Id =/= '$up'].

selected(V) -> maps:get(sel, V, none).

status(V, Fps) -> title(V#{fps => {0, 0, Fps}}).

%% ---------------------------------------------------------------------
%% window: epx makes the window and delivers the input events, glp only
%% puts a GL context on it
%% ---------------------------------------------------------------------

open_window(File, epx) ->
    epx:start(),
    %% the buttons must be listed: with only wheel in the mask epx lets
    %% the wheel through and drops left/middle/right (and drag motion)
    Win = epx:window_create(60, 60, ?W, ?H,
                            [key_press, key_release, button_press, button_release, motion,
                             left, middle, right, wheel, resize]),
    epx:window_attach(Win),
    %% GL redraws the whole window: no X background, or every resize
    %% (and the time before the first frame) flashes white
    epx:window_adjust(Win, [{name, filename:basename(File)}, {background, none}]),
    _ = wait_xid(Win, 100),
    %% the epx window itself: glp picks GLX (x11, xcb) or EGL (wayland)
    {ok, Ctx} = glp:create_context(#{window => Win, swap_interval => 1}),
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

%% the backend creates the window asynchronously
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
    LoadOpts = maps:merge(#{texture_path => TexPath},
                          maps:with([up], maps:get(opts, S))),
    case glp_model:load(File, LoadOpts) of
        {ok, Model} ->
            print_info(File, Model),
            Info = glp_model:info(Model),
            Objects = [N || {N, _, _} <- maps:get(objects, Info)],
            Tris = glp_model:triangles(Model),
            Rig = glp_rig:load(File),
            [glp_rig:print(Rig) || glp_rig:parts(Rig) =/= [] orelse glp_rig:actions(Rig) =/= []],
            S1 = resolve_rig(S#{file => File, model => Model, objects => Objects,
                    tris => Tris, solo => none, sel => none,
                    ix => glp_ident:index(glp_model:scene(Model)),
                    rig => Rig, rig_dirty => false, fold => #{},
                    rig_run => glp_rig:run(), set => [], part => none, act => none,
                    show_hidden => maps:get(show_hidden, S, false),
                    hide => maps:get(hide, maps:get(opts, S), [])}),
            [io:format("  unresolved in the rig: ~p~n", [U]) || U <- maps:get(unres, S1)],
            [io:format("  unresolved hidden: ~p~n", [U]) || U <- maps:get(hid_unres, S1)],
            {ok, scad_anim(frame_model(S1))};
        Error ->
            io:format("~s: ~p~n", [File, Error]),
            Error
    end.

close_model(S = #{model := Model}) ->
    case maps:get(pick_fbo, S, undefined) of
        undefined -> ok;
        Fbo -> glp_fbo:free(Fbo)
    end,
    glp_model:free(Model);
close_model(_) -> ok.

%% next/previous model file (any format glp_scene reads) in the directory
step_file(S = #{file := File}, Step) ->
    Dir = filename:dirname(File),
    Exts = glp_scene:extensions(),
    Files = lists:sort([filename:join(Dir, F) || F <- element(2, file:list_dir(Dir)),
                                                 lists:member(string:lowercase(filename:extension(F)),
                                                              Exts)]),
    case Files of
        [] -> S;
        _ ->
            I = index_of(File, Files),
            Next = lists:nth((I - 1 + Step + 10 * length(Files)) rem length(Files) + 1, Files),
            close_model(S),
            Opts = maps:remove(up, maps:get(opts, S)),
            case open(Next, S#{opts => Opts, pick_fbo => undefined}) of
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

hidden(S = #{solo := none, hide := Hide}) -> maps:merge(maps:from_keys(Hide, true), hid(S));
hidden(S = #{solo := Name, objects := Objects}) ->
    maps:merge(maps:from_keys([N || N <- Objects, N =/= Name], true), hid(S)).

%% the rig's hidden nodes, unless they are shown for now
hid(#{show_hidden := true}) -> #{};
hid(S) -> maps:get(hid, S, #{}).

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
        S30 ->
            S3 = #{t := T} = update_outline(S30),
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
    S1 = scad_anim(S#{t => T + Dt, azim => A1}),
    case S1 of
        #{rig := Rig, rig_run := Run} ->
            S1#{rig_run => glp_rig:advance(Run, Rig, T + Dt)};
        _ -> S1
    end.

%% an OpenSCAD file that uses $t: evaluated again when $t (the time, in
%% steps) changes; the meshes that stay the same keep their buffers
scad_anim(S = #{model := Model, file := File, t := T, opts := Opts}) ->
    case glp_model:scene(Model) of
        #{animated := true, t := T0, meshes := Cache} ->
            Period = maps:get(period, Opts, 10.0),
            Steps = maps:get(steps, Opts, 200),
            Tt = math:floor(frac(T / Period) * Steps) / Steps,
            case Tt == T0 of
                true -> S;
                false ->
                    case glp_scad:scene(File, #{t => Tt, cache => Cache}) of
                        {ok, Scene} ->
                            M1 = glp_model:update(Model, Scene),
                            S#{model => M1, tris => glp_model:triangles(M1)};
                        Error ->
                            io:format("~s at $t = ~w: ~p~n", [File, Tt, Error]),
                            %% not again until the next step
                            Sc = glp_model:scene(Model),
                            S#{model => Model#{scene => Sc#{t => Tt}}}
                    end
            end;
        _ -> S
    end;
scad_anim(S) -> S.

fps(S = #{fps := {T0, N, Fps}}, Now) when Now - T0 < 500 ->
    S#{fps => {T0, N + 1, Fps}};
fps(S = #{fps := {T0, N, _}}, Now) ->
    Fps = (N + 1) * 1000 / (Now - T0),
    S1 = S#{fps => {Now, 0, Fps}},
    set_title(S1, title(S1)),
    S1.

title(S = #{file := File, objects := Objs, tris := Tris, fps := {_, _, Fps},
            paused := Paused, solo := Solo}) ->
    unicode:characters_to_list(
      [filename:basename(File),
       io_lib:format("  ~w objects  ~w triangles  ~w fps", [length(Objs), Tris, round(Fps)]),
       [["  solo: ", string:trim(Solo)] || Solo =/= none],
       sel_title(S),
       ["  [paused]" || Paused]]).

sel_title(S) ->
    [case S of
         #{sel := none} -> [];
         #{sel := Id, axis := Ax, swing := Sw, pivot := Pv, part := none} ->
             ["  node: ", node_label(S, Id),
              io_lib:format(" [~s ~s~s]", [Ax, Pv, case Sw of true -> " swing"; false -> "" end])];
         #{sel := Id} -> ["  node: ", node_label(S, Id)]
     end,
     case maps:get(set, S, []) of
         [] -> [];
         Set -> io_lib:format("  set: ~w", [length(Set)])
     end,
     case maps:get(part, S, none) of
         none -> [];
         J -> io_lib:format("  part: ~p~s~s", [J, case maps:get(swing, S) of true -> " swing"; false -> "" end,
                                              case maps:get(chain, S) of true -> " chain"; false -> "" end])
     end,
     case maps:get(rig_run, S, undefined) of
         undefined -> [];
         Run -> [["  ", atom_to_list(A)] || A <- glp_rig:running(Run)]
     end].

node_label(#{model := Model}, Id) ->
    case glp_scene:node(glp_model:scene(Model), Id) of
        #{name := Name} -> string:trim(Name);
        undefined -> io_lib:format("~p", [Id])
    end.

events(S = #{win := Win}) ->
    OWin = case maps:get(outline, S, undefined) of
               undefined -> undefined;
               O -> glp_outline:win(O)
           end,
    receive
        {epx_event, Win, Ev} -> dispatch(epx_event(Ev), mods(Ev, S));
        {epx_event, OWin, Ev} -> outline_event(Ev, mods(Ev, S));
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
epx_event({key_press, Sym, _, _}) when is_integer(Sym), Sym >= 16#F800 -> ignore;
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
event({resize, W, H}, S) ->
    glp:resizeSurface(W, H),    % wayland: the EGL window follows
    setup(W, H), S#{w => W, h => H};
event({key, K}, S = #{edit := E}) when E =/= none -> edit_key(K, S);
event({key, K}, S) -> key(K, S);
event({select, Id}, S) -> select(S, Id);
event({rig, Cmd}, S = #{rig := _}) -> rig_cmd(Cmd, S);
event({press, wheel_up, _, _}, S = #{zoom := Z}) -> S#{zoom => max(0.05, Z * 0.9)};
event({press, wheel_down, _, _}, S = #{zoom := Z}) -> S#{zoom => min(20.0, Z / 0.9)};
event({press, B, X, Y}, S) when B =/= none ->
    S#{drag => {B, X, Y}, spin => false,
       click => case B of left -> {X, Y}; _ -> none end};
event({release, _, _}, S = #{click := {X, Y}}) ->
    pick(S#{drag => none, click => none}, X, Y);
event({release, _, _}, S) -> S#{drag => none};
event({motion, X, Y}, S = #{drag := {B, X0, Y0}}) ->
    S1 = case maps:get(click, S) of
             {CX, CY} when abs(X - CX) + abs(Y - CY) > 3 -> S#{click => none};
             _ -> S
         end,
    drag(B, X - X0, Y - Y0, S1#{drag => {B, X, Y}});
event(_, S) -> S.

drag(left, DX, DY, S = #{azim := A, elev := E}) ->
    S#{azim => A + DX * 0.4, elev => max(-89.0, min(89.0, E + DY * 0.4))};
drag(_, DX, DY, S = #{pan := {PX, PY}, h := H, zoom := Z}) ->
    %% one pixel is 2*tan*D/H world units at the orbit centre, D = 2.4*R*Z
    K = 2 * ?TAN * 2.4 * Z / max(1, H),
    S#{pan => {PX + DX * K, PY - DY * K}}.

key($q, _S) -> quit;
key(escape, S) -> (select(S, none))#{set => [], part => none, act => none};
key($e, S = #{sel := Id}) when Id =/= none -> toggle_set(S, Id);
key($J, S) -> new_part(S);
key($C, S = #{chain := C}) -> io:format("chain ~s~n", [not C]), S#{chain => not C};
key($N, S = #{sel := Id, ix := Ix, rig := R}) when Id =/= none ->
    Old = case glp_rig:alias_of(R, glp_ident:ref(Ix, Id)) of none -> ""; A -> A end,
    S#{edit => #{what => {alias, Id}, prompt => "name: ", text => Old}};
key($R, S = #{part := P}) when P =/= none ->
    S#{edit => #{what => {rename_part, P}, prompt => "part: ", text => atom_to_list(P)}};
key($P, S = #{part := J, sel := Id}) when J =/= none, Id =/= none ->
    C = rest_centre(S, [Id]),
    io:format("part ~p pivot ~s~n", [J, fmt_vec(C)]),
    rig_set(S, fun(R) -> glp_rig:set_part(R, J, fun(Pt) -> Pt#{pivot => C} end) end);
key($A, S = #{part := J}) when J =/= none ->
    set_axis(S, J, thinnest(S, J));
key(K, S = #{part := J}) when J =/= none, (K =:= $x orelse K =:= $y orelse K =:= $z) ->
    set_axis(S, J, case K of $x -> {1.0, 0.0, 0.0}; $y -> {0.0, 1.0, 0.0}; $z -> {0.0, 0.0, 1.0} end);
key($G, S = #{part := J}) when J =/= none ->
    io:format("part ~p: a group, no axis~n", [J]),
    rig_set(S, fun(R) -> glp_rig:set_part(R, J, fun(Pt) -> Pt#{axis => none, pivot => none} end) end);
key($k, S) -> part_step(S, 1);
key($K, S) -> part_step(S, -1);
key($D, S = #{part := J}) when J =/= none ->
    io:format("part ~p deleted~n", [J]),
    (rig_set(S, fun(R) -> glp_rig:delete_part(R, J) end))#{part => none};
key($D, S = #{act := A}) when A =/= none ->
    io:format("action ~p deleted~n", [A]),
    (rig_set(S, fun(R) -> glp_rig:delete_action(R, A) end))#{act => none};
key($+, S = #{rig := R, part := P}) ->
    Name = next_action(R, 1),
    Target = case P of none -> "Part"; _ -> atom_to_list(P) end,
    S#{edit => #{what => {action, none}, prompt => "action: ",
                 text => io_lib:format("~s = [{spin, [~s], 180}]", [Name, Target])}};
key($E, S = #{act := A, rig := R}) when A =/= none ->
    S#{edit => #{what => {action, A}, prompt => "action: ",
                 text => io_lib:format("~p = ~w", [A, glp_rig:action(R, A)])}};
key(13, S = #{act := A, rig := R, rig_run := Run, t := T}) when A =/= none ->
    S#{rig_run => glp_rig:toggle(Run, R, A, T)};
key($L, S = #{rig := R}) -> glp_rig:print(R), S;
key(K, S) when K =:= delete; K =:= 8 -> hide_sel(S);
key($H, S = #{show_hidden := Sh}) ->
    io:format("hidden nodes ~s~n", [case Sh of true -> "hidden"; false -> "shown"end]),
    S#{show_hidden => not Sh};
key($S, S = #{rig := R}) ->
    case glp_rig:save(R) of
        {ok, _} -> io:format("saved ~s~n", [maps:get(file, R)]), S#{rig_dirty => false};
        Error -> io:format("save ~s: ~p~n", [maps:get(file, R), Error]), S
    end;
key($0, S = #{rig_run := Run}) -> S#{rig_run => glp_rig:stop_all(Run)};
key(K, S = #{rig := R, rig_run := Run, t := T}) when K >= $1, K =< $9 ->
    case glp_rig:actions(R) of
        As when length(As) >= K - $0 ->
            A = lists:nth(K - $0, As),
            S#{rig_run => glp_rig:toggle(Run, R, A, T), act => A};
        _ -> S
    end;
key($., S) -> select_step(S, 1);
key($,, S) -> select_step(S, -1);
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
key($], S) -> select_step(S, 1);
key($[, S) -> select_step(S, -1);
key($u, S = #{sel := Id}) when Id =/= none ->
    case glp_scene:node(scene_of(S), Id) of
        #{parent := P} when P =/= -1, P =/= '$up' -> select(S, P);
        _ -> S
    end;
key($-, S) -> select(S, none);
key($j, S = #{swing := Sw}) -> S#{swing => not Sw};
key(K, S) when K =:= $x; K =:= $y; K =:= $z -> S#{axis => list_to_atom([K])};
key($v, S = #{pivot := P}) -> S#{pivot => case P of node -> centre; centre -> node end};
key($U, S = #{file := File, model := Model, opts := Opts}) ->
    Up = case maps:get(up, glp_model:scene(Model), z) of y -> z; z -> y end,
    io:format("up axis ~s~n", [Up]),
    close_model(S),
    case open(File, S#{opts => Opts#{up => Up}, pick_fbo => undefined}) of
        {ok, S1} -> reset_view(S1);
        _ -> S
    end;
key(_, S) -> S.

%% ---------------------------------------------------------------------
%% rig: parts from clicked nodes, see glp_rig
%% ---------------------------------------------------------------------

rig_set(S = #{rig := R0}, Fun) ->
    resolve_rig(S#{rig => Fun(R0), rig_dirty => true}).

resolve_rig(S = #{rig := R, ix := Ix}) ->
    Scene = scene_of(S),
    {Map, Unres, Fuzzy} = glp_rig:resolve(R, Scene, Ix),
    Run = maps:get(rig_run, S, glp_rig:run()),
    {Hid, HidRoots, HidBad} = glp_rig:hidden_nodes(R, Scene, Ix),
    S#{rig_map => Map, unres => Unres, fuzzy => Fuzzy,
       hid => Hid, hid_roots => [Id || {_, Id} <- HidRoots], hid_unres => HidBad,
       rig_run => glp_rig:set_radii(Run, glp_rig:radii(R, Scene, Map))}.

%% Del: hide the set, else the selected node; Shift+Del shows them again
hide_sel(S = #{set := Set, sel := Sel, mods := M}) ->
    Ids = case Set of [] -> [Sel || Sel =/= none]; _ -> Set end,
    case maps:get(shift, M, false) of
        true -> unhide_ids(S, Ids);
        false -> hide_ids(S, Ids)
    end.

hide_ids(S, []) -> S;
hide_ids(S, Ids) ->
    io:format("hidden: ~w node(s)~n", [length(Ids)]),
    S1 = rig_set(S, fun(R) -> lists:foldl(fun(Id, R1) -> glp_rig:hide(R1, entry(S, Id)) end,
                                          R, Ids) end),
    S1#{set => []}.

%% show the nodes again: what hides them, themselves or a node above
unhide_ids(S, []) -> S;
unhide_ids(S = #{hid_roots := Roots}, Ids) ->
    Scene = scene_of(S),
    Above = lists:usort([A || Id <- Ids, A <- [Id | ancestors(Scene, Id)],
                              lists:member(A, Roots)]),
    io:format("shown: ~w node(s)~n", [length(Above)]),
    rig_set(S, fun(R) -> lists:foldl(fun(A, R1) -> glp_rig:unhide(R1, entry(S, A)) end,
                                     R, Above) end).

%% a node named by its id or by an alias
node_id(_S, Id) when is_integer(Id) -> Id;
node_id(#{rig := R, ix := Ix}, Name) ->
    case glp_ident:resolve(glp_rig:deref(R, Name), Ix) of
        {_, Id} -> Id;
        error -> none
    end.

%% how a part names a node: its alias, else its ref
entry(#{ix := Ix, rig := R}, Id) ->
    Ref = glp_ident:ref(Ix, Id),
    case glp_rig:alias_of(R, Ref) of
        none -> Ref;
        Name -> Name
    end.

toggle_set(S = #{set := Set}, Id) ->
    Set1 = case lists:member(Id, Set) of
               true -> Set -- [Id];
               false -> Set ++ [Id]
           end,
    io:format("set: ~w node(s)~n", [length(Set1)]),
    S#{set => Set1}.

new_part(S = #{sel := Sel, set := Set, part := Cur, chain := Chain, rig := R}) ->
    Ids = case Set of
              [] when Sel =/= none -> [Sel];
              _ -> Set
          end,
    case Ids of
        [] -> io:format("select a node (click), or a set (e), first~n"), S;
        _ ->
            Name = glp_rig:next_name(R),
            Parent = case Chain of true -> Cur; false -> none end,
            P = #{nodes => [entry(S, I) || I <- Ids], parent => Parent},
            io:format("part ~p: ~w node(s)~s~n",
                      [Name, length(Ids), [[" parent ", atom_to_list(Parent)] || Parent =/= none]]),
            S1 = rig_set(S, fun(R1) -> glp_rig:add_part(R1, Name, P) end),
            S1#{part => Name, act => none, set => []}
    end.

%% an axis; a part without a pivot turns around its centre
set_axis(S, J, Ax) ->
    io:format("part ~p axis ~s~n", [J, fmt_vec(Ax)]),
    Pivot = case glp_rig:part(maps:get(rig, S), J) of
                #{pivot := none} -> rest_centre(S, part_ids(S, J));
                #{pivot := Pv} -> Pv
            end,
    rig_set(S, fun(R) -> glp_rig:set_part(R, J, fun(Pt) -> Pt#{axis => Ax, pivot => Pivot} end) end).

part_ids(#{rig_map := Map}, J) -> glp_rig:part_nodes(Map, J).

part_step(S = #{rig := R, part := Cur}, Step) ->
    case glp_rig:parts(R) of
        [] -> S;
        Js ->
            N = length(Js),
            I = case Cur of
                    none when Step > 0 -> 1;
                    none -> N;
                    _ -> (index_of(Cur, Js) - 1 + Step + N) rem N + 1
                end,
            J = lists:nth(I, Js),
            io:format("part ~p~n", [J]),
            S#{part => J, act => none}
    end.

next_action(R, I) ->
    N = "action" ++ integer_to_list(I),
    case glp_rig:action(R, list_to_atom(N)) of
        undefined -> N;
        _ -> next_action(R, I + 1)
    end.

%% world centre of the nodes (and what is below them) in the rest pose
rest_centre(_S, []) -> {0.0, 0.0, 0.0};
rest_centre(S, Ids) ->
    {{X0, Y0, Z0}, {X1, Y1, Z1}} = rest_box(S, Ids),
    {(X0 + X1) / 2, (Y0 + Y1) / 2, (Z0 + Z1) / 2}.

rest_box(S, Ids) ->
    Scene = scene_of(S),
    {Start, _} = glp_scene:frames(Scene),
    Worlds = glp_scene:node_matrices(Scene, Start, fun(_, _) -> identity end),
    Sub = lists:usort(lists:append([glp_scene:subtree(Scene, I) || I <- Ids])),
    glp_scene:bbox(Scene, Worlds, fun(#{id := I}) -> lists:member(I, Sub) end).

%% a wheel turns around its thinnest side
thinnest(S, J) ->
    case part_ids(S, J) of
        [] -> {0.0, 0.0, 1.0};
        Ids ->
            {{X0, Y0, Z0}, {X1, Y1, Z1}} = rest_box(S, Ids),
            {_, Ax} = lists:min([{X1 - X0, {1.0, 0.0, 0.0}}, {Y1 - Y0, {0.0, 1.0, 0.0}},
                                 {Z1 - Z0, {0.0, 0.0, 1.0}}]),
            Ax
    end.

fmt_vec({X, Y, Z}) -> io_lib:format("{~.4g, ~.4g, ~.4g}", [float(X), float(Y), float(Z)]);
fmt_vec(none) -> "none".

%% node id -> world premultiplier of the rig now; the current part
%% swings (preview) when swing is on and it has an axis
rig_worlds(#{rig := R, rig_map := Map, rig_run := Run, part := J, swing := Sw, t := T}) ->
    A0 = glp_rig:angles(Run),
    A = case J =/= none andalso Sw of
            true -> A0#{J => maps:get(J, A0, 0.0) + 30.0 * math:sin(T * 2.0)};
            false -> A0
        end,
    glp_rig:node_worlds(Map, glp_rig:matrices(R, A, glp_rig:moves(Run)));
rig_worlds(_) -> #{}.

rig_cmd(list, S = #{rig := R}) -> glp_rig:print(R), S;
rig_cmd(save, S) -> key($S, S);
rig_cmd(stop, S) -> key($0, S);
rig_cmd({rename, J, New}, S = #{part := Cur}) ->
    S1 = rig_set(S, fun(R) -> glp_rig:rename_part(R, J, New) end),
    S1#{part => case Cur of J -> New; _ -> Cur end};
rig_cmd({parent, J, P}, S) -> set_parent(S, J, P);
rig_cmd({axis, J, none}, S) ->
    rig_set(S, fun(R) -> glp_rig:set_part(R, J, fun(Pt) -> Pt#{axis => none} end) end);
rig_cmd({axis, J, {X, Y, Z}}, S) ->
    L = math:sqrt(X * X + Y * Y + Z * Z),
    set_axis(S, J, {X / L, Y / L, Z / L});
rig_cmd({pivot, J, P}, S) ->
    rig_set(S, fun(R) -> glp_rig:set_part(R, J, fun(Pt) -> Pt#{pivot => P} end) end);
rig_cmd({delete, J}, S = #{part := Cur}) ->
    S1 = rig_set(S, fun(R) -> glp_rig:delete_part(R, J) end),
    S1#{part => case Cur of J -> none; _ -> Cur end};
rig_cmd({action, Name, Steps}, S) ->
    rig_set(S, fun(R) -> glp_rig:set_action(R, Name, Steps) end);
rig_cmd({hide, N}, S) ->
    case node_id(S, N) of none -> S; Id -> hide_ids(S, [Id]) end;
rig_cmd({unhide, N}, S) ->
    case node_id(S, N) of none -> S; Id -> unhide_ids(S, [Id]) end;
rig_cmd(show_hidden, S) -> key($H, S);
rig_cmd({delete_action, Name}, S) ->
    rig_set(S, fun(R) -> glp_rig:delete_action(R, Name) end);
rig_cmd({run, A}, S = #{rig := R, rig_run := Run, t := T}) ->
    S#{rig_run => glp_rig:toggle(Run, R, A, T)};
rig_cmd(Cmd, S) ->
    io:format("rig: unknown command ~p~n", [Cmd]), S.

%% P's parent is Q, unless Q is P or below P
set_parent(S = #{rig := R}, P, Q) ->
    case Q =:= none orelse not lists:member(Q, [P | descendants(R, P)]) of
        true ->
            io:format("part ~p parent ~p~n", [P, Q]),
            rig_set(S, fun(R1) -> glp_rig:set_part(R1, P, fun(Pt) -> Pt#{parent => Q} end) end);
        false -> S
    end.

descendants(R, P) ->
    Cs = glp_rig:children(R, P),
    Cs ++ lists:append([descendants(R, C) || C <- Cs, C =/= P]).

%% ---------------------------------------------------------------------
%% text input in the outline (names, actions)
%% ---------------------------------------------------------------------

edit_key(K, S) when K =:= escape; K =:= 27 -> S#{edit => none};
edit_key(13, S = #{edit := E}) -> commit(E, S);
edit_key(K, S = #{edit := E = #{text := T}}) when K =:= 8; K =:= 127 ->
    S#{edit => E#{text => drop_last(unicode:characters_to_list(T))}};
edit_key(K, S = #{edit := E = #{text := T}}) when is_integer(K), K >= 32, K < 16#F800 ->
    S#{edit => E#{text => unicode:characters_to_list(T) ++ [K]}};
edit_key(_, S) -> S.

drop_last([]) -> [];
drop_last(L) -> lists:droplast(L).

commit(#{what := {alias, Id}, text := T}, S = #{rig := R, ix := Ix}) ->
    Name = string:trim(unicode:characters_to_list(T)),
    Ref = glp_ident:ref(Ix, Id),
    Fun = case {Name, glp_rig:alias_of(R, Ref)} of
              {"", none} -> fun(R1) -> R1 end;
              {"", Old} -> fun(R1) -> glp_rig:unalias(R1, Old) end;
              _ -> fun(R1) -> glp_rig:alias(R1, Name, Ref) end
          end,
    (rig_set(S, Fun))#{edit => none};
commit(#{what := {rename_part, P}, text := T}, S = #{rig := R}) ->
    case string:trim(unicode:characters_to_list(T)) of
        "" -> S#{edit => none};
        Str ->
            New = list_to_atom(Str),
            case New =:= P orelse glp_rig:part(R, New) =:= undefined of
                true -> (rig_cmd({rename, P, New}, S))#{edit => none};
                false -> io:format("a part ~p exists~n", [New]), S
            end
    end;
commit(E = #{what := {action, Old}, text := T}, S) ->
    case parse_action(unicode:characters_to_list(T)) of
        {ok, Name, Steps} ->
            S1 = rig_set(S, fun(R) -> glp_rig:replace_action(R, Old, Name, Steps) end),
            S1#{edit => none, act => Name, part => none};
        {error, Why} ->
            io:format("action: ~s~n", [Why]),
            S#{edit => E#{prompt => ["action (", Why, "): "]}}
    end.

%% "Name = [Step, ...]"
parse_action(Text) ->
    case string:split(Text, "=") of
        [N, Rest] ->
            Name = string:trim(N),
            case {Name, erl_scan:string(Rest ++ ".")} of
                {"", _} -> {error, "no name"};
                {_, {ok, Toks, _}} ->
                    case erl_parse:parse_term(Toks) of
                        {ok, Steps} when is_list(Steps) ->
                            case [St || St <- Steps, not valid_step(St)] of
                                [] -> {ok, list_to_atom(Name), Steps};
                                [Bad | _] -> {error, io_lib:format("bad step ~w", [Bad])}
                            end;
                        {ok, _} -> {error, "steps must be a list"};
                        {error, {_, _, Msg}} -> {error, lists:flatten(erl_parse:format_error(Msg))}
                    end;
                {_, _} -> {error, "syntax"}
            end;
        _ -> {error, "Name = [Step, ...]"}
    end.

valid_step({spin, L, Rate}) when is_list(L), is_number(Rate) -> true;
valid_step({to, P, Deg, Secs}) when is_atom(P), is_number(Deg), is_number(Secs) -> true;
valid_step({swing, P, Deg, Hz}) when is_atom(P), is_number(Deg), is_number(Hz) -> true;
valid_step({set, P, Deg}) when is_atom(P), is_number(Deg) -> true;
valid_step({move, P, V}) when is_atom(P) -> is_vec(V);
valid_step({roll, P, V, Speed, Ws}) when is_atom(P), is_number(Speed), is_list(Ws) ->
    is_vec(V) andalso lists:all(fun({W, Rd}) -> is_atom(W) andalso is_number(Rd);
                                   (W) -> is_atom(W) end, Ws);
valid_step(_) -> false.

is_vec({X, Y, Z}) -> is_number(X) andalso is_number(Y) andalso is_number(Z);
is_vec(_) -> false.

%% ---------------------------------------------------------------------
%% the outline window: model tree, rig, actions
%% ---------------------------------------------------------------------

%% shift and ctrl, from the key events (button events carry no modifiers)
mods({key_press, K, _, _}, S = #{mods := M}) when K =:= 16#F82B; K =:= 16#F82C ->
    S#{mods => M#{shift => true}};
mods({key_release, K, _, _}, S = #{mods := M}) when K =:= 16#F82B; K =:= 16#F82C ->
    S#{mods => M#{shift => false}};
mods({key_press, K, _, _}, S = #{mods := M}) when K =:= 16#F82D; K =:= 16#F82E ->
    S#{mods => M#{ctrl => true}};
mods({key_release, K, _, _}, S = #{mods := M}) when K =:= 16#F82D; K =:= 16#F82E ->
    S#{mods => M#{ctrl => false}};
mods({key_press, _, Ms, _}, S = #{mods := M}) when is_list(Ms) ->
    S#{mods => M#{shift => lists:member(shift, Ms), ctrl => lists:member(ctrl, Ms)}};
mods(_, S) -> S.

outline_event(Ev, S = #{outline := O}) ->
    {O1, Outs} = glp_outline:event(Ev, O),
    outline_outs(Outs, S#{outline => O1}).

outline_outs([], S) -> events(S);
outline_outs([close | _], S = #{outline := O}) ->
    close_outline(O),
    events(S#{outline => undefined});
outline_outs([Out | Outs], S) ->
    case outline_out(Out, S) of
        quit -> quit;
        S1 -> outline_outs(Outs, S1)
    end.

outline_out({key, K}, S) -> event({key, epx_key(K)}, S);
outline_out({fold, K}, S) -> fold(S, K);
outline_out({click, {head, _} = K}, S) -> fold(S, K);
outline_out({click, {node, Id}}, S = #{mods := M}) ->
    case maps:get(shift, M, false) orelse maps:get(ctrl, M, false) of
        true -> toggle_set(S, Id);
        false -> (select(S, Id))#{part => none, act => none}
    end;
outline_out({click, {part, P}}, S) -> S#{part => P, act => none};
outline_out({click, {entry, P, E}}, S = #{rig := R, ix := Ix}) ->
    S1 = S#{part => P, act => none},
    case glp_ident:resolve(glp_rig:deref(R, E), Ix) of
        {_, Id} -> (select(S1, Id))#{part => P};
        error -> S1
    end;
outline_out({click, {action, A}}, S = #{act := A}) -> key(13, S);
outline_out({click, {action, A}}, S) -> S#{act => A, part => none};
outline_out({click, _}, S) -> S;
outline_out({drop, {part, P}, {part, Q}}, S) when P =/= Q -> set_parent(S, P, Q);
outline_out({drop, {part, P}, {head, rig}}, S) -> set_parent(S, P, none);
outline_out({drop, {node, Id}, {part, P}}, S) ->
    E = entry(S, Id),
    rig_set(S, fun(R) -> glp_rig:set_part(R, P, fun(Pt = #{nodes := Ns}) ->
                                                       Pt#{nodes => (Ns -- [E]) ++ [E]}
                                               end) end);
outline_out({drop, {entry, P, E}, none}, S) ->
    rig_set(S, fun(R) -> glp_rig:set_part(R, P, fun(Pt = #{nodes := Ns}) ->
                                                       Pt#{nodes => Ns -- [E]}
                                               end) end);
outline_out({drop, _, _}, S) -> S.

epx_key(27) -> escape;
epx_key(K) -> K.

fold(S = #{fold := F}, Key) ->
    Cur = maps:get(Key, F, default_fold(Key)),
    S#{fold => F#{Key => case Cur of open -> closed; closed -> open end}}.

default_fold({node, _}) -> closed;
default_fold(_) -> open.

update_outline(S = #{outline := undefined}) -> S;
update_outline(S = #{outline := O, rows := Old}) ->
    Rows = outline_rows(S),
    case Rows =:= Old of
        true -> S;
        false ->
            O1 = case maps:get(reveal, S, none) of
                     none -> glp_outline:set_rows(O, Rows);
                     K -> glp_outline:show_key(glp_outline:set_rows(O, Rows), K)
                 end,
            S#{outline => glp_outline:draw(O1), rows => Rows, reveal => none}
    end;
update_outline(S) -> S.

outline_rows(S = #{edit := Edit}) ->
    [#{key => edit, depth => 0, mark => edit,
       text => [maps:get(prompt, Edit), maps:get(text, Edit), "_"]} || Edit =/= none]
        ++ rig_rows(S) ++ action_rows(S) ++ model_rows(S).

model_rows(S = #{file := File, fold := F}) ->
    Scene = scene_of(S),
    Nodes = [N || N = #{id := Id} <- maps:get(nodes, Scene), Id =/= '$up'],
    Kids = lists:foldl(fun(#{id := Id, parent := P}, Acc) ->
                               P1 = case P of '$up' -> -1; _ -> P end,
                               maps:update_with(P1, fun(L) -> L ++ [Id] end, [Id], Acc)
                       end, #{}, Nodes),
    Head = maps:get({head, model}, F, open),
    [#{key => {head, model}, depth => 0, mark => head, fold => Head,
       text => ["Model  ", filename:basename(File),
                io_lib:format("   ~w nodes", [length(Nodes)])]}
     | case Head of
           open -> lists:append([node_rows(S, Id, 1, Kids, none) || Id <- lists:sort(maps:get(-1, Kids, []))]);
           closed -> []
       end].

node_rows(S = #{fold := F, rig_map := Map, ix := Ix, rig := R}, Id, D, Kids, Owner) ->
    Node = glp_scene:node(scene_of(S), Id),
    Cs = lists:sort([C || C <- maps:get(Id, Kids, []), C =/= Id]),
    Own = maps:get(Id, Map, none),
    Ref = glp_ident:ref(Ix, Id),
    Fold = case Cs of
               [] -> leaf;
               _ -> maps:get({node, Id}, F, case D of 1 -> open; _ -> closed end)
           end,
    Alias = glp_rig:alias_of(R, Ref),
    Hidden = maps:is_key(Id, maps:get(hid, S, #{})),
    Text = [[case lists:member(Id, maps:get(hid_roots, S, [])) of
                 true -> "x ";
                 false -> "- "
             end || Hidden],
            [["\"", Alias, "\"  "] || Alias =/= none],
            glp_ident:label(maps:get(name, Node), Ref),
            case Ref of {_, _, _, T} -> io_lib:format("  ~w", [T]); _ -> "" end,
            [io_lib:format("  [~p]", [Own]) || Own =/= none, Own =/= Owner]],
    Row = #{key => {node, Id}, depth => D, fold => Fold, text => Text,
            mark => case node_mark(S, Id, Own) of
                        none when Hidden -> dim;
                        M -> M
                    end},
    [Row | case Fold of
               open -> lists:append([node_rows(S, C, D + 1, Kids, Own) || C <- Cs]);
               _ -> []
           end].

node_mark(#{sel := Id}, Id, _) -> sel;
node_mark(#{set := Set, part := P}, Id, Own) ->
    case lists:member(Id, Set) of
        true -> set;
        false when Own =:= P, P =/= none -> part;
        false -> none
    end.

rig_rows(S = #{rig := R, fold := F, rig_dirty := Dirty}) ->
    Head = maps:get({head, rig}, F, open),
    Parts = glp_rig:parts(R),
    Roots = [P || P <- Parts, not lists:member(maps:get(parent, glp_rig:part(R, P)), Parts)],
    [#{key => {head, rig}, depth => 0, mark => head, fold => Head,
       text => ["Rig  ", filename:basename(maps:get(file, R)), [" *" || Dirty],
                io_lib:format("   ~w parts", [length(Parts)]),
                [io_lib:format("   ~w hidden", [length(Hs)]) || Hs <- [glp_rig:hidden(R)], Hs =/= []],
                [" (shown)" || maps:get(show_hidden, S, false), glp_rig:hidden(R) =/= []]]}
     | case Head of
           open -> lists:append([part_rows(S, P, 1) || P <- Roots]);
           closed -> []
       end].

part_rows(S = #{rig := R, fold := F, part := Cur, unres := Unres, fuzzy := Fuzzy, ix := Ix},
          P, D) ->
    Part = #{nodes := Es} = glp_rig:part(R, P),
    Fold = maps:get({part, P}, F, open),
    Text = [atom_to_list(P),
            io_lib:format("   ~w node(s)", [length(Es)]),
            case glp_rig:movable(Part) of
                true -> ["   axis ", fmt_axis(maps:get(axis, Part))];
                false -> "   group"
            end],
    Row = #{key => {part, P}, depth => D, fold => Fold, text => Text,
            mark => case P of Cur -> part; _ -> none end},
    [Row | case Fold of
               open ->
                   [entry_row(R, Ix, P, E, D + 1, lists:member({P, E}, Unres), Fuzzy) || E <- Es]
                       ++ lists:append([part_rows(S, C, D + 1) || C <- glp_rig:children(R, P), C =/= P]);
               _ -> []
           end].

entry_row(R, Ix, P, E, D, Bad, Fuzzy) ->
    Ref = glp_rig:deref(R, E),
    Name = case E of
               L when is_list(L) -> ["\"", L, "\"  ", glp_ident:short(Ref)];
               _ -> glp_ident:short(Ref)
           end,
    Fz = case Bad of
             true -> false;
             false -> case glp_ident:resolve(Ref, Ix) of
                          {_, Id} -> maps:is_key(Id, Fuzzy);
                          error -> false
                      end
         end,
    #{key => {entry, P, E}, depth => D, fold => leaf,
      text => [case {Bad, Fz} of {true, _} -> "? "; {_, true} -> "~ "; _ -> "" end, Name],
      mark => case Bad of true -> warn; false -> dim end}.

fmt_axis({X, Y, Z}) when X == 1, Y == 0, Z == 0 -> "x";
fmt_axis({X, Y, Z}) when X == 0, Y == 1, Z == 0 -> "y";
fmt_axis({X, Y, Z}) when X == 0, Y == 0, Z == 1 -> "z";
fmt_axis(V) -> fmt_vec(V).

close_outline(undefined) -> ok;
close_outline(O) ->
    try glp_outline:close(O) catch _:_ -> ok end.

action_rows(#{rig := R, fold := F, act := Cur, rig_run := Run}) ->
    Head = maps:get({head, actions}, F, open),
    As = glp_rig:actions(R),
    Running = glp_rig:running(Run),
    [#{key => {head, actions}, depth => 0, mark => head, fold => Head,
       text => ["Actions", io_lib:format("   ~w", [length(As)])]}
     | case Head of
           open ->
               [#{key => {action, A}, depth => 1, fold => leaf,
                  mark => case A of Cur -> sel; _ -> none end,
                  text => [io_lib:format("~w  ~p", [I, A]),
                           [" (running)" || lists:member(A, Running)],
                           "   ", short_steps(glp_rig:action(R, A))]}
                || {I, A} <- lists:zip(lists:seq(1, length(As)), As)];
           closed -> []
       end].

short_steps(Steps) ->
    Str = lists:flatten(io_lib:format("~w", [Steps])),
    case length(Str) > 40 of
        true -> lists:sublist(Str, 40) ++ "...";
        false -> Str
    end.

%% ---------------------------------------------------------------------
%% node selection: a selected node swings around an axis of its own
%% ---------------------------------------------------------------------

scene_of(#{model := Model}) -> glp_model:scene(Model).

selectable(S) ->
    [Id || #{id := Id} <- maps:get(nodes, scene_of(S)), Id =/= '$up'].

select_step(S = #{sel := Cur}, Step) ->
    case selectable(S) of
        [] -> S;
        Ids ->
            N = length(Ids),
            I = case Cur of
                    none when Step > 0 -> 1;
                    none -> N;
                    _ -> (index_of(Cur, Ids) - 1 + Step + N) rem N + 1
                end,
            select(S, lists:nth(I, Ids))
    end.

select(S, none) -> S#{sel => none};
select(S, Id) ->
    case glp_scene:node(scene_of(S), Id) of
        undefined -> S;                 % unknown id (remote control): ignore
        _ -> select_node(S, Id)
    end.

select_node(S, Id) ->
    Scene = scene_of(S),
    {Start, _} = glp_scene:frames(Scene),
    Worlds = glp_scene:node_matrices(Scene, Start, fun(_, _) -> identity end),
    Sub = glp_scene:subtree(Scene, Id),
    Node = glp_scene:node(Scene, Id),
    %% the centre of what the subtree draws, in the node's own space
    HasMesh = [x || I <- Sub, #{mesh := M} <- [glp_scene:node(Scene, I)], M =/= none],
    Centre = case {HasMesh, maps:find(Id, Worlds)} of
                 {[_ | _], {ok, {_, W}}} ->
                     {{X0, Y0, Z0}, {X1, Y1, Z1}} =
                         glp_scene:bbox(Scene, Worlds, fun(#{id := I}) -> lists:member(I, Sub) end),
                     glp_mat:transform(glp_mat:inverse_affine(W),
                                       {(X0 + X1) / 2, (Y0 + Y1) / 2, (Z0 + Z1) / 2});
                 _ -> {0.0, 0.0, 0.0}
             end,
    io:format("node ~ts (id ~p, parent ~p, mesh ~p, ~w nodes below)~n",
              [string:trim(maps:get(name, Node)), Id, maps:get(parent, Node),
               maps:get(mesh, Node), length(Sub) - 1]),
    Fold = lists:foldl(fun(A, F) -> F#{{node, A} => open} end,
                       maps:get(fold, S, #{}), ancestors(Scene, Id)),
    S#{sel => Id, sel_centre => Centre, fold => Fold, reveal => {node, Id}}.

ancestors(Scene, Id) ->
    case glp_scene:node(Scene, Id) of
        #{parent := P} when P =/= -1, P =/= '$up', P =/= Id -> [P | ancestors(Scene, P)];
        _ -> []
    end.

%% the swing of the selected node, multiplied into its local matrix
swing_fun(#{sel := none}) -> fun(_, _) -> identity end;
swing_fun(#{part := J}) when J =/= none -> fun(_, _) -> identity end;   % the part swings
swing_fun(#{swing := false}) -> fun(_, _) -> identity end;
swing_fun(#{sel := Id, axis := Ax, pivot := Pv, sel_centre := {CX, CY, CZ}}) ->
    {X, Y, Z} = case Ax of x -> {1.0, 0.0, 0.0}; y -> {0.0, 1.0, 0.0}; z -> {0.0, 0.0, 1.0} end,
    fun(#{id := I}, T) when I =:= Id ->
            R = glp_mat:rotate(30.0 * math:sin(T * 2.0), X, Y, Z),
            case Pv of
                node -> R;
                centre -> glp_mat:mul([glp_mat:translate(CX, CY, CZ), R,
                                       glp_mat:translate(-CX, -CY, -CZ)])
            end;
       (_, _) -> identity
    end.

%% the node (and its subtree) under the pointer: every node drawn in its
%% own colour into a 1x1 framebuffer at the pixel
pick(S = #{model := Model, w := W, h := H}, X, Y) ->
    Fbo = case maps:get(pick_fbo, S) of
              undefined -> glp_fbo:new(1, 1);
              F -> F
          end,
    {Proj, Xf, Frame, Override} = camera(S#{sub => {X, Y, 1, 1}}),
    {Cmds, Codes} = glp_model:render_pick(Model, #{frame => Frame, hide => hidden(S),
                                                   override => {node, Override},
                                                   world => rig_worlds(S)}),
    glp_fbo:bind(Fbo),
    glp:viewport(0, 0, 1, 1),
    glp:exec([{disable, ?GL_LIGHTING}, {disable, ?GL_TEXTURE_2D}, {disable, ?GL_BLEND},
              {polygonMode, ?GL_FRONT_AND_BACK, ?GL_FILL},
              {clearColor, 0.0, 0.0, 0.0, 0.0},
              {clear, ?GL_COLOR_BUFFER_BIT bor ?GL_DEPTH_BUFFER_BIT},
              Proj, Xf, Cmds, {enable, ?GL_LIGHTING}]),
    <<R, G, B, _>> = glp_fbo:read(Fbo, 1, 1),
    glp:viewport(0, 0, W, H),
    S1 = S#{pick_fbo => Fbo},
    case maps:find((R bsl 16) bor (G bsl 8) bor B, Codes) of
        {ok, Id} -> select(S1, Id);
        error -> select(S1, none)
    end.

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

scene(S = #{model := Model}) ->
    {Proj, Xf, Frame, Override} = camera(S),
    [{clearColor, 0.12, 0.13, 0.16, 1.0},
     {clear, ?GL_COLOR_BUFFER_BIT bor ?GL_DEPTH_BUFFER_BIT},
     Proj,
     %% head lights, in eye space
     {lightfv, ?GL_LIGHT0, ?GL_POSITION, {0.4, 0.6, 1.0, 0.0}},
     {lightfv, ?GL_LIGHT1, ?GL_POSITION, {-0.6, -0.3, 0.4, 0.0}},
     Xf,
     overlay(S),
     selection(S, Frame, Override),
     case maps:get(wire, S) of
         true -> {polygonMode, ?GL_FRONT_AND_BACK, ?GL_LINE};
         false -> []
     end,
     glp_model:render(Model, #{frame => Frame, hide => hidden(S),
                               override => {node, Override}, world => rig_worlds(S),
                               csg => not maps:get(wire, S)}),
     {polygonMode, ?GL_FRONT_AND_BACK, ?GL_FILL}].

%% projection (ends in modelview, identity), view transform, the frame
%% and the node override (animation and swing) at the time
camera(S = #{model := Model, t := T, w := W, h := H, center := {CX, CY, CZ},
             radius := R, azim := Azim, elev := Elev, zoom := Zoom,
             pan := {PX, PY}, opts := Opts}) ->
    D = R * 2.4 * Zoom,
    Near = max(R * 0.01, D - 3 * R),
    Far = D + 4 * R,
    A = W / max(1, H),
    Top = Near * ?TAN,
    {L, Rt, B, Tp} = sub_frustum(maps:get(sub, S, none), -Top * A, Top * A, -Top, Top, W, H),
    Animate = animate_fun(S, Opts),
    Swing = swing_fun(S),
    {Start, End} = glp_model:frames(Model),
    Frame = Start + (End - Start) * frac(T / 4),
    Override = fun(N = #{name := Name}, _F) ->
                       case {Animate(Name, T), Swing(N, T)} of
                           {identity, M} -> M;
                           {M, identity} -> M;
                           {M1, M2} -> glp_mat:mul(M1, M2)
                       end
               end,
    {[{matrixMode, ?GL_PROJECTION}, loadIdentity,
      {frustum, L, Rt, B, Tp, Near, Far},
      {matrixMode, ?GL_MODELVIEW}, loadIdentity],
     [{translatef, PX * R, PY * R, -D},
      {rotatef, Elev, 1.0, 0.0, 0.0},
      {rotatef, -90.0, 1.0, 0.0, 0.0},       %% Z up
      {rotatef, -Azim, 0.0, 0.0, 1.0},
      {translatef, -CX, -CY, -CZ}],
     Frame, Override}.

%% boxes where they are now: the selected node's subtree (cyan), the
%% set (green), the current part's nodes (orange)
selection(S = #{model := _}, Frame, Override) ->
    Scene = scene_of(S),
    Sel = case maps:get(sel, S) of
              none -> [];
              Id -> [{glp_scene:subtree(Scene, Id), {0.2, 0.9, 1.0}}]
          end,
    Set = [{lists:usort(lists:append([glp_scene:subtree(Scene, I) || I <- maps:get(set, S, [])])),
            {0.3, 1.0, 0.3}} || maps:get(set, S, []) =/= []],
    Jnt = case maps:get(part, S, none) of
              none -> [];
              J -> [{[I || {I, J1} <- maps:to_list(maps:get(rig_map, S, #{})), J1 =:= J],
                     {1.0, 0.55, 0.1}}]
          end,
    case Sel ++ Set ++ Jnt of
        [] -> [];
        Boxes ->
            W0 = glp_scene:node_matrices(Scene, Frame, Override),
            Pre = rig_worlds(S),
            Worlds = maps:map(fun(Id, {N, W}) ->
                                      case maps:find(Id, Pre) of
                                          {ok, M} -> {N, glp_mat:mul(M, W)};
                                          error -> {N, W}
                                      end
                              end, W0),
            [{disable, ?GL_LIGHTING},
             [box_of(Scene, Worlds, Ids, Rgb) || {Ids, Rgb} <- Boxes],
             {enable, ?GL_LIGHTING}]
    end.

box_of(Scene, Worlds, Ids, {R, G, B}) ->
    case [x || I <- Ids, #{mesh := M} <- [glp_scene:node(Scene, I)], M =/= none] of
        [] -> [];
        _ ->
            Box = glp_scene:bbox(Scene, Worlds, fun(#{id := I}) -> lists:member(I, Ids) end),
            [case C of {color3f, _, _, _} -> {color3f, R, G, B}; _ -> C end
             || C <- box_cmds(Box)]
    end.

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
