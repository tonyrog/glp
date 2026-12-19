%%% @doc OpenGL command streams (prototype)
%%%
%%% Three ways to issue commands, all on the same native command stream:
%%%
%%% A) implicit current context, looks like plain GL:
%%%      glp:make_current(Ctx),
%%%      glp:clear(?GL_COLOR_BUFFER_BIT),
%%%      glp:'begin'(?GL_TRIANGLES), glp:vertex3f(0,1,0), ..., glp:'end'(),
%%%      glp:swapBuffers().
%%%
%%% B) scoped:
%%%      glp:frame(Ctx, fun() -> draw(Scene) end)
%%%
%%% C) commands as data, deep lists of tuples (or atoms for 0-arity ops):
%%%      glp:exec([{clearColor,0,0,0,1}, {clear,?GL_COLOR_BUFFER_BIT},
%%%                [pushMatrix, {multMatrixf, M}, ..., popMatrix]])
%%%
%%% Commands are buffered per process and context and executed by the
%%% context's GL thread when submitted (swapBuffers, flush, any
%%% synchronous call, submit/0, end of with/frame, or when the buffer
%%% grows large).  Synchronous calls (getError, genBuffers, ...) wait
%%% for the reply.
-module(glp).

-on_load(init/0).

-export([create_context/1, close/1]).
-export([make_current/1, current/0, release_current/0]).
-export([with/2, frame/2, frame/3, wait_frames/1]).
-export([exec/1, exec/2, submit/0]).
-export([data/1, data/2, data_size/1, data_to_binary/1]).
-export([info/0, native_window/1]).
%% low level
-export([create_context_/1, close_/1, stream_new/1, submit/1, exec_/2,
         frame_fence/3]).
-export([bench_nop/4, bench_stream/4, bench_res/4, bench_self/4, bench_dbl/4]).

-define(nif_stub, erlang:nif_error(nif_not_loaded)).

-include("glp_api.hrl").

init() ->
    erlang:load_nif(filename:join(priv_dir(), "glp_nif"), 0).

priv_dir() ->
    case code:priv_dir(glp) of
        {error, _} ->
            filename:join(filename:dirname(filename:dirname(code:which(?MODULE))),
                          "priv");
        Dir -> Dir
    end.

%% ---------------------------------------------------------------------
%% Contexts
%% ---------------------------------------------------------------------

%% Opts:
%%   window => integer() | binary() | EpxWindow | WxWindow
%%                                     render into existing window
%%       (an X window id, or an epx window: x11/xcb -> GLX, wayland -> EGL;
%%        call resizeSurface(W, H) when it changes size)
%%   width, height, title                          create own window
%%   debug => boolean()          glGetError after each command,
%%                               {glp_error, Tag, Op, Code} to caller
%%   tag => term()               tag in {glp_event, Tag, Ev} / glp_error
%%   swap_interval => integer()  0 = no vsync
%%   display => string()
%%   visible => false            no window to show (render into FBOs)
%%   platform => auto | glx | egl
%%       auto (default): egl for hidden contexts when libEGL is there,
%%       needs no window system (no X, no Wayland: EGL surfaceless),
%%       else glx; glx: X11 (own or epx window, or hidden X window)
%%   profile => legacy | core    macOS only: GL 2.1 with the fixed
%%       function pipeline (default), or GL 4.1 core
%% macOS: CGL.  A hidden context needs nothing else; an own window or
%% someone's view (wx, epx) is made by the main thread, so wx or epx
%% must have it (running Cocoa's event loop), else {error, Reason}.
%% Events from an own window ({glp_event, Tag, Event}) go to the caller:
%%   {resize,W,H} | expose | close | {key,KeySym,Name} | {button,B,X,Y}
%% and, for every context, destroyed when the GL thread has finished.
create_context(Opts) when is_map(Opts) ->
    Opts1 = maps:fold(fun norm_opt/3, #{}, maps:remove(window, Opts)),
    Opts2 = case maps:find(window, Opts) of
                {ok, W} -> maps:merge(window_opts(W), Opts1);
                error -> Opts1
            end,
    create_context_(Opts2).

%% an epx window: GLX on its X window id (x11, xcb), EGL on its
%% wl_surface (wayland, same process and connection as epx)
%% a wx window (wxGTK): GLX on its X window; on wayland EGL on a
%% subsurface of our own on wx's surface (move it with moveSurface/2)
%% a wx window (wxOSX): CGL on a view of our own over its NSView
window_opts(W) when is_integer(W); is_binary(W) -> #{window => window_id(W)};
window_opts(WxWin) when element(1, WxWin) =:= wx_ref ->
    case native_window(WxWin) of
        {x11, Xid, _W, _H} ->
            #{window => Xid};
        {cocoa, View, _W, _H} ->
            #{window => View};
        {wayland, Dpy, Surf, X, Y, W, H, Scale} ->
            #{wayland_sub => {Dpy, Surf, X, Y, Scale},
              width => max(W, 1), height => max(H, 1)};
        {error, Why} ->
            error({native_window, Why})
    end;
window_opts(EpxWin) ->
    case epx:backend_info(epx:window_info(EpxWin, backend), name) of
        "wayland" ->
            <<Dpy:64/native>> = epx:window_info(EpxWin, display),
            <<Surf:64/native>> = epx:window_info(EpxWin, window),
            #{wayland => {Dpy, Surf},
              width => epx:window_info(EpxWin, width),
              height => epx:window_info(EpxWin, height)};
        _ ->
            #{window => window_id(epx:window_info(EpxWin, window))}
    end.

norm_opt(title, T, Acc) -> Acc#{title => iolist_to_binary(T)};
norm_opt(display, D, Acc) -> Acc#{display => iolist_to_binary(D)};
norm_opt(K, V, Acc) -> Acc#{K => V}.

window_id(W) when is_integer(W) -> W;
window_id(<<W:64/native>>) -> W;
window_id(<<W:32/native>>) -> W;
window_id(EpxWindow) -> window_id(epx:window_info(EpxWindow, window)).

create_context_(_Opts) -> ?nif_stub.

%% the native window of a wx window (wxGTK) or of a GtkWidget pointer:
%%   {x11, Xid, W, H}
%% | {cocoa, NSView, W, H}                  (macOS, W and H in points)
%% | {wayland, Display, ParentSurface, X, Y, W, H, Scale}
%%     X, Y: the widget in the toplevel surface's coordinates
%% | {error, Reason}
native_window(WxWin) when element(1, WxWin) =:= wx_ref ->
    native_window_(wxWindow:getHandle(WxWin));
native_window(Widget) when is_integer(Widget) ->
    native_window_(Widget).

native_window_(_Widget) -> ?nif_stub.

%% Stop the GL thread (and destroy an own window). Also done by GC.
%% Never blocks: the GL thread finishes on its own.
close(Ctx) ->
    case erase({'$glp_stream', Ctx}) of
        undefined -> ok;
        S ->
            case get('$glp_stream') of
                S -> erase('$glp_stream');
                _ -> ok
            end
    end,
    close_(Ctx).

close_(_Ctx) -> ?nif_stub.

%% ---------------------------------------------------------------------
%% Current context
%% ---------------------------------------------------------------------

%% Make Ctx current in this process, returns the previous stream.
make_current(Ctx) ->
    S = case get({'$glp_stream', Ctx}) of
            undefined ->
                S0 = stream_new(Ctx),
                put({'$glp_stream', Ctx}, S0),
                S0;
            S0 -> S0
        end,
    case put('$glp_stream', S) of
        Old when Old =:= undefined; Old =:= S -> Old;
        Old -> submit(Old), Old
    end.

current() -> get('$glp_stream').

release_current() ->
    submit(),
    erase('$glp_stream').

restore(undefined) -> erase('$glp_stream');
restore(S) -> put('$glp_stream', S).

with(Ctx, Fun) ->
    Old = make_current(Ctx),
    try Fun()
    after
        submit(),
        restore(Old)
    end.

%% Draw a frame and swap.  Paces the caller: returns when at most
%% MaxInFlight-1 frames are still queued or executing in the GL thread
%% (the GL thread itself blocks in swap at vsync).
frame(Ctx, Fun) -> frame(Ctx, Fun, 2).

frame(Ctx, Fun, MaxInFlight) ->
    with(Ctx, fun() ->
                      R = Fun(),
                      swapBuffers(),
                      wait_frames(MaxInFlight),
                      R
              end).

%% wait until less than Max swaps are pending in the current context
wait_frames(Max) ->
    Ref = make_ref(),
    case frame_fence(get('$glp_stream'), Max, Ref) of
        ok -> ok;
        wait -> receive {glp_frame, Ref} -> ok end
    end.

frame_fence(_Stream, _Max, _Ref) -> ?nif_stub.

%% ---------------------------------------------------------------------
%% Streams
%% ---------------------------------------------------------------------

stream_new(_Ctx) -> ?nif_stub.

submit() ->
    case get('$glp_stream') of
        undefined -> ok;
        S -> submit(S)
    end.

submit(_Stream) -> ?nif_stub.

exec(List) -> exec_(get('$glp_stream'), List).

exec(Ctx, List) -> with(Ctx, fun() -> exec(List) end).

exec_(_Stream, _List) -> ?nif_stub.

%% ---------------------------------------------------------------------
%% Data: native memory, ref counted by the NIF, garbage collected by Erlang
%% ---------------------------------------------------------------------

%% data(IoData) -> data()
data(_IoData) -> ?nif_stub.
%% data(float|double|byte|ubyte|short|ushort|int|uint, DeepListOrTuples)
data(_Type, _Values) -> ?nif_stub.
data_size(_Data) -> ?nif_stub.
%% zero copy binary view of the data
data_to_binary(_Data) -> ?nif_stub.

info() -> ?nif_stub.

bench_nop(_,_,_,_) -> ?nif_stub.
bench_stream(_,_,_,_) -> ?nif_stub.
bench_res(_,_,_,_) -> ?nif_stub.
bench_self(_,_,_,_) -> ?nif_stub.
bench_dbl(_,_,_,_) -> ?nif_stub.
