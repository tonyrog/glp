%%% @doc A list window next to the viewer: rows of text in a tree, drawn
%%% with plain epx (no GL).  It knows nothing of models or rigs: the
%%% owner gives it rows and gets back what the user did.
%%%
%%%   O = glp_outline:new(#{x => X, y => Y, width => W, height => H}),
%%%   O1 = glp_outline:set_rows(O, Rows),    then draw/1
%%%   {O2, Outs} = glp_outline:event(EpxEvent, O1)
%%%
%%% Row = #{key   => term(),          what the row is, for the owner
%%%         depth => integer(),
%%%         text  => iodata(),
%%%         fold  => open | closed | leaf,
%%%         mark  => none | sel | set | part | head | warn | dim | edit}
%%% Outs: {click, Key} | {fold, Key} | {drop, FromKey, ToKey} | {key, K}
%%%       | close
%%%
%%% Mouse: click a row, click the +/- to fold, drag a row onto another
%%% (drop), wheel scrolls.  Keys are passed on.
-module(glp_outline).
-export([new/1, close/1, set_rows/2, draw/1, event/2, win/1, show_key/2]).

-define(BG, {255, 30, 32, 38}).
-define(FG, {0, 220, 222, 228}).          %% text: alpha 0, see draw_text
-define(INDENT, 14).

new(Opts) ->
    epx:start(),
    X = maps:get(x, Opts, 0), Y = maps:get(y, Opts, 60),
    W = maps:get(width, Opts, 340), H = maps:get(height, Opts, 700),
    Win = epx:window_create(X, Y, W, H,
                            [key_press, key_release, button_press, button_release,
                             motion, left, wheel, resize]),
    epx:window_attach(Win),
    epx:window_adjust(Win, [{name, maps:get(title, Opts, "glp outline")}]),
    Font = font(),
    Asc = case Font of undefined -> 12; _ -> epx:font_info(Font, ascent) end,
    Desc = case Font of undefined -> 3; _ -> epx:font_info(Font, descent) end,
    O = #{win => Win, w => W, h => H, pix => pixmap(W, H), font => Font,
          asc => Asc, lh => Asc + Desc + 4, rows => [], top => 0,
          press => none},
    draw(O).

font() ->
    try epx_font:match([{name, "Arial"}, {size, 13}]) of
        {ok, F} -> F;
        _ -> undefined
    catch _:_ -> undefined
    end.

pixmap(W, H) ->
    P = epx:pixmap_create(max(1, W), max(1, H), argb),
    epx:pixmap_attach(P),
    P.

close(#{win := Win, pix := Pix}) ->
    epx:pixmap_detach(Pix),
    epx:window_detach(Win).

win(#{win := Win}) -> Win.

set_rows(O, Rows) -> O#{rows => Rows}.

%% scroll so that the row with Key is visible
show_key(O = #{rows := Rows, top := Top, h := H, lh := LH}, Key) ->
    case index(Key, Rows, 0) of
        none -> O;
        I ->
            Vis = max(1, H div LH),
            Top1 = if I < Top -> I;
                      I >= Top + Vis -> I - Vis + 1;
                      true -> Top
                   end,
            O#{top => Top1}
    end.

index(_, [], _) -> none;
index(K, [#{key := K} | _], I) -> I;
index(K, [_ | T], I) -> index(K, T, I + 1).

%% ---------------------------------------------------------------------

draw(O = #{win := Win, pix := Pix, w := W, h := H, rows := Rows, top := Top0,
           lh := LH, asc := Asc, font := Font}) ->
    Vis = max(1, H div LH),
    Top = max(0, min(Top0, length(Rows) - Vis)),
    epx:pixmap_fill(Pix, ?BG),
    case Font of undefined -> ok; _ -> epx_gc:set_font(Font) end,
    Shown = lists:sublist(lists:nthtail(min(Top, length(Rows)), Rows), Vis + 1),
    lists:foldl(fun(Row, Y) -> draw_row(Pix, Row, Y, W, LH, Asc, Font), Y + LH end, 0, Shown),
    %% scroll bar
    N = length(Rows),
    [begin
         BH = max(12, H * Vis div N),
         BY = (H - BH) * Top div max(1, N - Vis),
         epx_gc:set_fill_style(solid),
         epx_gc:set_fill_color({255, 70, 74, 84}),
         epx:draw_rectangle(Pix, {W - 5, BY, 4, BH})
     end || N > Vis],
    epx:pixmap_draw(Pix, Win, 0, 0, 0, 0, W, H),
    epx:sync(Win),
    O#{top => Top}.

draw_row(Pix, Row = #{depth := D, text := Text}, Y, W, LH, Asc, Font) ->
    case mark_colour(maps:get(mark, Row, none)) of
        none -> ok;
        C ->
            epx_gc:set_fill_style(solid),
            epx_gc:set_fill_color(C),
            epx:draw_rectangle(Pix, {0, Y, W, LH})
    end,
    X = 6 + D * ?INDENT,
    Base = Y + 2 + Asc,
    Fold = case maps:get(fold, Row, leaf) of
               open -> "-";
               closed -> "+";
               leaf -> ""
           end,
    case Font of
        undefined -> ok;
        _ ->
            epx_gc:set_foreground_color(text_colour(maps:get(mark, Row, none))),
            [epx:draw_string(Pix, X, Base, Fold) || Fold =/= ""],
            epx:draw_utf8(Pix, X + 12, Base, Text)
    end.

mark_colour(sel) -> {255, 40, 90, 120};
mark_colour(set) -> {255, 35, 90, 45};
mark_colour(part) -> {255, 110, 70, 25};
mark_colour(head) -> {255, 48, 50, 60};
mark_colour(edit) -> {255, 90, 90, 30};
mark_colour(_) -> none.

%% epx draws glyphs with the colour's alpha inverted: 0 is opaque
text_colour(warn) -> {0, 255, 110, 90};
text_colour(dim) -> {0, 130, 132, 140};
text_colour(head) -> {0, 255, 210, 120};
text_colour(_) -> ?FG.

%% ---------------------------------------------------------------------

event(close, O) -> {O, [close]};
event({resize, {W, H, _}}, O = #{pix := Old}) ->
    epx:pixmap_detach(Old),
    {draw(O#{w => W, h => H, pix => pixmap(W, H)}), []};
event({key_press, Sym, _, _}, O) -> {O, [{key, Sym}]};
event({button_press, [wheel_up], _}, O = #{top := T}) ->
    {draw(O#{top => max(0, T - 3)}), []};
event({button_press, [wheel_down], _}, O = #{top := T}) ->
    {draw(O#{top => T + 3}), []};
event({button_press, [left], {X, Y, _}}, O) ->
    {O#{press => {row_at(O, Y), X}}, []};
event({button_release, _, {_X, Y, _}}, O = #{press := {From, PX}}) ->
    To = row_at(O, Y),
    O1 = O#{press => none},
    case {From, To} of
        {none, _} -> {O1, []};
        {#{key := K} = Row, #{key := K}} ->
            FoldX = 6 + maps:get(depth, Row) * ?INDENT,
            case maps:get(fold, Row, leaf) =/= leaf andalso PX >= FoldX - 2 andalso PX < FoldX + 12 of
                true -> {O1, [{fold, K}]};
                false -> {O1, [{click, K}]}
            end;
        {#{key := K1}, #{key := K2}} -> {O1, [{drop, K1, K2}]};
        {#{key := K1}, none} -> {O1, [{drop, K1, none}]}
    end;
event(_, O) -> {O, []}.

row_at(#{rows := Rows, top := Top, lh := LH}, Y) ->
    I = Top + Y div LH,
    case I >= 0 andalso I < length(Rows) of
        true -> lists:nth(I + 1, Rows);
        false -> none
    end.
