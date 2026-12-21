%%% @doc OpenGL inside an epxw window (offscreen, read back)
%%%
%%%   glp_epxw:start().                       some models from ~/3DS
%%%   glp_epxw:start([File, ...]).
%%%
%%% Each model is a tile, a rectangle in the epxw document (view
%%% coordinates).  epxw scrolls, zooms (+/-) and clips as usual; for a
%%% redraw only the visible part of a tile is rendered, at screen
%%% resolution, into a framebuffer object of a hidden glp context, read
%%% back and put into the epxw pixmap.  Frames and labels are plain
%%% epx drawing, done under the same view transform.
%%%
%%% Mouse: left drag on a tile orbits its camera.  Keys go to all tiles:
%%% space pause, w wireframe, g grid, m needles, t spin, r reset.
-module(glp_epxw).
-export([start/0, start/1]).

-define(TW, 480).          %% tile size in view coordinates
-define(TH, 360).
-define(GAP, 24).
-define(COLS, 2).
-define(TICK, 33).

start() ->
    Dir = filename:join([filename:dirname(code:which(?MODULE)), "..", "examples"]),
    start([filename:join(Dir, F) ||
              F <- ["clock-gauge.3ds", "oil-temp-gauge.3ds", "Fish.3ds",
                    "ammeter-gauge.3ds", "teapot.3ds", "water-gauge.3ds"]]).

start(Files) ->
    N = length(Files),
    Rows = (N + ?COLS - 1) div ?COLS,
    DocW = ?COLS * (?TW + ?GAP) + ?GAP,
    DocH = Rows * (?TH + ?GAP) + ?GAP,
    epx:start(),
    epxw:start(#{init => fun init/1,
                 draw => fun draw/3,
                 button_press => fun button_press/2,
                 button_release => fun button_release/2,
                 motion => fun motion/2,
                 key_press => fun key_press/2,
                 handle_info => fun handle_info/2,
                 terminate => fun terminate/2},
               Files,
               [{title, "glp in epxw"}, {width, 820}, {height, 620},
                {view_width, DocW}, {view_height, DocH}]).

%% ---------------------------------------------------------------------

init(Files) ->
    %% a hidden context: nothing is ever drawn to its window, all
    %% rendering goes to the framebuffer object
    {ok, Ctx} = glp:create_context(#{visible => false, width => 16, height => 16}),
    glp:make_current(Ctx),
    glp_view:setup(16, 16),
    Tiles = [tile(I, File) || {I, File} <- lists:zip(lists:seq(0, length(Files) - 1), Files)],
    Font = try epx_font:match([{name, "Arial"}, {size, 14}]) of
               {ok, F} -> F;
               _ -> undefined
           catch _:_ -> undefined
           end,
    erlang:send_after(?TICK, self(), tick),
    {ok, #{ctx => Ctx, fbo => undefined, font => Font,
           tiles => [T || T <- Tiles, T =/= error],
           drag => none, last => now_ms(), stats => {0, 0}}}.

tile(I, Filename0) ->
    Filename = if is_atom(Filename0) -> atom_to_list(Filename0); 
		  true -> Filename0
	       end,
    case glp_view:load(Filename, #{spin => 12.0, grid => true}) of
        {ok, V} ->
            X = ?GAP + (I rem ?COLS) * (?TW + ?GAP),
            Y = ?GAP + (I div ?COLS) * (?TH + ?GAP),
            #{rect => {X, Y, ?TW, ?TH}, view => V,
              name => filename:basename(Filename)};
        _ ->
            error
    end.

terminate(_Reason, S = #{ctx := Ctx}) ->
    [glp_view:free(V) || #{view := V} <- maps:get(tiles, S)],
    glp:close(Ctx),
    S.

%% ---------------------------------------------------------------------
%% drawing
%% ---------------------------------------------------------------------

draw(Pixels, Dirty, S = #{tiles := Tiles}) ->
    T0 = erlang:monotonic_time(microsecond),
    Visible = epxw:visible_rect(),
    DirtyRects = case Dirty of L when is_list(L) -> L; R -> [R] end,
    S1 = lists:foldl(
           fun(Tile = #{rect := Rect}, Acc) ->
                   case intersect(Rect, Visible) of
                       {_, _, W, H} = Area when W > 0, H > 0 ->
                           case lists:any(fun(D) -> overlap(D, Area) end, DirtyRects) of
                               true -> draw_tile(Pixels, Tile, Area, Acc);
                               false -> Acc
                           end;
                       _ -> Acc
                   end
           end, S, Tiles),
    {N, Us} = maps:get(stats, S1),
    S1#{stats => {N + 1, Us + erlang:monotonic_time(microsecond) - T0}}.

%% render the visible Area (view coordinates) of a tile at screen scale
draw_tile(Pixels, #{rect := {TX, TY, TW, TH}, view := V, name := Name},
          {AX, AY, AW, AH}, S = #{fbo := Fbo0}) ->
    {Sx, Sy} = epxw:scale(),
    %% window pixel rectangle of the area and of the tile origin
    WX = round(epxw:view_to_window_x(AX)),
    WY = round(epxw:view_to_window_y(AY)),
    SW = round(epxw:view_to_window_x(AX + AW)) - WX,
    SH = round(epxw:view_to_window_y(AY + AH)) - WY,
    OX = round(epxw:view_to_window_x(TX)),
    OY = round(epxw:view_to_window_y(TY)),
    FullW = max(1, round(TW * Sx)), FullH = max(1, round(TH * Sy)),
    case SW > 0 andalso SH > 0 of
        false -> S;
        true ->
            Fbo = glp_fbo:ensure(Fbo0, SW, SH),
            glp_fbo:bind(Fbo),
            glp:viewport(0, 0, SW, SH),
            glp:exec(glp_view:scene(V#{w => FullW, h => FullH,
                                       sub => {WX - OX, WY - OY, SW, SH}})),
            Rgba = glp_fbo:read(Fbo, SW, SH),
            %% the image is in window pixels: put it without the view
            %% transform (put_pixels applies the pixmap's ltm to both
            %% position and size), the content clip still applies
            Ltm = epx:pixmap_ltm_get(Pixels),
            epx:pixmap_ltm_reset(Pixels),
            epx:pixmap_put_pixels(Pixels, WX, WY, SW, SH, rgba, Rgba),
            epx:pixmap_ltm_set(Pixels, Ltm),
            decorate(Pixels, {TX, TY, TW, TH}, Name, S),
            S#{fbo => Fbo}
    end.

%% frame and label, ordinary epx drawing in view coordinates
decorate(Pixels, Rect = {X, Y, _, _}, Name, #{font := Font}) ->
    epx_gc:set_fill_style(none),
    epx_gc:set_border_width(1),
    epx_gc:set_border_color({255, 200, 160, 40}),
    epx_gc:set_foreground_color({255, 200, 160, 40}),
    epx:draw_rectangle(Pixels, Rect),
    case Font of
        undefined -> ok;
        _ ->
            epx_gc:set_font(Font),
            %% text: alpha 0 (epx glyphs use the colour's alpha inverted)
            epx_gc:set_foreground_color({0, 230, 230, 230}),
            epx:draw_string(Pixels, X + 8, Y + 20, Name)
    end.

%% ---------------------------------------------------------------------
%% events (positions arrive in view coordinates)
%% ---------------------------------------------------------------------

button_press({button_press, [left], Pos}, S = #{tiles := Tiles}) ->
    {X, Y} = xy(Pos),
    case tile_at(X, Y, Tiles) of
        none -> S;
        I -> update_view(I, {press, left, px(X), py(Y)}, S#{drag => I})
    end;
button_press(_, S) -> S.

button_release(_, S = #{drag := none}) -> S;
button_release({button_release, _, Pos}, S = #{drag := I}) ->
    {X, Y} = xy(Pos),
    update_view(I, {release, px(X), py(Y)}, S#{drag => none}).

motion(_, S = #{drag := none}) -> S;
motion({motion, _, Pos}, S = #{drag := I}) ->
    {X, Y} = xy(Pos),
    S1 = update_view(I, {motion, px(X), py(Y)}, S),
    epxw:invalidate(),
    S1.

key_press({key_press, Sym, _Mod, _Code}, S = #{tiles := Tiles})
  when Sym =:= $\s; Sym =:= $w; Sym =:= $g; Sym =:= $m; Sym =:= $t; Sym =:= $r ->
    Tiles1 = [T#{view => glp_view:input({key, Sym}, V)} || T = #{view := V} <- Tiles],
    epxw:invalidate(),
    S#{tiles => Tiles1};
key_press(_, S) -> S.

handle_info(tick, S = #{tiles := Tiles, last := Last}) ->
    Now = now_ms(),
    Dt = (Now - Last) / 1000,
    Tiles1 = [T#{view => glp_view:tick(V, Dt)} || T = #{view := V} <- Tiles],
    erlang:send_after(?TICK, self(), tick),
    epxw:invalidate(),
    {noreply, report(S#{tiles => Tiles1, last => Now})};
handle_info(_, S) ->
    {noreply, S}.

%% draw time per frame on stdout, every 5 s
report(S = #{stats := {N, Us}}) when N >= 150 ->
    io:format("glp_epxw: ~.1f ms per redraw (~w redraws)~n", [Us / N / 1000, N]),
    S#{stats => {0, 0}};
report(S) -> S.

update_view(I, Ev, S = #{tiles := Tiles}) ->
    T = #{view := V} = lists:nth(I, Tiles),
    S#{tiles => replace(I, T#{view => glp_view:input(Ev, V)}, Tiles)}.

%% the camera drags in screen pixels, whatever the zoom
px(X) -> {Sx, _} = epxw:scale(), X * Sx.
py(Y) -> {_, Sy} = epxw:scale(), Y * Sy.

xy({X, Y}) -> {X, Y};
xy({X, Y, _}) -> {X, Y}.

tile_at(X, Y, Tiles) -> tile_at(X, Y, Tiles, 1).
tile_at(_, _, [], _) -> none;
tile_at(X, Y, [#{rect := {TX, TY, TW, TH}} | _], I)
  when X >= TX, X < TX + TW, Y >= TY, Y < TY + TH -> I;
tile_at(X, Y, [_ | Ts], I) -> tile_at(X, Y, Ts, I + 1).

replace(1, X, [_ | T]) -> [X | T];
replace(I, X, [H | T]) -> [H | replace(I - 1, X, T)].

intersect({X0, Y0, W0, H0}, {X1, Y1, W1, H1}) ->
    X = max(X0, X1), Y = max(Y0, Y1),
    {X, Y, min(X0 + W0, X1 + W1) - X, min(Y0 + H0, Y1 + H1) - Y}.

overlap(A, B) ->
    {_, _, W, H} = intersect(A, B),
    W > 0 andalso H > 0.

now_ms() -> erlang:monotonic_time(millisecond).
