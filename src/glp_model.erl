%%% @doc GPU side of a 3ds model: vertex buffers, materials, rendering.
%%%
%%%   {ok, Model} = glp_model:load("teapot.3ds"),     % current context
%%%   {ok, Model} = glp_model:load(File, #{texture_path => [Dir]}),
%%%   glp:exec(glp_model:render(Model, #{frame => 0})).
%%%
%%% Texture maps are looked up (name case ignored) in the model's own
%%% directory, then in texture_path, and read with epx_image.
%%%
%%% Rendering is commands-as-data (glp:exec/1).  Every node's world
%%% matrix is computed in Erlang from the keyframer hierarchy; an
%%% override can be applied per node (by name), it is multiplied into
%%% the node's local transform so children follow:
%%%
%%%   render(Model, #{override => #{<<"hour hand">> => RotMatrix}})
%%%   render(Model, #{override => fun(Name, Frame) -> Matrix | identity end})
-module(glp_model).
-export([load/1, load/2, build/1, build/2, render/2, bbox/1, bbox/2, node_names/1, info/1, free/1]).

-include("../include/gl.hrl").

load(File) -> load(File, #{}).

load(File, Opts) ->
    case glp_3ds:load(File) of
        {ok, M3} ->
            Dirs = [filename:dirname(File) | maps:get(texture_path, Opts, [])],
            {ok, build(M3, Opts#{texture_path => Dirs})};
        Error -> Error
    end.

build(M3) -> build(M3, #{}).

%% upload textures and meshes (needs a current glp context)
build(M3 = #{meshes := Meshes, materials := Mats0}, Opts) ->
    {Mats, Textures, Warnings} = load_textures(Mats0, maps:get(texture_path, Opts, [])),
    Gpu = maps:map(fun(_Name, Mesh) -> build_mesh(Mesh, Mats) end, Meshes),
    M3a = M3#{warnings => maps:get(warnings, M3, []) ++ Warnings},
    #{m3 => with_nodes(M3a), gpu => Gpu, textures => Textures,
      bbox => bbox3(maps:values(Meshes))}.

%% one GL texture per image file, shared by the materials that use it;
%% a material gets tex => TexId when its map could be loaded
load_textures(Mats, Dirs) ->
    maps:fold(
      fun(Name, Mat = #{texture := TexName}, {Ms, Texs, Ws}) when is_binary(TexName),
                                                                   TexName =/= <<>> ->
              case texture(TexName, Dirs, Texs) of
                  {ok, Id, Texs1} ->
                      {Ms#{Name => Mat#{tex => Id}}, Texs1, Ws};
                  {error, Why, Texs1} ->
                      W = lists:flatten(io_lib:format("texture ~ts: ~p", [TexName, Why])),
                      {Ms, Texs1, [W | Ws]}
              end;
         (_Name, _Mat, Acc) -> Acc
      end, {Mats, #{}, []}, Mats).

texture(TexName, Dirs, Texs) ->
    case maps:find(TexName, Texs) of
        {ok, {ok, Id}} -> {ok, Id, Texs};
        {ok, {error, Why}} -> {error, Why, Texs};
        error ->
            R = case glp_tex:find(TexName, Dirs) of
                    false -> {error, not_found};
                    File ->
                        case glp_tex:load(File) of
                            {ok, #{id := Id}} -> {ok, Id};
                            {error, Why} -> {error, Why}
                        end
                end,
            texture(TexName, Dirs, Texs#{TexName => R})
    end.

info(#{m3 := M3}) -> glp_3ds:summary(M3).

node_names(#{m3 := #{nodes := Nodes}}) -> [maps:get(name, N) || N <- Nodes].

bbox(#{bbox := B}) -> B.

%% bounding box without the hidden objects
bbox(Model, []) -> bbox(Model);
bbox(#{m3 := #{meshes := Ms}}, Hide) ->
    bbox3([M || {Name, M} <- maps:to_list(Ms), not lists:member(Name, Hide)]).

free(Model = #{gpu := Gpu}) ->
    glp:deleteBuffers([Vbo || #{groups := Gs} <- maps:values(Gpu),
                              #{vbo := Vbo} <- Gs]),
    case [Id || {ok, Id} <- maps:values(maps:get(textures, Model, #{}))] of
        [] -> ok;
        Ids -> glp:deleteTextures(Ids)
    end.

%% files without a keyframer: one root node per mesh at its mesh matrix
with_nodes(M3 = #{nodes := [], order := Order, meshes := Meshes}) ->
    Nodes = [#{id => I, name => Name, parent => -1, instance => undefined,
               pivot => {0.0, 0.0, 0.0},
               pos => [], rot => [], scl => [],
               fixed => maps:get(matrix, maps:get(Name, Meshes))}
             || {I, Name} <- lists:zip(lists:seq(0, length(Order) - 1), Order)],
    M3#{nodes => Nodes};
with_nodes(M3) -> M3.

%% ---------------------------------------------------------------------
%% mesh -> one vertex buffer per material group
%% ---------------------------------------------------------------------

build_mesh(#{verts := V, faces := Faces, smooth := Smooth0,
             face_mats := FM, matrix := Matrix} = Mesh, Mats) ->
    UV = maps:get(uv, Mesh, undefined),
    NF = length(Faces),
    Smooth = case Smooth0 of undefined -> lists:duplicate(NF, 1); S -> S end,
    Corners = corner_normals(V, Faces, Smooth),
    FaceData = list_to_tuple(lists:zip(Faces, Corners)),
    %% faces per material, unassigned faces get the default material
    Assigned = lists:foldl(fun({_, Ix}, Set) ->
                                   lists:foldl(fun(I, S) -> S#{I => true} end, Set, Ix)
                           end, #{}, FM),
    Rest = [I || I <- lists:seq(0, NF - 1), not maps:is_key(I, Assigned)],
    Groups0 = [{maps:get(Name, Mats, default_material()), Ix} || {Name, Ix} <- FM]
        ++ [{default_material(), Rest} || Rest =/= []],
    Groups = [upload(Mat, Ix, V, UV, FaceData) || {Mat, Ix} <- Groups0, Ix =/= []],
    #{groups => Groups, matrix => Matrix}.

default_material() ->
    #{name => <<"default">>, ambient => {0.3, 0.3, 0.3}, diffuse => {0.7, 0.7, 0.7},
      specular => {0.2, 0.2, 0.2}, shininess => 0.2, transparency => 0.0}.

%% textured groups (material map loaded and the mesh has mapping
%% coordinates) get position, normal and uv, 32 bytes per vertex,
%% others position and normal, 24 bytes
upload(Mat, Ix, V, UV, FaceData) ->
    Tex = case {maps:get(tex, Mat, none), UV} of
              {none, _} -> none;
              {_, undefined} -> none;
              {_, _} when tuple_size(UV) < tuple_size(V) -> none;
              {Id, _} -> Id
          end,
    Vert = case Tex of
               none -> fun(I, N) -> vertex(element(I + 1, V), N) end;
               _ -> fun(I, N) -> vertex(element(I + 1, V), N, element(I + 1, UV)) end
           end,
    Bin = [begin
               {{A, B, C}, {NA, NB, NC}} = element(I + 1, FaceData),
               [Vert(A, NA), Vert(B, NB), Vert(C, NC)]
           end || I <- Ix],
    [Vbo] = glp:genBuffers(1),
    glp:bindBuffer(?GL_ARRAY_BUFFER, Vbo),
    glp:bufferData(?GL_ARRAY_BUFFER, glp:data(Bin), ?GL_STATIC_DRAW),
    #{vbo => Vbo, count => 3 * length(Ix), tex => Tex,
      mat => material_cmds(Mat, Tex =/= none),
      transparent => maps:get(transparency, Mat, 0.0) > 0.01}.

vertex({X, Y, Z}, {NX, NY, NZ}) ->
    <<X:32/float-native, Y:32/float-native, Z:32/float-native,
      NX:32/float-native, NY:32/float-native, NZ:32/float-native>>.

%% 3ds v grows upwards, image rows are stored top first
vertex(P, N, {U, V}) ->
    <<(vertex(P, N))/binary, U:32/float-native, (1.0 - V):32/float-native>>.

%% a texture map replaces the diffuse colour (the texture is modulated
%% by the lit white material)
material_cmds(M, true) ->
    material_cmds(M#{ambient => {1.0, 1.0, 1.0}, diffuse => {1.0, 1.0, 1.0}}, false);
material_cmds(#{ambient := {AR, AG, AB}, diffuse := {DR, DG, DB},
                specular := {SR, SG, SB}, shininess := Sh} = M, false) ->
    Alpha = 1.0 - maps:get(transparency, M, 0.0),
    [{materialfv, ?GL_FRONT_AND_BACK, ?GL_AMBIENT, {AR, AG, AB, Alpha}},
     {materialfv, ?GL_FRONT_AND_BACK, ?GL_DIFFUSE, {DR, DG, DB, Alpha}},
     {materialfv, ?GL_FRONT_AND_BACK, ?GL_SPECULAR, {SR, SG, SB, 1.0}},
     {materialf, ?GL_FRONT_AND_BACK, ?GL_SHININESS, min(128.0, Sh * 128.0)}].

%% smoothing groups: a corner gets the (area weighted) sum of the normals
%% of the faces around its vertex that share a smoothing group with the
%% face; smoothing group 0 means flat
corner_normals(V, Faces, Smooth) ->
    FNs = [face_normal(V, F) || F <- Faces],
    Adj = lists:foldl(
            fun({{A, B, C}, S, FN}, Acc) ->
                    E = {S, FN},
                    Acc1 = maps:update_with(A, fun(L) -> [E | L] end, [E], Acc),
                    Acc2 = maps:update_with(B, fun(L) -> [E | L] end, [E], Acc1),
                    maps:update_with(C, fun(L) -> [E | L] end, [E], Acc2)
            end, #{}, lists:zip3(Faces, Smooth, FNs)),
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

bbox3(Meshes) ->
    Vs = lists:append([tuple_to_list(maps:get(verts, M)) || M <- Meshes]),
    case Vs of
        [] -> {{-1.0, -1.0, -1.0}, {1.0, 1.0, 1.0}};
        [{X0, Y0, Z0} | _] ->
            lists:foldl(fun({X, Y, Z}, {{AX, AY, AZ}, {BX, BY, BZ}}) ->
                                {{min(X, AX), min(Y, AY), min(Z, AZ)},
                                 {max(X, BX), max(Y, BY), max(Z, BZ)}}
                        end, {{X0, Y0, Z0}, {X0, Y0, Z0}}, Vs)
    end.

%% ---------------------------------------------------------------------
%% rendering
%% ---------------------------------------------------------------------

render(#{m3 := M3, gpu := Gpu}, Opts) ->
    {Start, _} = maps:get(frames, M3),
    Frame = maps:get(frame, Opts, Start),
    Override = override_fun(maps:get(override, Opts, #{})),
    Hide = maps:get(hide, Opts, []),
    Worlds = glp_3ds:node_matrices(M3, {Frame, Override}),
    Draws = [{G, MM}
             || {_Id, {Node, World}} <- lists:sort(maps:to_list(Worlds)),
                not lists:member(maps:get(name, Node), Hide),
                {ok, #{groups := Gs, matrix := MeshM}} <- [mesh_of(Node, Gpu)],
                MM <- [glp_3ds:mesh_matrix(World, Node, MeshM)],
                G <- Gs],
    Opaque = [draw(G, MM) || {G = #{transparent := false}, MM} <- Draws],
    Transp = [draw(G, MM) || {G = #{transparent := true}, MM} <- Draws],
    [Opaque,
     case Transp of
         [] -> [];
         _ -> [{enable, ?GL_BLEND},
               {blendFunc, ?GL_SRC_ALPHA, ?GL_ONE_MINUS_SRC_ALPHA},
               {depthMask, false}, Transp, {depthMask, true},
               {disable, ?GL_BLEND}]
     end].

draw(#{vbo := Vbo, count := N, mat := Mat, tex := none}, MM) ->
    [pushMatrix, {multMatrixf, MM}, Mat,
     {bindBuffer, ?GL_ARRAY_BUFFER, Vbo},
     {vertexPointer, 3, ?GL_FLOAT, 24, 0},
     {normalPointer, ?GL_FLOAT, 24, 12},
     {drawArrays, ?GL_TRIANGLES, 0, N},
     popMatrix];
draw(#{vbo := Vbo, count := N, mat := Mat, tex := Tex}, MM) ->
    [pushMatrix, {multMatrixf, MM}, Mat,
     {enable, ?GL_TEXTURE_2D}, {bindTexture, ?GL_TEXTURE_2D, Tex},
     {enableClientState, ?GL_TEXTURE_COORD_ARRAY},
     {bindBuffer, ?GL_ARRAY_BUFFER, Vbo},
     {vertexPointer, 3, ?GL_FLOAT, 32, 0},
     {normalPointer, ?GL_FLOAT, 32, 12},
     {texCoordPointer, 2, ?GL_FLOAT, 32, 24},
     {drawArrays, ?GL_TRIANGLES, 0, N},
     {disableClientState, ?GL_TEXTURE_COORD_ARRAY},
     {bindTexture, ?GL_TEXTURE_2D, 0}, {disable, ?GL_TEXTURE_2D},
     popMatrix].

mesh_of(#{instance := I, name := Name}, Gpu) when is_binary(I), I =/= <<>> ->
    case maps:find(Name, Gpu) of
        error -> maps:find(I, Gpu);
        Found -> Found
    end;
mesh_of(#{name := Name}, Gpu) ->
    maps:find(Name, Gpu).

override_fun(F) when is_function(F, 2) ->
    fun(#{name := Name}, Frame) -> F(Name, Frame) end;
override_fun(Map) when is_map(Map) ->
    fun(#{name := Name}, _Frame) -> maps:get(Name, Map, identity) end.
