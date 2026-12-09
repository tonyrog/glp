%%% @doc Stable ids for the parts of a model, from their content.  Pure
%%% Erlang, no GL.
%%%
%%% A node id in a loaded scene (an index or a name the importer made
%%% up) changes when the file is exported again, re-ordered or edited.
%%% What a rig saves instead is a reference made from what the node is:
%%%
%%%   {inst, Hash, At, Tris}    a node with a mesh: Hash of the mesh's
%%%                             geometry, At where it is (world centre in
%%%                             the rest pose), Tris its triangles.  Copies
%%%                             of a mesh share Hash and differ in At.
%%%   {group, Hash, At, Tris}   a node without a mesh: Hash of the sorted
%%%                             hashes below it (a Merkle tree), so the
%%%                             file order does not matter
%%%
%%% Hash is 16 hex digits (md5, ERTS only).  index/1 computes the
%%% reference of every node, resolve/2 finds the node of a reference
%%% in the scene as it is now:
%%%   exact   same hash; of several copies the one nearest At
%%%   fuzzy   same kind, triangles within 10%, nearest At, within a
%%%           tenth of the model's size: a part that was edited a little
%%%   error   not found, shown as unresolved, never guessed further
-module(glp_ident).
-export([index/1, ref/2, resolve/2, short/1, label/2]).

-type ref() :: {inst | group, string(), {float(), float(), float()}, integer()}.
-export_type([ref/0]).

%% #{refs => #{NodeId => Ref}, by_hash => #{Hash => [{Id, At}]},
%%   all => [{Id, Ref}], size => ModelDiagonal}
index(Scene = #{nodes := Nodes, meshes := Meshes}) ->
    MeshHash = maps:map(fun(_, M) -> mesh_hash(M) end, Meshes),
    MeshTris = maps:map(fun(_, #{prims := Ps}) ->
                                lists:sum([maps:get(count, P) div 3 || P <- Ps])
                        end, Meshes),
    {Start, _} = glp_scene:frames(Scene),
    Worlds = glp_scene:node_matrices(Scene, Start, fun(_, _) -> identity end),
    Children = lists:foldl(fun(#{id := Id, parent := P}, Acc) ->
                                   maps:update_with(P, fun(L) -> [Id | L] end, [Id], Acc)
                           end, #{}, Nodes),
    ById = maps:from_list([{Id, N} || N = #{id := Id} <- Nodes]),
    %% subtree hash and triangles, bottom up (memoised)
    Sub = lists:foldl(fun(#{id := Id}, Acc) -> sub(Id, ById, Children, MeshHash, MeshTris, Acc) end,
                      #{}, Nodes),
    Refs = maps:from_list(
             [{Id, make_ref(N, Scene, Worlds, Children, Sub, MeshHash, MeshTris)}
              || N = #{id := Id} <- Nodes, Id =/= '$up']),
    ByHash = maps:fold(fun(Id, {_, H, At, _}, Acc) ->
                               maps:update_with(H, fun(L) -> [{Id, At} | L] end, [{Id, At}], Acc)
                       end, #{}, Refs),
    {{X0, Y0, Z0}, {X1, Y1, Z1}} = glp_scene:bbox(Scene, Worlds, fun(_) -> true end),
    Size = math:sqrt((X1 - X0) * (X1 - X0) + (Y1 - Y0) * (Y1 - Y0) + (Z1 - Z0) * (Z1 - Z0)),
    #{refs => Refs, by_hash => ByHash, size => max(Size, 1.0e-6),
      all => [{Id, maps:get(Id, Refs)} || #{id := Id} <- Nodes, Id =/= '$up']}.

ref(#{refs := Refs}, Id) -> maps:get(Id, Refs, undefined).

sub(Id, ById, Children, MH, MT, Acc) ->
    case maps:find(Id, Acc) of
        {ok, _} -> Acc;
        error ->
            Kids = [K || K <- maps:get(Id, Children, []), K =/= Id],
            Acc1 = lists:foldl(fun(K, A) -> sub(K, ById, Children, MH, MT, A) end, Acc, Kids),
            Node = maps:get(Id, ById),
            {OwnH, OwnT} = case maps:get(mesh, Node, none) of
                               none -> {<<>>, 0};
                               M -> {list_to_binary(maps:get(M, MH)), maps:get(M, MT)}
                           end,
            KidHs = lists:sort([element(1, maps:get(K, Acc1)) || K <- Kids]),
            H = hex(erlang:md5([OwnH | KidHs])),
            T = OwnT + lists:sum([element(2, maps:get(K, Acc1)) || K <- Kids]),
            Acc1#{Id => {H, T}}
    end.

make_ref(#{id := Id, mesh := M}, Scene, Worlds, Children, Sub, MH, MT) ->
    case M of
        none ->
            {H, T} = maps:get(Id, Sub),
            {group, H, centre(Id, Scene, Worlds, Children), T};
        _ ->
            {inst, maps:get(M, MH), centre(Id, Scene, Worlds, #{}), maps:get(M, MT)}
    end.

%% world centre of the node's drawing (with what is below it when the
%% Children map is given), or its origin when it draws nothing
centre(Id, Scene, Worlds, Children) ->
    Ids = subtree(Id, Children),
    Drawn = [x || I <- Ids, #{mesh := M} <- [glp_scene:node(Scene, I)], M =/= none],
    case Drawn of
        [] ->
            case maps:find(Id, Worlds) of
                {ok, {_, W}} -> round3(glp_mat:transform(W, {0.0, 0.0, 0.0}));
                error -> {0.0, 0.0, 0.0}
            end;
        _ ->
            {{X0, Y0, Z0}, {X1, Y1, Z1}} =
                glp_scene:bbox(Scene, Worlds, fun(#{id := I}) -> lists:member(I, Ids) end),
            round3({(X0 + X1) / 2, (Y0 + Y1) / 2, (Z0 + Z1) / 2})
    end.

subtree(Id, Children) ->
    [Id | lists:append([subtree(K, Children) || K <- maps:get(Id, Children, []), K =/= Id])].

%% geometry only: positions and indices (normals are often recomputed by
%% exporters, names and materials are renamed)
mesh_hash(#{prims := Prims}) ->
    hex(erlang:md5([[maps:get(positions, P),
                     case maps:get(indices, P, none) of
                         none -> <<>>;
                         {_, Bin} -> Bin
                     end] || P <- Prims])).

hex(<<B:8/binary, _/binary>>) ->
    lists:flatten([io_lib:format("~2.16.0b", [X]) || <<X>> <= B]).

round3({X, Y, Z}) -> {r(X), r(Y), r(Z)}.
r(V) -> round(V * 1000) / 1000.

%% ---------------------------------------------------------------------

%% {exact, Id} | {fuzzy, Id} | error
resolve({Kind, H, At, Tris}, Ix = #{by_hash := ByHash, all := All, size := Size}) ->
    case maps:find(H, ByHash) of
        {ok, Cands} -> {exact, nearest(At, Cands)};
        error ->
            Cands = [{Id, A} || {Id, {K, _, A, T}} <- All, K =:= Kind,
                                abs(T - Tris) =< max(1, Tris div 10)],
            case Cands of
                [] -> error;
                _ ->
                    Id = nearest(At, Cands),
                    {_, _, A, _} = ref(Ix, Id),
                    case dist(A, At) =< Size / 10 of
                        true -> {fuzzy, Id};
                        false -> error
                    end
            end
    end;
resolve(_, _) -> error.

nearest(At, Cands) ->
    {_, Id} = lists:min([{dist(At, A), Id} || {Id, A} <- Cands]),
    Id.

dist({X0, Y0, Z0}, {X1, Y1, Z1}) ->
    math:sqrt((X1 - X0) * (X1 - X0) + (Y1 - Y0) * (Y1 - Y0) + (Z1 - Z0) * (Z1 - Z0)).

%% the first 8 hex digits, for display
short({_, H, _, _}) -> lists:sublist(H, 8);
short(_) -> "?".

%% "name  a3f9c2e1" or just the hash when the file has no real name
label(Name, Ref) ->
    N = string:trim(Name),
    case N of
        "" -> short(Ref);
        <<>> -> short(Ref);
        _ -> [N, "  ", short(Ref)]
    end.
