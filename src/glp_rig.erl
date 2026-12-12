%%% @doc A rig on top of a model: parts made of the model's nodes, and
%%% actions (high level commands) that move the parts.  Pure Erlang, no
%%% GL.  The rig is kept as Erlang terms next to the model,
%%% Model ++ ".rig" (file:consult/1):
%%%
%%%   {model, "Buggy.gltf"}.
%%%   {alias, "hub_fl", {inst, "a3f9c2e1d4b70815", {57.96,4.0,4.8}, 412}}.
%%%   {part, body, #{nodes => [{group, "5e0c...", {...}, 52811}]}}.
%%%   {part, wheel_fl, #{nodes => ["hub_fl", {inst, ...}],
%%%                      parent => body,
%%%                      pivot => {X, Y, Z},       rest pose, world (Z up)
%%%                      axis => {AX, AY, AZ}}}.   world, unit
%%%   {action, forward, [{spin, [wheel_fl, {wheel_fr, -360}], 360}]}.
%%%   {action, look_left, [{to, head, 90, 0.5}]}.
%%%   {hidden, ["driver", {group, "77c1...", {...}, 1288}]}.
%%%
%%% Nodes are referred to by content (glp_ident refs) or by an alias of
%%% one; node ids of the loaded file are never saved.
%%%
%%% A part moves its nodes and what is below them in the model, unless
%%% that belongs to another part.  A part follows its parent part; with
%%% a pivot and an axis it also turns, by its angle (degrees), around
%%% the axis through the pivot.  A part without an axis is a group.
%%%
%%% Hidden nodes are not drawn, picked or framed, nor is anything below
%%% them in the model; the model file is never changed.  Parts and
%%% actions still move them.
%%%
%%% Action steps:
%%%   {spin, [Part | {Part, DegPerSec}], DegPerSec}  turn until stopped
%%%   {to, Part, Deg, Secs}        to the angle in Secs, then done
%%%   {swing, Part, Deg, Hz}       back and forth, until stopped
%%%   {set, Part, Deg}             at once
%%%   {move, Part, {DX, DY, DZ}}   move (units per second, in the parent
%%%                                part's frame, world for a root part)
%%%                                until stopped
%%%   {roll, Body, {DX, DY, DZ}, Speed, [Wheel | {Wheel, Radius}]}
%%%                                move Body along the direction at Speed
%%%                                (units per second) and turn every wheel
%%%                                so that it rolls without slipping on a
%%%                                ground with Z up: Speed / radius around
%%%                                the wheel's axis.  The radius is the
%%%                                wheel part's size across its axis (see
%%%                                radii/3), unless given.
%%% An action is done when it has only `to` and `set` steps and they are.
%%% A part keeps its angle and its offset when an action stops;
%%% stop_all/1 puts every part back.
%%%
%%% Later: {rig, Name, File, #{at => M}} to put rigs in rigs and scenes.
%%%
%%%   R = glp_rig:load(ModelFile),
%%%   Ix = glp_ident:index(Scene),
%%%   {Map, Unresolved} = glp_rig:resolve(R, Scene, Ix),  % node id -> part
%%%   Run1 = glp_rig:toggle(Run0, R, forward, T),
%%%   Run2 = glp_rig:advance(Run1, R, T1),
%%%   W = glp_rig:node_worlds(Map, glp_rig:matrices(R, glp_rig:angles(Run2))),
%%%   glp_model:render(Model, #{world => W, ...})
-module(glp_rig).
-export([new/1, load/1, save/1, file/1]).
-export([parts/1, part/2, add_part/3, set_part/3, delete_part/2,
         rename_part/3, next_name/1, children/2, movable/1]).
-export([aliases/1, alias/3, unalias/2, alias_of/2, deref/2]).
-export([actions/1, action/2, set_action/3, replace_action/4, delete_action/2]).
-export([resolve/3, part_nodes/2, matrices/2, matrices/3, node_worlds/2]).
-export([radii/3, radius/2]).
-export([run/0, run/1, set_radii/2, toggle/4, stop_all/1, advance/3,
         angles/1, moves/1, running/1]).
-export([hidden/1, hide/2, unhide/2, hidden_nodes/3]).
-export([print/1]).

%% ---------------------------------------------------------------------
%% file
%% ---------------------------------------------------------------------

file(ModelFile) when is_atom(ModelFile) -> atom_to_list(ModelFile) ++ ".rig";
file(ModelFile) -> ModelFile ++ ".rig".

new(ModelFile) ->
    #{file => file(ModelFile), model => filename:basename(ModelFile),
      aliases => [], parts => [], actions => [], hidden => []}.

load(ModelFile) ->
    R = new(ModelFile),
    case file:consult(file(ModelFile)) of
        {ok, Terms} ->
            lists:foldl(fun({alias, N, Ref}, Acc) -> alias(Acc, N, Ref);
                           ({part, N, P}, Acc) -> add_part(Acc, N, P);
                           ({action, N, Steps}, Acc) -> set_action(Acc, N, Steps);
                           ({hidden, Es}, Acc) -> lists:foldl(fun(E, A) -> hide(A, E) end, Acc, Es);
                           (_, Acc) -> Acc
                        end, R, Terms);
        {error, enoent} -> R;
        {error, Why} ->
            io:format("~s: ~p~n", [file(ModelFile), Why]),
            R
    end.

save(R = #{file := File, model := Model, aliases := As, parts := Ps, actions := Acts}) ->
    Text = [io_lib:format("%% glp rig, see glp_rig.erl~n{model, ~p}.~n~n", [Model]),
            [io_lib:format("{alias, ~p,~n ~p}.~n", [N, Ref]) || {N, Ref} <- As],
            [io_lib:format("{part, ~p,~n ~p}.~n", [N, P]) || {N, P} <- Ps],
            [io_lib:format("{action, ~p,~n ~p}.~n", [N, S]) || {N, S} <- Acts],
            [io_lib:format("{hidden,~n ~p}.~n", [Hs]) || Hs <- [hidden(R)], Hs =/= []]],
    case file:write_file(File, unicode:characters_to_binary(Text)) of
        ok -> {ok, R};
        Error -> Error
    end.

%% ---------------------------------------------------------------------
%% aliases: names for node references
%% ---------------------------------------------------------------------

aliases(#{aliases := As}) -> As.

%% Ref's name is Name (its old name, if any, goes); parts that name the
%% node, by its old name or by Ref, then use Name
alias(R = #{aliases := As}, Name, Ref) ->
    Old = alias_of(R, Ref),
    R1 = R#{aliases => lists:keystore(Name, 1, [A || A = {_, Rf} <- As, Rf =/= Ref],
                                      {Name, Ref})},
    entries(R1, fun(E) when E =:= Ref; E =:= Old -> Name; (E) -> E end).

%% the parts name the node by its ref again
unalias(R = #{aliases := As}, Name) ->
    case lists:keyfind(Name, 1, As) of
        {_, Ref} ->
            entries(R#{aliases => lists:keydelete(Name, 1, As)},
                    fun(E) when E =:= Name -> Ref; (E) -> E end);
        false -> R
    end.

entries(R = #{parts := Ps}, F) ->
    R#{parts => [{N, P#{nodes => [F(E) || E <- Ns]}} || {N, P = #{nodes := Ns}} <- Ps],
       hidden => [F(E) || E <- hidden(R)]}.

alias_of(#{aliases := As}, Ref) ->
    case lists:keyfind(Ref, 2, As) of
        {N, _} -> N;
        false -> none
    end.

%% a part's node entry (alias or ref) -> ref | undefined
deref(#{aliases := As}, Name) when is_list(Name) ->
    case lists:keyfind(Name, 1, As) of
        {_, Ref} -> Ref;
        false -> undefined
    end;
deref(_, Ref) -> Ref.

%% ---------------------------------------------------------------------
%% parts and actions, in file order
%% ---------------------------------------------------------------------

parts(#{parts := Ps}) -> [N || {N, _} <- Ps].

part(#{parts := Ps}, N) ->
    case lists:keyfind(N, 1, Ps) of
        {_, P} -> P;
        false -> undefined
    end.

add_part(R = #{parts := Ps}, N, P) ->
    P1 = maps:merge(#{nodes => [], parent => none, pivot => none, axis => none}, P),
    R#{parts => lists:keystore(N, 1, Ps, {N, P1})}.

set_part(R, N, Fun) ->
    case part(R, N) of
        undefined -> R;
        P -> add_part(R, N, Fun(P))
    end.

%% its children get its parent, actions forget it
delete_part(R = #{parts := Ps, actions := As}, N) ->
    Par = maps:get(parent, part(R, N), none),
    R#{parts => [{M, case P of #{parent := N} -> P#{parent => Par}; _ -> P end}
                 || {M, P} <- Ps, M =/= N],
       actions => [{A, [St || St <- Steps, not mentions(St, N)]} || {A, Steps} <- As]}.

mentions({spin, Js, _}, N) -> lists:member(N, Js) orelse lists:keymember(N, 1, Js);
mentions({roll, B, _, _, Ws}, N) ->
    B =:= N orelse lists:member(N, Ws) orelse lists:keymember(N, 1, Ws);
mentions(Step, N) -> element(2, Step) =:= N.

rename_part(R = #{parts := Ps, actions := As}, Old, New) ->
    Ren = fun(X) when X =:= Old -> New; (X) -> X end,
    R#{parts => [{Ren(M), P#{parent => Ren(maps:get(parent, P))}} || {M, P} <- Ps],
       actions => [{A, [rename_step(St, Ren) || St <- Steps]} || {A, Steps} <- As]}.

rename_step({spin, Js, Rate}, Ren) ->
    {spin, [case J of {X, Rt} -> {Ren(X), Rt}; X -> Ren(X) end || J <- Js], Rate};
rename_step({roll, B, Dir, Speed, Ws}, Ren) ->
    {roll, Ren(B), Dir, Speed, [case W of {X, Rd} -> {Ren(X), Rd}; X -> Ren(X) end || W <- Ws]};
rename_step(Step, Ren) when is_tuple(Step) ->
    setelement(2, Step, Ren(element(2, Step))).

children(#{parts := Ps}, N) -> [M || {M, #{parent := P}} <- Ps, P =:= N].

movable(#{pivot := P, axis := A}) -> P =/= none andalso A =/= none;
movable(_) -> false.

next_name(R) -> next_name(R, 1).
next_name(R, I) ->
    N = list_to_atom("part" ++ integer_to_list(I)),
    case part(R, N) of
        undefined -> N;
        _ -> next_name(R, I + 1)
    end.

actions(#{actions := As}) -> [N || {N, _} <- As].

action(#{actions := As}, N) ->
    case lists:keyfind(N, 1, As) of
        {_, S} -> S;
        false -> undefined
    end.

set_action(R = #{actions := As}, N, Steps) ->
    R#{actions => lists:keystore(N, 1, As, {N, Steps})}.

%% in place, possibly renamed
replace_action(R = #{actions := As}, Old, New, Steps) ->
    case lists:keymember(Old, 1, As) of
        true ->
            As1 = [case A of {Old, _} -> {New, Steps}; _ -> A end
                   || A <- As, element(1, A) =/= New orelse New =:= Old],
            R#{actions => As1};
        false -> set_action(R, New, Steps)
    end.

delete_action(R = #{actions := As}, N) ->
    R#{actions => lists:keydelete(N, 1, As)}.

%% ---------------------------------------------------------------------
%% geometry
%% ---------------------------------------------------------------------

%% {#{NodeId => Part}, [{Part, Entry}] unresolved, #{NodeId => fuzzy}}:
%% a node belongs to the nearest node, itself or above it in the model,
%% that a part names
resolve(R = #{parts := Ps}, #{nodes := Nodes}, Ix) ->
    {Named, Bad, Fuzzy} =
        lists:foldl(
          fun({P, #{nodes := Es}}, Acc) ->
                  lists:foldl(
                    fun(E, {N, B, F}) ->
                            case glp_ident:resolve(deref(R, E), Ix) of
                                {exact, Id} -> {N#{Id => P}, B, F};
                                {fuzzy, Id} -> {N#{Id => P}, B, F#{Id => fuzzy}};
                                error -> {N, [{P, E} | B], F}
                            end
                    end, Acc, Es)
          end, {#{}, [], #{}}, Ps),
    ById = maps:from_list([{Id, N} || N = #{id := Id} <- Nodes]),
    Map = maps:from_list([{Id, P} || #{id := Id} <- Nodes,
                                     P <- [owner(Id, ById, Named, 0)], P =/= none]),
    {Map, lists:reverse(Bad), Fuzzy}.

owner(_Id, _ById, _Named, Depth) when Depth > 1000 -> none;
owner(Id, ById, Named, Depth) ->
    case maps:find(Id, Named) of
        {ok, P} -> P;
        error ->
            case maps:find(Id, ById) of
                {ok, #{parent := Par}} when Par =/= Id -> owner(Par, ById, Named, Depth + 1);
                _ -> none
            end
    end.

part_nodes(Map, P) -> [Id || {Id, P1} <- maps:to_list(Map), P1 =:= P].

%% world matrix of every part at Angles (#{Part => Deg}, 0 if absent)
%% and Moves (#{Part => {X, Y, Z}}, none if absent):
%% parent * T(move) * T(pivot) * R(axis, angle) * T(-pivot)
matrices(R, Angles) -> matrices(R, Angles, #{}).

matrices(R = #{parts := Ps}, Angles, Moves) ->
    lists:foldl(fun({N, _}, Acc) -> pmatrix(N, R, {Angles, Moves}, Acc, 0) end, #{}, Ps).

pmatrix(N, R, Pose = {Angles, Moves}, Acc, Depth) ->
    case maps:find(N, Acc) of
        {ok, _} -> Acc;
        error ->
            P = #{parent := Par} = part(R, N),
            Own = case {movable(P), maps:get(N, Angles, 0.0)} of
                      {true, A} when A /= 0 ->
                          #{pivot := {PX, PY, PZ}, axis := {AX, AY, AZ}} = P,
                          glp_mat:mul([glp_mat:translate(PX, PY, PZ),
                                       glp_mat:rotate(float(A), AX, AY, AZ),
                                       glp_mat:translate(-PX, -PY, -PZ)]);
                      _ -> glp_mat:identity()
                  end,
            Own1 = case maps:find(N, Moves) of
                       {ok, {MX, MY, MZ}} ->
                           glp_mat:mul(glp_mat:translate(MX, MY, MZ), Own);
                       error -> Own
                   end,
            case Par =/= none andalso Par =/= N andalso part(R, Par) =/= undefined
                andalso Depth < 100 of
                true ->
                    Acc1 = pmatrix(Par, R, Pose, Acc, Depth + 1),
                    Acc1#{N => glp_mat:mul(maps:get(Par, Acc1), Own1)};
                false ->
                    Acc#{N => Own1}
            end
    end.

%% #{Part => Radius} for the parts that turn: half the size, in the rest
%% pose, of the part's nodes across its axis (what a wheel rolls on)
radii(#{parts := Ps}, Scene, Map) ->
    {Start, _} = glp_scene:frames(Scene),
    Worlds = glp_scene:node_matrices(Scene, Start, fun(_, _) -> identity end),
    maps:from_list(
      [{N, radius(Box, Axis)}
       || {N, P = #{axis := Axis}} <- Ps, movable(P),
          Ids <- [part_nodes(Map, N)], Ids =/= [],
          Sub <- [lists:usort(lists:append([glp_scene:subtree(Scene, I) || I <- Ids]))],
          Box <- [glp_scene:bbox(Scene, Worlds, fun(#{id := I}) -> lists:member(I, Sub) end)]]
    ).

%% half the box's extent across Axis (unit)
radius({{X0, Y0, Z0}, {X1, Y1, Z1}}, {AX, AY, AZ}) ->
    Across = fun(E, A) -> E * math:sqrt(max(0.0, 1.0 - A * A)) end,
    0.5 * lists:max([Across(X1 - X0, AX), Across(Y1 - Y0, AY), Across(Z1 - Z0, AZ)]).

%% node id -> world premultiplier, for glp_model:render(_, #{world => ...})
node_worlds(Map, PartMs) ->
    maps:filtermap(fun(_Id, P) ->
                           case maps:find(P, PartMs) of
                               {ok, M} -> {true, M};
                               error -> false
                           end
                   end, Map).

%% ---------------------------------------------------------------------
%% running actions
%% ---------------------------------------------------------------------

run() -> run(#{}).

%% Radii: #{Part => Radius}, for roll steps, from radii/3
run(Radii) -> #{angles => #{}, moves => #{}, running => [], last => undefined,
                radii => Radii}.

set_radii(Run, Radii) -> Run#{radii => Radii}.

angles(#{angles := A}) -> A.
moves(Run) -> maps:get(moves, Run, #{}).
running(#{running := Rs}) -> [N || {N, _, _} <- Rs].

%% start the action, or stop it if it runs
toggle(Run = #{running := Rs}, R, Name, T) ->
    case lists:keymember(Name, 1, Rs) of
        true -> Run#{running => lists:keydelete(Name, 1, Rs)};
        false ->
            case action(R, Name) of
                undefined -> Run;
                Steps ->
                    Run1 = advance(Run, R, T),
                    Start = maps:get(angles, Run1),
                    Run1#{running => Rs ++ [{Name, T, Start}],
                          angles => set_steps(Steps, Start)}
            end
    end.

set_steps(Steps, Angles) ->
    lists:foldl(fun({set, J, D}, A) -> A#{J => float(D)}; (_, A) -> A end, Angles, Steps).

stop_all(Run) -> Run#{running => [], angles => #{}, moves => #{}}.

advance(Run = #{last := undefined}, _R, T) -> Run#{last => T};
advance(Run = #{running := Rs, angles := A0, last := Last}, R, T) ->
    Dt = T - Last,
    Radii = maps:get(radii, Run, #{}),
    {{A1, M1}, Rs1} =
        lists:foldl(
          fun({Name, T0, Start} = Run1, {Pose, Keep}) ->
                  Steps = case action(R, Name) of
                              undefined -> [];
                              S -> S
                          end,
                  {Pose1, Done} = steps(Steps, Pose, Start, T - T0, Dt, R, Radii),
                  {Pose1, case Done of true -> Keep; false -> Keep ++ [Run1] end}
          end, {{A0, moves(Run)}, []}, Rs),
    Run#{angles => A1, moves => M1, running => Rs1, last => T}.

%% {{Angles, Moves}, Done}
steps(Steps, Pose, Start, Age, Dt, R, Radii) ->
    lists:foldl(
      fun({spin, Js, Rate}, {{Acc, M}, _}) ->
              {{lists:foldl(fun({J, Rt}, B) -> B#{J => maps:get(J, B, 0.0) + Rt * Dt};
                               (J, B) -> B#{J => maps:get(J, B, 0.0) + Rate * Dt}
                            end, Acc, Js), M}, false};
         ({swing, J, Deg, Hz}, {{Acc, M}, _}) ->
              {{Acc#{J => Deg * math:sin(2 * math:pi() * Hz * Age)}, M}, false};
         ({to, J, Deg, Secs}, {{Acc, M}, Done}) ->
              From = maps:get(J, Start, 0.0),
              F = case Secs =< 0 of true -> 1.0; false -> min(1.0, Age / Secs) end,
              {{Acc#{J => From + (Deg - From) * F}, M}, Done andalso F >= 1.0};
         ({move, J, V}, {{Acc, M}, _}) ->
              {{Acc, move(M, J, scale(V, Dt))}, false};
         ({roll, B, Dir, Speed, Ws}, {{Acc, M}, _}) ->
              D = unit(Dir),
              Acc1 = lists:foldl(
                       fun(W, AccW) ->
                               {J, Rd} = case W of
                                             {J0, Rd0} -> {J0, Rd0};
                                             J0 -> {J0, maps:get(J0, Radii, 0.0)}
                                         end,
                               AccW#{J => maps:get(J, AccW, 0.0)
                                          + roll_rate(R, J, D, Speed, Rd) * Dt}
                       end, Acc, Ws),
              {{Acc1, move(M, B, scale(D, Speed * Dt))}, false};
         (_, {Pose1, Done}) -> {Pose1, Done}
      end, {Pose, true}, Steps).

%% degrees per second for wheel J rolling along unit D at Speed on a
%% ground with Z up: omega = (up x v) / r, turned onto the wheel's axis
roll_rate(R, J, D, Speed, Rd) when Rd > 0 ->
    case part(R, J) of
        #{axis := {AX, AY, _}} ->
            {DX, DY, _} = D,
            %% {0,0,1} x {DX,DY,DZ} = {-DY, DX, 0}
            W = (-DY * AX + DX * AY) * Speed / Rd,
            W * 180.0 / math:pi();
        _ -> 0.0
    end;
roll_rate(_R, _J, _D, _Speed, _Rd) -> 0.0.

move(M, J, {DX, DY, DZ}) ->
    {X, Y, Z} = maps:get(J, M, {0.0, 0.0, 0.0}),
    M#{J => {X + DX, Y + DY, Z + DZ}}.

scale({X, Y, Z}, F) -> {X * F, Y * F, Z * F}.

unit({X, Y, Z}) ->
    L = math:sqrt(X * X + Y * Y + Z * Z),
    case L > 0 of
        true -> {X / L, Y / L, Z / L};
        false -> {0.0, 0.0, 0.0}
    end.

%% ---------------------------------------------------------------------

%% ---------------------------------------------------------------------
%% hidden nodes: entries (alias or ref) whose subtrees are not drawn
%% ---------------------------------------------------------------------

hidden(R) -> maps:get(hidden, R, []).

hide(R, E) -> R#{hidden => (hidden(R) -- [E]) ++ [E]}.

%% E is an entry, or a ref that an alias names
unhide(R, E) ->
    Es = [E | [A || A <- [alias_of(R, E)], A =/= none]],
    R#{hidden => hidden(R) -- Es}.

%% {#{NodeId => true} of every hidden node (the subtrees),
%%  [{Entry, NodeId}] of the entries that resolve, [Entry] that do not}
hidden_nodes(R, #{nodes := Nodes}, Ix) ->
    Kids = lists:foldl(fun(#{id := Id, parent := P}, Acc) ->
                               maps:update_with(P, fun(L) -> [Id | L] end, [Id], Acc)
                       end, #{}, Nodes),
    {Roots, Bad} = lists:foldl(
                     fun(E, {Rs, Bs}) ->
                             case glp_ident:resolve(deref(R, E), Ix) of
                                 {_, Id} -> {[{E, Id} | Rs], Bs};
                                 error -> {Rs, [E | Bs]}
                             end
                     end, {[], []}, hidden(R)),
    Set = lists:foldl(fun({_, Id}, Acc) -> below(Id, Kids, Acc) end, #{}, Roots),
    {Set, lists:reverse(Roots), lists:reverse(Bad)}.

below(Id, Kids, Acc) ->
    case maps:is_key(Id, Acc) of
        true -> Acc;
        false -> lists:foldl(fun(K, A) -> below(K, Kids, A) end, Acc#{Id => true},
                             maps:get(Id, Kids, []))
    end.

print(R = #{parts := Ps, actions := As}) ->
    io:format("rig ~s: ~w alias(es), ~w part(s), ~w action(s)~n",
              [maps:get(file, R), length(aliases(R)), length(Ps), length(As)]),
    [io:format("  part ~p: ~w node(s)~s~s~n",
               [N, length(Ns), [[" parent ", atom_to_list(Par)] || Par =/= none],
                case movable(P) of
                    true -> [" axis ", vec(maps:get(axis, P)), " pivot ", vec(maps:get(pivot, P))];
                    false -> ""
                end])
     || {N, P = #{nodes := Ns, parent := Par}} <- Ps],
    [io:format("  ~w action ~p: ~p~n", [I, N, S])
     || {I, {N, S}} <- lists:zip(lists:seq(1, length(As)), As)],
    [io:format("  hidden: ~p~n", [Hs]) || Hs <- [hidden(R)], Hs =/= []],
    ok.

vec({X, Y, Z}) -> io_lib:format("{~.3g,~.3g,~.3g}", [float(X), float(Y), float(Z)]);
vec(none) -> "none".
