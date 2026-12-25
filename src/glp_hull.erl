%%% @author Tony Rogvall <tony@rogvall.se>
%%% @copyright (C) 2026, Tony Rogvall
%%% @doc
%%%    The convex hull of a set of 3D points (incremental: a point
%%%    outside the hull removes the faces it sees and is joined to their
%%%    horizon).  Faces are flat, counter clockwise seen from outside.
%%% @end
%%% Created : 25 Dec 2026 by Tony Rogvall <tony@rogvall.se>

-module(glp_hull).

-export([hull/1, mesh/1]).

%% Points: [{X,Y,Z}] -> [{A,B,C}] triangles over the unique points, as
%% {Points, Tris} (Points a tuple); [] for less than a solid (all points
%% in a plane or fewer than 4)
hull(Points0) ->
    Points = unique(Points0),
    P = list_to_tuple(Points),
    case tuple_size(P) < 4 of
        true -> {P, []};
        false ->
            Eps = 1.0e-9 * max(1.0, extent(Points)),
            case start(P, Eps) of
                false -> {P, []};
                {Faces0, Used} ->
                    Rest = [I || I <- lists:seq(1, tuple_size(P)),
                                 not lists:member(I, Used)],
                    Faces = lists:foldl(fun(I, Fs) -> add(I, P, Fs, Eps) end,
                                        Faces0, Rest),
                    {P, [{A, B, C} || {A, B, C, _, _} <- Faces]}
            end
    end.

%% -> {Positions, Normals, Tris} with a vertex per face corner (flat)
mesh(Points) ->
    {P, Tris} = hull(Points),
    {Pos, Nrm, Ts, _} =
        lists:foldl(fun({A, B, C}, {Ps, Ns, Tt, K}) ->
                            Pa = element(A, P), Pb = element(B, P), Pc = element(C, P),
                            N = normal(Pa, Pb, Pc),
                            {[Pc, Pb, Pa | Ps], [N, N, N | Ns],
                             [{K, K + 1, K + 2} | Tt], K + 3}
                    end, {[], [], [], 0}, Tris),
    {lists:reverse(Pos), lists:reverse(Nrm), lists:reverse(Ts)}.

%% ---------------------------------------------------------------------

unique(Points) ->
    Round = fun(V) -> round(V * 1.0e9) end,
    maps:values(maps:from_list([{{Round(X), Round(Y), Round(Z)},
                                 {float(X), float(Y), float(Z)}}
                                || {X, Y, Z} <- Points])).

extent(Points) ->
    lists:max([max(abs(X), max(abs(Y), abs(Z))) || {X, Y, Z} <- Points]).

%% the first tetrahedron: extreme points, as far apart as possible
start(P, Eps) ->
    Is = lists:seq(1, tuple_size(P)),
    I0 = argmax(fun(I) -> element(1, element(I, P)) end, Is),
    P0 = element(I0, P),
    I1 = argmax(fun(I) -> len2(sub(element(I, P), P0)) end, Is),
    P1 = element(I1, P),
    D01 = sub(P1, P0),
    I2 = argmax(fun(I) -> len2(cross(D01, sub(element(I, P), P0))) end, Is),
    P2 = element(I2, P),
    N = cross(D01, sub(P2, P0)),
    case math:sqrt(len2(N)) < Eps of
        true -> false;
        false ->
            I3 = argmax(fun(I) -> abs(dot(N, sub(element(I, P), P0))) end, Is),
            P3 = element(I3, P),
            Vol = dot(N, sub(P3, P0)),
            case abs(Vol) < Eps * math:sqrt(len2(N)) of
                true -> false;
                false ->
                    %% orient so that I3 is behind the first face
                    {A, B, C} = case Vol > 0 of
                                    true -> {I0, I2, I1};
                                    false -> {I0, I1, I2}
                                end,
                    Fs = [face(A, B, C, P), face(A, I3, B, P),
                          face(B, I3, C, P), face(C, I3, A, P)],
                    {Fs, [I0, I1, I2, I3]}
            end
    end.

face(A, B, C, P) ->
    Pa = element(A, P),
    N = cross(sub(element(B, P), Pa), sub(element(C, P), Pa)),
    {A, B, C, N, dot(N, Pa)}.

%% point I: the faces it sees go, the horizon is joined to it
add(I, P, Faces, Eps) ->
    X = element(I, P),
    {Seen, Kept} = lists:partition(
                     fun({_, _, _, N, D}) ->
                             dot(N, X) - D > Eps * math:sqrt(len2(N))
                     end, Faces),
    case Seen of
        [] -> Faces;
        _ ->
            Edges = lists:append([[{A, B}, {B, C}, {C, A}] || {A, B, C, _, _} <- Seen]),
            ES = maps:from_list([{E, true} || E <- Edges]),
            Horizon = [{A, B} || {A, B} <- Edges, not maps:is_key({B, A}, ES)],
            [face(A, B, I, P) || {A, B} <- Horizon] ++ Kept
    end.

argmax(F, [I | Is]) ->
    {Best, _} = lists:foldl(fun(J, {BI, BV}) ->
                                    V = F(J),
                                    case V > BV of true -> {J, V}; false -> {BI, BV} end
                            end, {I, F(I)}, Is),
    Best.

normal(A, B, C) ->
    {X, Y, Z} = cross(sub(B, A), sub(C, A)),
    L = math:sqrt(X * X + Y * Y + Z * Z),
    case L < 1.0e-30 of
        true -> {0.0, 0.0, 1.0};
        false -> {X / L, Y / L, Z / L}
    end.

sub({A, B, C}, {D, E, F}) -> {A - D, B - E, C - F}.
dot({A, B, C}, {D, E, F}) -> A * D + B * E + C * F.
len2(V) -> dot(V, V).
cross({A, B, C}, {D, E, F}) -> {B * F - C * E, C * D - A * F, A * E - B * D}.
