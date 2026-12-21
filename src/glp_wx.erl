%%% @doc The model viewer in a wx window: glp draws straight into a wx
%%% panel (no wx gl, no read back), wx does the rest.
%%%
%%%   glp_wx:start().                          examples/teapot.3ds
%%%   glp_wx:start(File).
%%%
%%% The panel's native window is found with glp:native_window/1 and glp
%%% puts a context of its own on it, run by glp's GL thread:
%%%   X11 (also XWayland): GLX on the panel's X window
%%%   wayland:             EGL on a subsurface of glp's own, over the
%%%                        panel (moved along with glp:moveSurface/2)
%%% wx keeps its own thread and main loop; nothing in wx is changed.
%%%
%%% Left: the model's node tree; selecting a row selects the node in
%%% the view and a click in the view selects the row.  Mouse and keys in
%%% the view are glp_view's (left drag orbit, right drag pan, wheel
%%% zoom, w wireframe, g grid, b box, t spin, r reset, n/p next file).
%%% The process also takes {glp_view, Event} (glp_view's internal
%%% events, e.g. {select, NodeId}), handy from a script.
-module(glp_wx).
-export([start/0, start/1]).

-include_lib("wx/include/wx.hrl").

-define(ID_WIRE, 101).
-define(ID_GRID, 102).
-define(ID_BOX, 103).
-define(ID_SPIN, 104).
-define(ID_RESET, 105).
-define(ID_NEXT, 106).
-define(ID_PREV, 107).

start() ->
    start([filename:join([filename:dirname(code:which(?MODULE)), "..",
			  "examples", "teapot.3ds"])]).

start([Filename]) ->
    Wx = wx:new(),
    Frame = wxFrame:new(Wx, ?wxID_ANY, "glp_wx", [{size, {1000, 700}}]),
    menus(Frame),
    wxFrame:createStatusBar(Frame),
    Split = wxSplitterWindow:new(Frame, [{style, ?wxSP_LIVE_UPDATE bor ?wxSP_3D}]),
    Tree = wxTreeCtrl:new(Split, [{style, ?wxTR_DEFAULT_STYLE bor ?wxTR_HIDE_ROOT}]),
    Panel = wxPanel:new(Split, [{style, ?wxWANTS_CHARS bor ?wxFULL_REPAINT_ON_RESIZE}]),
    wxSplitterWindow:splitVertically(Split, Tree, Panel, [{sashPosition, 260}]),
    wxSplitterWindow:setMinimumPaneSize(Split, 80),
    [wxPanel:connect(Panel, T) || T <- [left_down, left_up, middle_down, middle_up,
                                        right_down, right_up, motion, mousewheel,
                                        char, size]],
    %% wx must have a paint handler that makes a wxPaintDC (or GTK keeps
    %% asking); the picture itself comes from glp
    wxPanel:connect(Panel, paint, [{callback, fun(_, _) ->
                                                      wxPaintDC:destroy(wxPaintDC:new(Panel))
                                              end}]),
    wxTreeCtrl:connect(Tree, command_tree_sel_changed),
    wxSplitterWindow:connect(Split, command_splitter_sash_pos_changed),
    wxFrame:connect(Frame, command_menu_selected),
    wxFrame:connect(Frame, close_window),
    wxFrame:show(Frame),
    wxFrame:raise(Frame),
    Ctx = context(Panel, 50),
    glp:make_current(Ctx),
    {W, H} = wxWindow:getClientSize(Panel),
    glp_view:setup(W, H),
    S0 = #{frame => Frame, tree => Tree, panel => Panel, split => Split,
           ctx => Ctx, w => W, h => H, items => #{}, file => none,
           fps => {now_ms(), 0, 0.0}, last => now_ms()},
    S1 = open(Filename, S0),
    wxWindow:setFocus(Panel),
    self() ! tick,
    try loop(S1)
    after
        glp:close(Ctx),
        receive {glp_event, _, destroyed} -> ok after 1000 -> ok end,
        wxFrame:destroy(Frame),
        wx:destroy()
    end.

menus(Frame) ->
    File = wxMenu:new(),
    wxMenu:append(File, ?wxID_OPEN, "&Open...\tCtrl+O"),
    wxMenu:append(File, ?ID_NEXT, "&Next file\tn"),
    wxMenu:append(File, ?ID_PREV, "&Previous file\tp"),
    wxMenu:appendSeparator(File),
    wxMenu:append(File, ?wxID_EXIT, "&Quit\tCtrl+Q"),
    View = wxMenu:new(),
    wxMenu:append(View, ?ID_WIRE, "&Wireframe\tw"),
    wxMenu:append(View, ?ID_GRID, "&Grid\tg"),
    wxMenu:append(View, ?ID_BOX, "&Box\tb"),
    wxMenu:append(View, ?ID_SPIN, "&Spin\tt"),
    wxMenu:append(View, ?ID_RESET, "&Reset view\tr"),
    Bar = wxMenuBar:new(),
    wxMenuBar:append(Bar, File, "&File"),
    wxMenuBar:append(Bar, View, "&View"),
    wxFrame:setMenuBar(Frame, Bar).

%% the panel is realized (and on wayland mapped) a little after show
context(Panel, 0) ->
    error({no_native_window, glp:native_window(Panel)});
context(Panel, N) ->
    case glp:native_window(Panel) of
        {error, _} -> timer:sleep(20), context(Panel, N - 1);
        Native ->
            {ok, Ctx} = glp:create_context(#{window => Panel}),
            io:format("glp_wx: ~p~n", [element(1, Native)]),
            %% wayland: a new subsurface shows at the parent's next commit
            wxWindow:refresh(Panel),
            Ctx
    end.

open(Filename0, S = #{tree := Tree}) ->
    Filename = if is_atom(Filename0) -> atom_to_list(Filename0); 
		  true -> Filename0
	       end,
    Old = maps:get(view, S, none),
    case glp_view:load(Filename, #{spin => 0}) of
        {ok, V} ->
            [glp_view:free(Old) || Old =/= none],
            Items = fill_tree(Tree, glp_view:tree(V)),
            wxFrame:setTitle(maps:get(frame, S), "glp_wx: " ++ filename:basename(Filename)),
            S#{view => V, file => Filename, items => Items};
        Error ->
            io:format("glp_wx: ~s: ~p~n", [Filename, Error]),
            S
    end.

fill_tree(Tree, Nodes) ->
    wxTreeCtrl:deleteAllItems(Tree),
    Root = wxTreeCtrl:addRoot(Tree, "model"),
    Ids = maps:from_list([{Id, true} || {Id, _, _} <- Nodes]),
    Kids = lists:foldl(fun({Id, P, _}, Acc) ->
                               P1 = case maps:is_key(P, Ids) andalso P =/= Id of
                                        true -> P;
                                        false -> root
                                    end,
                               maps:update_with(P1, fun(L) -> [Id | L] end, [Id], Acc)
                       end, #{}, Nodes),
    Labels = maps:from_list([{Id, L} || {Id, _, L} <- Nodes]),
    Items = add_items(Tree, Root, root, Kids, Labels, #{}),
    [wxTreeCtrl:expand(Tree, It) || {Id, It} <- maps:to_list(Items),
                                     lists:member(Id, maps:get(root, Kids, []))],
    Items.

add_items(Tree, Item, Key, Kids, Labels, Acc) ->
    lists:foldl(fun(Id, A) ->
                        It = wxTreeCtrl:appendItem(Tree, Item, label(maps:get(Id, Labels)),
                                                   [{data, Id}]),
                        add_items(Tree, It, Id, Kids, Labels, A#{Id => It})
                end, Acc, lists:sort(maps:get(Key, Kids, []))).

label("") -> "(unnamed)";
label(L) -> L.

%% ---------------------------------------------------------------------

loop(S) ->
    receive
        tick ->
            loop(frame(S));
        #wx{event = #wxClose{}} ->
            ok;
        #wx{id = ?wxID_EXIT, event = #wxCommand{type = command_menu_selected}} ->
            ok;
        #wx{id = Id, event = #wxCommand{type = command_menu_selected}} ->
            loop(menu(Id, S));
        #wx{event = #wxTree{type = command_tree_sel_changed, item = Item}} ->
            loop(tree_select(Item, S));
        #wx{event = #wxSplitter{}} ->
            loop(moved(S));
        #wx{event = #wxSize{}} ->
            loop(resized(S));
        #wx{event = #wxMouse{} = M} ->
            loop(mouse(M, S));
        #wx{event = #wxKey{type = char} = K} ->
            loop(key(K, S));
        {glp_view, Ev} ->
            loop(input(Ev, S));
        {glp_event, _, _} ->
            loop(S);
        _Other ->
            loop(S)
    end.

frame(S = #{view := V, w := W, h := H, last := Last}) ->
    Now = now_ms(),
    V1 = glp_view:tick(V, (Now - Last) / 1000),
    glp:exec(glp_view:scene(V1#{w => W, h => H})),
    glp:swapBuffers(),
    glp:wait_frames(2),                % paced by the GL thread's vsync
    self() ! tick,
    status(S#{view => V1, last => Now});
frame(S) ->
    erlang:send_after(100, self(), tick),
    S.

status(S = #{fps := {T0, N, _}}) ->
    Now = now_ms(),
    case Now - T0 >= 500 of
        true ->
            Fps = (N + 1) * 1000 / (Now - T0),
            wxFrame:setStatusText(maps:get(frame, S), glp_view:status(maps:get(view, S), Fps)),
            S#{fps => {Now, 0, Fps}};
        false ->
            S#{fps => {T0, N + 1, 0.0}}
    end.

%% events into the view; the file may change (n/p), the selection too
input(Ev, S = #{view := V}) ->
    V1 = glp_view:input(Ev, V),
    S1 = S#{view => V1},
    S2 = case maps:get(file, V1) of
             F when F =/= map_get(file, S) ->
                 S1#{file => F, items => fill_tree(maps:get(tree, S), glp_view:tree(V1))};
             _ -> S1
         end,
    sync_tree(glp_view:selected(V), S2);
input(_Ev, S) -> S.

sync_tree(Before, S = #{view := V, tree := Tree, items := Items}) ->
    case glp_view:selected(V) of
        Before -> S;
        none -> wxTreeCtrl:unselectAll(Tree), S;
        Id ->
            case maps:find(Id, Items) of
                {ok, It} ->
                    put(glp_wx_selecting, Id),
                    wxTreeCtrl:selectItem(Tree, It),
                    wxTreeCtrl:ensureVisible(Tree, It);
                error -> ok
            end,
            S
    end.

tree_select(Item, S = #{tree := Tree, view := V}) ->
    Id = wxTreeCtrl:getItemData(Tree, Item),
    case erase(glp_wx_selecting) of
        Id -> S;                                % our own selectItem
        _ when Id =:= undefined -> S;
        _ -> S#{view => glp_view:input({select, Id}, V)}
    end.

menu(?wxID_OPEN, S = #{frame := F, file := File}) ->
    Dlg = wxFileDialog:new(F, [{message, "Open model"},
                               {defaultDir, filename:dirname(File)},
                               {wildCard, "Models (*.3ds;*.glb;*.gltf;*.obj)|"
                                "*.3ds;*.3DS;*.glb;*.gltf;*.obj|All files|*"}]),
    S1 = case wxFileDialog:showModal(Dlg) of
             ?wxID_OK -> open(wxFileDialog:getPath(Dlg), S);
             _ -> S
         end,
    wxFileDialog:destroy(Dlg),
    S1;
menu(Id, S) ->
    K = maps:get(Id, #{?ID_WIRE => $w, ?ID_GRID => $g, ?ID_BOX => $b, ?ID_SPIN => $t,
                       ?ID_RESET => $r, ?ID_NEXT => $n, ?ID_PREV => $p}, none),
    case K of
        none -> S;
        _ -> input({key, K}, S)
    end.

mouse(#wxMouse{type = T, x = X, y = Y, wheelRotation = R}, S = #{panel := P}) ->
    case T of
        left_down -> wxWindow:setFocus(P), input({press, left, X, Y}, S);
        middle_down -> input({press, middle, X, Y}, S);
        right_down -> input({press, right, X, Y}, S);
        _ when T =:= left_up; T =:= middle_up; T =:= right_up -> input({release, X, Y}, S);
        motion -> input({motion, X, Y}, S);
        mousewheel when R > 0 -> input({press, wheel_up, X, Y}, S);
        mousewheel when R < 0 -> input({press, wheel_down, X, Y}, S);
        _ -> S
    end.

key(#wxKey{keyCode = ?WXK_ESCAPE}, S) -> input({key, escape}, S);
key(#wxKey{keyCode = ?WXK_PAGEDOWN}, S) -> input({key, pagedown}, S);
key(#wxKey{keyCode = ?WXK_PAGEUP}, S) -> input({key, pageup}, S);
key(#wxKey{uniChar = C}, S) when C > 0, C < 16#F000 -> input({key, C}, S);
key(_, S) -> S.

resized(S = #{panel := P}) ->
    {W, H} = wxWindow:getClientSize(P),
    S1 = case W > 0 andalso H > 0 of
             true -> input({resize, W, H}, S#{w => W, h => H});
             false -> S
         end,
    moved(S1).

%% wayland: the subsurface follows the panel inside the toplevel
moved(S = #{panel := P, frame := F}) ->
    case glp:native_window(P) of
        {wayland, _, _, X, Y, _, _, _} ->
            glp:moveSurface(X, Y),
            wxWindow:refresh(F);       % the move applies at the parent's commit
        _ -> ok
    end,
    S.

now_ms() -> erlang:monotonic_time(millisecond).
