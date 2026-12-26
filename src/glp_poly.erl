%%% @author Tony Rogvall <tony@rogvall.se>
%%% @copyright (C) 2026, Tony Rogvall
%%% @doc
%%%    2D polygons: triangulation (with holes) and the solids made of
%%%    them, as OpenSCAD makes them.
%%%
%%%    A shape is a list of contours, each a list of {X, Y}, filled even
%%%    odd (a contour inside one contour is a hole, inside two an island
%%%    again).  Triangulation: the holes are joined to their outer
%%%    contour by a bridge to a vertex they can see, then ears are cut.
%%%
%%%    The solids are triangle meshes {Positions, Normals, Tris}, flat
%%%    (a vertex per triangle corner), oriented outwards.
%%% @end
%%% Created : 26 Dec 2026 by Tony Rogvall <tony@rogvall.se>

-module(glp_poly).

-export([triangulate/1, loops/1, hull/1]).
-export([linear_extrude/2, rotate_extrude/2, area/1]).

-define(EPS, 1.0e-12).

%% ---------------------------------------------------------------------
%% triangulation
%% ---------------------------------------------------------------------

%% Contours -> [{P1, P2, P3}] counter clockwise triangles (of points)
triangulate(Contours) ->
    lists:append([ears(merge(Outer, Holes)) || {Outer, Holes} <- nest(Contours)]).

%% the contours oriented: outer counter clockwise, holes clockwise
loops(Contours) ->
    lists:append([[Outer | Holes] || {Outer, Holes} <- nest(Contours)]).

area(C) ->
    {S, _} = lists:foldl(fun({X, Y}, {A, {PX, PY}}) -> {A + PX * Y - X * PY, {X, Y}} end,
                         {0.0, lists:last(C)}, C),
    S / 2.

%% even odd: the depth of a contour is the number of contours around it;
%% even is an outer one, odd a hole of the smallest outer one around it
nest(Contours0) ->
    Cs = [C || C <- [clean(C0) || C0 <- Contours0], length(C) >= 3,
               abs(area(C)) > ?EPS],
    Ix = lists:zip(lists:seq(1, length(Cs)), Cs),
    Around = fun({I, C}) -> [J || {J, D} <- Ix, J =/= I, inside(hd(C), D)] end,
    Depth = maps:from_list([{I, Around({I, C})} || {I, C} <- Ix]),
    Outer = [{I, ccw(C)} || {I, C} <- Ix, length(maps:get(I, Depth)) rem 2 =:= 0],
    Holes = [{I, cw(C)} || {I, C} <- Ix, length(maps:get(I, Depth)) rem 2 =:= 1],
    Parent = fun(I) ->
                     %% the outer one around it with the most around itself
                     Ps = [J || J <- maps:get(I, Depth),
                                length(maps:get(J, Depth)) rem 2 =:= 0],
                     lists:last(lists:sort(fun(A, B) ->
                                                   length(maps:get(A, Depth)) =<
                                                       length(maps:get(B, Depth))
                                           end, Ps))
             end,
    [{O, [H || {I, H} <- Holes, Parent(I) =:= J]} || {J, O} <- Outer].

clean(C) ->
    Fs = [{float(X), float(Y)} || {X, Y} <- C],
    Ds = dedup(Fs),
    case Ds of
        [] -> [];
        _ -> case near(hd(Ds), lists:last(Ds)) of
                 true -> lists:droplast(Ds);
                 false -> Ds
             end
    end.

dedup([A, B | T]) ->
    case near(A, B) of
        true -> dedup([A | T]);
        false -> [A | dedup([B | T])]
    end;
dedup(L) -> L.

near({X1, Y1}, {X2, Y2}) -> abs(X1 - X2) < 1.0e-9 andalso abs(Y1 - Y2) < 1.0e-9.

ccw(C) -> case area(C) > 0 of true -> C; false -> lists:reverse(C) end.
cw(C) -> case area(C) < 0 of true -> C; false -> lists:reverse(C) end.

%% even odd point in polygon
inside({PX, PY}, C) ->
    {In, _} = lists:foldl(
                fun({X, Y}, {Acc, {X0, Y0}}) ->
                        Cross = ((Y > PY) =/= (Y0 > PY)) andalso
                            (PX < (X0 - X) * (PY - Y) / (Y0 - Y) + X),
                        {Acc xor Cross, {X, Y}}
                end, {false, lists:last(C)}, C),
    In.

%% the holes into the outer contour, rightmost hole first, each by a
%% bridge from its rightmost vertex to the nearest vertex it sees
merge(Outer, Holes) ->
    Sorted = lists:sort(fun(A, B) -> maxx(A) >= maxx(B) end, Holes),
    merge_(Outer, Sorted).

merge_(L, []) -> L;
merge_(L, [H | Hs]) ->
    {M, HR} = rightmost(H),
    Edges = edges(L) ++ lists:append([edges(X) || X <- [H | Hs]]),
    N = length(L),
    T = list_to_tuple(L),
    Cands = lists:sort([{dist2(M, element(K, T)), K} || K <- lists:seq(1, N)]),
    K = bridge(Cands, M, T, N, Edges, H),
    {Before, After} = lists:split(K, L),
    P = element(K, T),
    merge_(Before ++ HR ++ [M, P] ++ After, Hs).

bridge([{_, K} | Ks], M, T, N, Edges, H) ->
    P = element(K, T),
    A = element(((K - 2 + N) rem N) + 1, T),
    B = element((K rem N) + 1, T),
    Mid = mid(P, M),
    case in_wedge(A, P, B, sub(M, P)) andalso not inside(Mid, H)
        andalso not lists:any(fun({E1, E2}) -> crosses(P, M, E1, E2) end, Edges) of
        true -> K;
        false -> bridge(Ks, M, T, N, Edges, H)
    end;
bridge([], _M, _T, _N, _Edges, _H) ->
    1.                                  % no visible vertex: degenerate input

%% H rotated to start at its rightmost vertex
rightmost(H) ->
    MX = maxx(H),
    {Pre, [M | Post]} = lists:splitwith(fun({X, _}) -> X < MX end, H),
    {M, [M | Post] ++ Pre}.

maxx(C) -> lists:max([X || {X, _} <- C]).

edges(C) -> lists:zip(C, tl(C) ++ [hd(C)]).

%% is D (from P) inside the polygon at P (prev A, next B, counter clockwise)
in_wedge(A, P, B, D) ->
    L1 = cross(sub(P, A), D) >= 0,
    L2 = cross(sub(B, P), D) >= 0,
    case cross(sub(P, A), sub(B, P)) >= 0 of
        true -> L1 andalso L2;                  % convex
        false -> L1 orelse L2                   % reflex
    end.

%% does segment P-M cross segment E1-E2 (touching at P or M is not)
crosses(P, M, E1, E2) ->
    case lists:any(fun(Q) -> near(Q, P) orelse near(Q, M) end, [E1, E2]) of
        true -> false;
        false ->
            D1 = cross(sub(M, P), sub(E1, P)),
            D2 = cross(sub(M, P), sub(E2, P)),
            D3 = cross(sub(E2, E1), sub(P, E1)),
            D4 = cross(sub(E2, E1), sub(M, E1)),
            ((D1 > 0 andalso D2 < 0) orelse (D1 < 0 andalso D2 > 0) orelse
             on(D1, P, M, E1) orelse on(D2, P, M, E2))
                andalso
                  ((D3 > 0 andalso D4 < 0) orelse (D3 < 0 andalso D4 > 0) orelse
                   on(D3, E1, E2, P) orelse on(D4, E1, E2, M))
    end.

%% Q on the segment A-B, D its cross product with A-B
on(D, A, B, Q) when abs(D) < ?EPS ->
    {AX, AY} = A, {BX, BY} = B, {QX, QY} = Q,
    QX >= min(AX, BX) - ?EPS andalso QX =< max(AX, BX) + ?EPS andalso
        QY >= min(AY, BY) - ?EPS andalso QY =< max(AY, BY) + ?EPS;
on(_, _, _, _) -> false.

%% ear clipping of a counter clockwise polygon (a bridged one has the
%% bridge vertices twice)
ears(Poly) -> ears(Poly, length(Poly), 0, []).

ears([A, B, C], _N, _Miss, Acc) ->
    case cross(sub(B, A), sub(C, A)) > ?EPS of
        true -> [{A, B, C} | Acc];
        false -> Acc
    end;
ears(Poly = [P | Rest], N, Miss, Acc) ->
    Prev = lists:last(Poly),
    Next = hd(Rest),
    Turn = cross(sub(P, Prev), sub(Next, P)),
    if
        Turn =< ?EPS, abs(Turn) =< ?EPS ->         % collinear: no triangle
            ears(Rest, N - 1, 0, Acc);
        Turn > 0 ->
            case empty(Prev, P, Next, tl(Rest)) of
                true -> ears(Rest, N - 1, 0, [{Prev, P, Next} | Acc]);
                false -> skip(Poly, N, Miss, Acc)
            end;
        true ->
            skip(Poly, N, Miss, Acc)
    end;
ears(_, _, _, Acc) -> Acc.

%% no ear here: the next vertex; after a whole round without one (bad
%% input) the vertex is cut anyway
skip([P | Rest], N, Miss, Acc) when Miss < N ->
    ears(Rest ++ [P], N, Miss + 1, Acc);
skip(Poly = [P | Rest], N, _Miss, Acc) ->
    Prev = lists:last(Poly),
    ears(Rest, N - 1, 0, [{Prev, P, hd(Rest)} | Acc]).

%% no other vertex in the triangle (a copy of a corner is not in it)
empty(A, B, C, Others) ->
    not lists:any(fun(Q) ->
                          not (near(Q, A) orelse near(Q, B) orelse near(Q, C))
                              andalso in_tri(Q, A, B, C)
                  end, Others).

in_tri(Q, A, B, C) ->
    cross(sub(B, A), sub(Q, A)) >= -?EPS andalso
        cross(sub(C, B), sub(Q, B)) >= -?EPS andalso
        cross(sub(A, C), sub(Q, C)) >= -?EPS.

%% the convex hull of points, counter clockwise (monotone chain)
hull(Points) ->
    Ps = lists:usort([{float(X), float(Y)} || {X, Y} <- Points]),
    case length(Ps) < 3 of
        true -> Ps;
        false ->
            Lower = chain(Ps),
            Upper = chain(lists:reverse(Ps)),
            lists:droplast(Lower) ++ lists:droplast(Upper)
    end.

chain(Ps) ->
    lists:reverse(lists:foldl(fun(P, Acc) -> push(P, Acc) end, [], Ps)).

push(P, [B, A | Rest]) ->
    case cross(sub(B, A), sub(P, A)) =< 0 of
        true -> push(P, [A | Rest]);
        false -> [P, B, A | Rest]
    end;
push(P, Acc) -> [P | Acc].

%% ---------------------------------------------------------------------
%% solids
%% ---------------------------------------------------------------------

%% Opts: height, center, twist (degrees at the top, clockwise as
%% OpenSCAD), slices, scale (number or {SX, SY}), extend (longer by
%% that at both ends)
linear_extrude(Contours, Opts) ->
    H0 = float(maps:get(height, Opts, 1.0)),
    %% extend: longer by that at both ends (twist and scale go on)
    E = float(maps:get(extend, Opts, 0.0)),
    H = H0 + 2 * E,
    Z0 = case maps:get(center, Opts, false) of true -> -H0 / 2; false -> 0.0 end - E,
    Twist = float(maps:get(twist, Opts, 0.0)),
    S = max(1, maps:get(slices, Opts, 1)),
    {SX, SY} = case maps:get(scale, Opts, 1.0) of
                   {A, B} -> {float(A), float(B)};
                   K -> {float(K), float(K)}
               end,
    Layer = fun(I, {X, Y}) ->
                    F = I / S,
                    G = (F * H - E) / H0,           % 0..1 over the given height
                    Ang = -Twist * G * math:pi() / 180,
                    KX = 1 + (SX - 1) * G, KY = 1 + (SY - 1) * G,
                    XS = X * KX, YS = Y * KY,
                    {XS * math:cos(Ang) - YS * math:sin(Ang),
                     XS * math:sin(Ang) + YS * math:cos(Ang),
                     Z0 + H * F}
            end,
    solid(Contours, S, Layer, true).

%% around the Z axis, the shape's X the radius and its Y the height;
%% Opts: angle (degrees), segments (for the whole angle)
rotate_extrude(Contours0, Opts) ->
    Angle = float(maps:get(angle, Opts, 360.0)),
    N = max(1, maps:get(segments, Opts, 32)),
    %% what is left of the axis is not swept (OpenSCAD wants none)
    Contours = [[{max(X, 0.0), Y} || {X, Y} <- C] || C <- Contours0],
    Sweep = fun(I, {X, Y}) ->
                    A = Angle * I / N * math:pi() / 180,
                    {X * math:cos(A), X * math:sin(A), Y}
            end,
    solid(Contours, N, Sweep, abs(Angle) < 360.0 - 1.0e-9).

%% the shape at steps 0..N by F(I, Point): the sides between steps, and
%% the shape itself at the ends when Caps
solid(Contours, N, F, Caps) ->
    Loops = loops(Contours),
    Sides = lists:append(
              [[T || I <- lists:seq(0, N - 1), {A, B} <- edges(L),
                     T <- quad(F(I, A), F(I, B), F(I + 1, B), F(I + 1, A))]
               || L <- Loops]),
    Ends = case Caps of
               true ->
                   Tris = triangulate(Contours),
                   [{F(0, C), F(0, B), F(0, A)} || {A, B, C} <- Tris] ++
                       [{F(N, A), F(N, B), F(N, C)} || {A, B, C} <- Tris];
               false -> []
           end,
    mesh(Sides ++ Ends).

quad(A, B, C, D) -> [{A, B, C}, {A, C, D}].

%% flat mesh, triangles without area dropped, outwards (by the sign of
%% the volume)
mesh(Tris0) ->
    Tris1 = [{T, N} || T = {A, B, C} <- Tris0,
                       begin N = cross3(sub3(B, A), sub3(C, A)), len3(N) > 1.0e-12 end],
    Vol = lists:sum([dot3(A, cross3(B, C)) || {{A, B, C}, _} <- Tris1]),
    Tris = case Vol < 0 of
               true -> [{{C, B, A}, neg3(N)} || {{A, B, C}, N} <- Tris1];
               false -> Tris1
           end,
    {Pos, Nrm, Ix, _} =
        lists:foldl(fun({{A, B, C}, N}, {Ps, Ns, Is, K}) ->
                            U = unit3(N),
                            {[C, B, A | Ps], [U, U, U | Ns], [{K, K + 1, K + 2} | Is], K + 3}
                    end, {[], [], [], 0}, Tris),
    {lists:reverse(Pos), lists:reverse(Nrm), lists:reverse(Ix)}.

%% ---------------------------------------------------------------------

sub({A, B}, {C, D}) -> {A - C, B - D}.
cross({A, B}, {C, D}) -> A * D - B * C.
mid({A, B}, {C, D}) -> {(A + C) / 2, (B + D) / 2}.
dist2({A, B}, {C, D}) -> (A - C) * (A - C) + (B - D) * (B - D).

sub3({A, B, C}, {D, E, F}) -> {A - D, B - E, C - F}.
dot3({A, B, C}, {D, E, F}) -> A * D + B * E + C * F.
cross3({A, B, C}, {D, E, F}) -> {B * F - C * E, C * D - A * F, A * E - B * D}.
neg3({A, B, C}) -> {-A, -B, -C}.
len3(V) -> math:sqrt(dot3(V, V)).
unit3(V = {A, B, C}) -> L = len3(V), {A / L, B / L, C / L}.
