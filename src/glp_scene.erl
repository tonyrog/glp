%%% @doc The internal model format: what every importer produces and
%%% glp_model uploads and renders.  Pure Erlang, no GL.
%%%
%%%   {ok, Scene} = glp_scene:load("ToyCar.glb")
%%%
%%% Importers, by file extension (extensions/0):
%%%   .3ds              glp_3ds    keyframer, pivots, animation
%%%   .glb .gltf        glp_gltf
%%%   .obj .bzw         glp_e3d    via the wings e3d importers
%%%   .scad             glp_scad   OpenSCAD, evaluated with scad
%%%   .dxf              glp_scad   2D drawing: a plate per layer (scad)
%%%
%%% Coordinates are Z up: an importer tells the file's up axis
%%% (up => y | z, glTF and e3d are Y up), load/2 then puts a root node
%%% '$up' over a Y up model that turns it Z up; the option up => y | z
%%% overrides the importer's.  Texture coordinates have v = 0 at the top
%%% row of the image (the first row of the decoded image).
%%%
%%% Scene    = #{meshes    => #{MeshName => Mesh},
%%%              materials => #{MatName => Material},
%%%              nodes     => [Node],
%%%              frames    => {Start, End},     animation range (0,0 static)
%%%              objects   => [{Name, Verts, Tris}],   for info, file order
%%%              warnings  => [string()],
%%%              up        => y | z,           as read (z if absent)
%%%              format    => atom()}
%%% Node     = #{id, name => binary(), parent => Id | -1,
%%%              mesh  => MeshName | none,
%%%              local => m16() | fun((Frame) -> m16()),   parent space
%%%              post  => m16()}  applied between the node's world matrix
%%%                               and the mesh vertices (3ds: pivot and
%%%                               mesh matrix), identity if absent
%%% Mesh     = #{name, prims => [Prim], bbox => {{X,Y,Z}, {X,Y,Z}}}
%%% Prim     = #{material  => MatName | default,
%%%              positions => binary(),   float32 x,y,z (native)
%%%              normals   => binary(),   float32 x,y,z
%%%              uv        => binary() | none,       float32 u,v
%%%              indices   => none | {GLType, binary()},   triangles
%%%              count     => integer()}  vertices to draw (indices if any)
%%% Material = #{name, ambient, diffuse, specular => {R,G,B},
%%%              shininess => 0..1, transparency => 0..1,
%%%              texture => none | {file, Name} | {data, Mime, binary()},
%%%              two_sided => boolean()}
-module(glp_scene).
-export([load/1, load/2, extensions/0, importer/1]).
-export([node_matrices/3, bbox/2, bbox/3, info/1, frames/1, node_names/1]).
-export([subtree/2, node/2, hidden_fun/1]).
-export([default_material/0, material/1]).
-export([soup/5, positions_bbox/1, f32/1]).

extensions() -> [".3ds", ".glb", ".gltf", ".obj", ".bzw", ".stl", ".scad", ".dxf"].

importer(Filename) ->
    case string:lowercase(filename:extension(Filename)) of
        ".3ds" -> glp_3ds;
        ".glb" -> glp_gltf;
        ".gltf" -> glp_gltf;
        ".stl" -> glp_e3d;
        ".obj" -> glp_e3d;
        ".bzw" -> glp_e3d;
        ".scad" -> glp_scad;
        ".dxf" -> glp_scad;
        Ext -> {error, {unknown_format, Ext}}
    end.

load(Filename) -> load(Filename, #{}).

load(Filename, Opts) ->
    case importer(Filename) of
        {error, _} = E -> E;
        Mod ->
            Res = case Mod of
                      glp_scad -> glp_scad:scene(Filename, maps:without([up], Opts));
                      _ -> Mod:scene(Filename)
                  end,
            case Res of
                {ok, Scene} ->
                    Up = maps:get(up, Opts, maps:get(up, Scene, z)),
                    {ok, z_up(Scene#{up => Up})};
                Error -> Error
            end
    end.

%% a Y up model under a root node that turns it Z up
z_up(Scene = #{up := y, nodes := Nodes}) ->
    Root = #{id => '$up', name => <<"(y up)">>, parent => -1, mesh => none,
             local => glp_mat:rotate(90.0, 1.0, 0.0, 0.0)},
    Scene#{nodes => [Root | [case N of
                                 #{parent := -1} -> N#{parent => '$up'};
                                 _ -> N
                             end || N <- Nodes]]};
z_up(Scene) -> Scene.

node(#{nodes := Nodes}, Id) ->
    case [N || N = #{id := I} <- Nodes, I =:= Id] of
        [N | _] -> N;
        [] -> undefined
    end.

%% Id and all its descendants
subtree(#{nodes := Nodes}, Id) ->
    Children = lists:foldl(fun(#{id := I, parent := P}, Acc) ->
                                   maps:update_with(P, fun(L) -> [I | L] end, [I], Acc)
                           end, #{}, Nodes),
    subtree_(Children, [Id], []).

subtree_(_Children, [], Acc) -> lists:reverse(Acc);
subtree_(Children, [I | Is], Acc) ->
    subtree_(Children, maps:get(I, Children, []) ++ Is, [I | Acc]).

default_material() ->
    material(#{name => <<"default">>}).

%% fill in what an importer left out
material(M) ->
    maps:merge(#{name => <<>>, ambient => {0.3, 0.3, 0.3},
                 diffuse => {0.7, 0.7, 0.7}, specular => {0.2, 0.2, 0.2},
                 shininess => 0.2, transparency => 0.0, texture => none,
                 two_sided => false}, M).

frames(#{frames := F}) -> F;
frames(_) -> {0, 0}.

node_names(#{nodes := Nodes}) -> [maps:get(name, N) || N <- Nodes].

info(Scene) ->
    #{objects => maps:get(objects, Scene, []),
      materials => maps:keys(maps:get(materials, Scene, #{})),
      nodes => [{maps:get(id, N), maps:get(name, N), maps:get(parent, N)}
                || N <- maps:get(nodes, Scene, [])],
      frames => frames(Scene),
      warnings => maps:get(warnings, Scene, []),
      format => maps:get(format, Scene, undefined)}.

%% ---------------------------------------------------------------------
%% node hierarchy
%% ---------------------------------------------------------------------

%% World matrix of every node at Frame: #{Id => {Node, World}}.
%% Override(Node, Frame) -> m16() | identity is multiplied into the
%% node's local transform, so children follow.
node_matrices(#{nodes := Nodes}, Frame, Override) ->
    ById = maps:from_list([{maps:get(id, N), N} || N <- Nodes]),
    lists:foldl(fun(N, Acc) -> world(N, ById, Frame, Override, Acc) end,
                #{}, Nodes).

world(N = #{id := Id, parent := P}, ById, Frame, Override, Acc) ->
    case maps:is_key(Id, Acc) of
        true -> Acc;
        false ->
            Local0 = case maps:get(local, N) of
                         F when is_function(F, 1) -> F(Frame);
                         M -> M
                     end,
            Local = case Override(N, Frame) of
                        identity -> Local0;
                        X -> glp_mat:mul(Local0, X)
                    end,
            case maps:find(P, ById) of
                {ok, PN} when P =/= Id ->
                    Acc1 = world(PN, ById, Frame, Override, Acc),
                    {_, PM} = maps:get(P, Acc1),
                    Acc1#{Id => {N, glp_mat:mul(PM, Local)}};
                _ ->
                    Acc#{Id => {N, Local}}
            end
    end.

%% bounding box (world, first frame) of the nodes' meshes, without the
%% nodes named in Hide
bbox(Scene, Hide) ->
    {Start, _} = frames(Scene),
    Worlds = node_matrices(Scene, Start, fun(_, _) -> identity end),
    Hidden = hidden_fun(Hide),
    bbox(Scene, Worlds, fun(Node) -> not Hidden(Node) end).

%% Hide is a list of node names and node ids, or a map with them as keys:
%% fun(Node) -> true when Node is hidden
hidden_fun(Hide) when is_list(Hide) -> hidden_fun(maps:from_keys(Hide, true));
hidden_fun(Hide) when map_size(Hide) =:= 0 -> fun(_) -> false end;
hidden_fun(Hide) when is_map(Hide) ->
    fun(#{id := Id, name := Name}) -> is_map_key(Id, Hide) orelse is_map_key(Name, Hide);
       (#{id := Id}) -> is_map_key(Id, Hide)
    end.

%% bounding box of the meshes of the nodes Pred(Node) accepts, with the
%% world matrices from node_matrices/3
bbox(#{meshes := Meshes}, Worlds, Pred) ->
    Pts = [glp_mat:transform(M, C)
           || {Node, World} <- maps:values(Worlds),
              Pred(Node),
              {ok, #{bbox := Box}} <- [maps:find(maps:get(mesh, Node, none), Meshes)],
              M <- [glp_mat:mul(World, maps:get(post, Node, glp_mat:identity()))],
              C <- corners(Box)],
    points_bbox(Pts).

corners({{X0, Y0, Z0}, {X1, Y1, Z1}}) ->
    [{X, Y, Z} || X <- [X0, X1], Y <- [Y0, Y1], Z <- [Z0, Z1]].

points_bbox([]) -> {{-1.0, -1.0, -1.0}, {1.0, 1.0, 1.0}};
points_bbox([{X0, Y0, Z0} | _] = Pts) ->
    lists:foldl(fun({X, Y, Z}, {{AX, AY, AZ}, {BX, BY, BZ}}) ->
                        {{min(X, AX), min(Y, AY), min(Z, AZ)},
                         {max(X, BX), max(Y, BY), max(Z, BZ)}}
                end, {{X0, Y0, Z0}, {X0, Y0, Z0}}, Pts).

%% bounding box of a float32 x,y,z array
positions_bbox(Bin) ->
    points_bbox([{X, Y, Z} || <<X:32/float-native, Y:32/float-native,
                               Z:32/float-native>> <= Bin]).

f32(L) -> << <<F:32/float-native>> || F <- L >>.

%% ---------------------------------------------------------------------
%% triangle soup with smoothing group normals (3ds, e3d)
%% ---------------------------------------------------------------------

%% Verts: tuple of {X,Y,Z}; Faces: [{A,B,C}] (0 based); Smooth: smoothing
%% group bits per face (undefined: all smooth, 0: flat); UV: tuple of
%% {U,V} per vertex or undefined (already with v = 0 at the image top);
%% Groups: [{Material, [FaceIndex]}].  One unindexed Prim per group.
soup(Verts, Faces, Smooth0, UV0, Groups) ->
    NF = length(Faces),
    Smooth = case Smooth0 of undefined -> lists:duplicate(NF, 1); S -> S end,
    Corners = list_to_tuple(lists:zip(Faces, corner_normals(Verts, Faces, Smooth))),
    UV = case UV0 of
             undefined -> undefined;
             _ when tuple_size(UV0) < tuple_size(Verts) -> undefined;
             _ -> UV0
         end,
    [prim(Mat, Ix, Verts, UV, Corners) || {Mat, Ix} <- Groups, Ix =/= []].

prim(Mat, Ix, Verts, UV, Corners) ->
    Tris = [element(I + 1, Corners) || I <- Ix],
    P = fun(I) -> {X, Y, Z} = element(I + 1, Verts),
                  <<X:32/float-native, Y:32/float-native, Z:32/float-native>> end,
    N = fun({X, Y, Z}) ->
                <<X:32/float-native, Y:32/float-native, Z:32/float-native>> end,
    Pos = << <<(P(A))/binary, (P(B))/binary, (P(C))/binary>>
             || {{A, B, C}, _} <- Tris >>,
    Nrm = << <<(N(NA))/binary, (N(NB))/binary, (N(NC))/binary>>
             || {_, {NA, NB, NC}} <- Tris >>,
    T = case UV of
            undefined -> none;
            _ ->
                Q = fun(I) -> {U, V} = element(I + 1, UV),
                              <<U:32/float-native, V:32/float-native>> end,
                << <<(Q(A))/binary, (Q(B))/binary, (Q(C))/binary>>
                   || {{A, B, C}, _} <- Tris >>
        end,
    #{material => Mat, positions => Pos, normals => Nrm, uv => T,
      indices => none, count => 3 * length(Tris)}.

%% a corner gets the (area weighted) sum of the normals of the faces
%% around its vertex that share a smoothing group with the face;
%% smoothing group 0 means flat.  The sums are kept per vertex and
%% smoothing group value, a corner adds the few groups that share a bit
%% with its face (a vertex can have thousands of faces around it)
corner_normals(V, Faces, Smooth) ->
    FNs = [face_normal(V, F) || F <- Faces],
    Add = fun(Vi, S, FN, Acc) ->
                  maps:update_with(Vi, fun(G) -> maps:update_with(S, fun(N) -> add(N, FN) end,
                                                                  FN, G) end,
                                   #{S => FN}, Acc)
          end,
    Adj0 = lists:foldl(
             fun({_, 0, _}, Acc) -> Acc;
                ({{A, B, C}, S, FN}, Acc) -> Add(C, S, FN, Add(B, S, FN, Add(A, S, FN, Acc)))
             end, #{}, lists:zip3(Faces, Smooth, FNs)),
    Adj = maps:map(fun(_, G) -> maps:to_list(G) end, Adj0),
    [corners(F, S, FN, Adj) || {F, S, FN} <- lists:zip3(Faces, Smooth, FNs)].

corners(_, 0, FN, _Adj) ->
    N = normalize(FN), {N, N, N};
corners({A, B, C}, S, FN, Adj) ->
    {smooth(A, S, FN, Adj), smooth(B, S, FN, Adj), smooth(C, S, FN, Adj)}.

smooth(Vi, S, FN, Adj) ->
    Sum = lists:foldl(fun({S2, N2}, Acc) when S2 band S =/= 0 -> add(Acc, N2);
                         (_, Acc) -> Acc
                      end, {0.0, 0.0, 0.0}, maps:get(Vi, Adj)),
    case len(Sum) < 1.0e-20 of
        true -> normalize(FN);
        false -> normalize(Sum)
    end.

face_normal(V, {A, B, C}) ->
    {AX, AY, AZ} = element(A + 1, V),
    {BX, BY, BZ} = element(B + 1, V),
    {CX, CY, CZ} = element(C + 1, V),
    {UX, UY, UZ} = {BX - AX, BY - AY, BZ - AZ},
    {WX, WY, WZ} = {CX - AX, CY - AY, CZ - AZ},
    {UY * WZ - UZ * WY, UZ * WX - UX * WZ, UX * WY - UY * WX}.

add({A, B, C}, {D, E, F}) -> {A + D, B + E, C + F}.
len({X, Y, Z}) -> math:sqrt(X * X + Y * Y + Z * Z).
normalize(V = {X, Y, Z}) ->
    case len(V) of
        L when L < 1.0e-20 -> {0.0, 0.0, 1.0};
        L -> {X / L, Y / L, Z / L}
    end.
