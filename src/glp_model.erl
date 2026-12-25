%%% @doc GPU side of a model: vertex buffers, textures, rendering.  The
%%% model is read into the internal format (glp_scene) by the importer
%%% for its file type (.3ds, .glb/.gltf, .obj ...).
%%%
%%%   {ok, Model} = glp_model:load("teapot.3ds"),     % current context
%%%   {ok, Model} = glp_model:load(File, #{texture_path => [Dir]}),
%%%   glp:exec(glp_model:render(Model, #{frame => 0})).
%%%
%%% Texture files are looked up (name case ignored) in the model's own
%%% directory, then in texture_path, and read with epx_image; embedded
%%% images (glTF) are read from the model.
%%%
%%% Rendering is commands-as-data (glp:exec/1).  Every node's world
%%% matrix is computed in Erlang from the node hierarchy; an override
%%% can be applied per node (by name), it is multiplied into the node's
%%% local transform so children follow:
%%%
%%%   render(Model, #{override => #{<<"hour hand">> => RotMatrix}})
%%%   render(Model, #{override => fun(Name, Frame) -> Matrix | identity end})
%%%   render(Model, #{override => {node, fun(Node, Frame) -> ... end}})
%%%
%%% and world => #{NodeId => Matrix} premultiplies node world matrices
%%% (a rig, glp_rig).
%%%
%%% The vertex and normal arrays must be enabled (glEnableClientState).
%%%
%%% A scene with CSG products (csg => [#{pos, neg}], OpenSCAD) draws them
%%% with glp_csg; render(Model, #{csg => false}) draws every primitive
%%% whole instead (for wireframe).
%%%
%%% Opts for load/2: texture_path => [Dir], up => y | z (see glp_scene).
-module(glp_model).
-export([load/1, load/2, build/1, build/2, update/2, render/2, render_pick/2, free/1]).
-export([bbox/1, bbox/2, node_names/1, info/1, frames/1, triangles/1, scene/1]).

-include("../include/gl.hrl").

load(File) -> load(File, #{}).

load(File, Opts) ->
    case glp_scene:load(File, maps:with([up, t], Opts)) of
        {ok, Scene} ->
            Dirs = [filename:dirname(File) | maps:get(texture_path, Opts, [])],
            {ok, build(Scene, Opts#{texture_path => Dirs})};
        Error -> Error
    end.

build(Scene) -> build(Scene, #{}).

%% upload textures and meshes (needs a current glp context)
build(Scene = #{meshes := Meshes, materials := Mats0}, Opts) ->
    {Mats, Textures, Warnings} =
        load_textures(Mats0, maps:get(texture_path, Opts, [])),
    Gpu = maps:map(fun(_Name, Mesh) -> build_mesh(Mesh, Mats) end, Meshes),
    Scene1 = Scene#{warnings => maps:get(warnings, Scene, []) ++ Warnings},
    M = #{scene => Scene1, gpu => Gpu, textures => Textures,
          bbox => glp_scene:bbox(Scene1, [])},
    case maps:get(csg, Scene, []) of
        [] -> M;
        _ -> csg_init(M)
    end.

%% CSG needs shaders and float framebuffers: without them the model is
%% drawn without the booleans (every primitive whole), with a warning
csg_init(M = #{scene := Scene}) ->
    try glp_csg:init() of
        Csg -> M#{csg => Csg}
    catch
        error:Why ->
            W = lists:flatten(io_lib:format("CSG not available: ~P", [Why, 8])),
            io:format("~s~n", [W]),
            Ws = maps:get(warnings, Scene, []),
            M#{scene => Scene#{warnings => Ws ++ [W], csg => []}}
    end.

scene(#{scene := S}) -> S.

%% a new scene for the model (an animation step): the meshes it shares
%% with the old one, by name, keep their buffers, the others are
%% uploaded or freed.  The bounding box stays, so the camera does not
%% jump.  No textures (the scad scenes have none).
update(Model = #{gpu := Gpu0}, Scene = #{meshes := Meshes, materials := Mats}) ->
    Keep = maps:with(maps:keys(Meshes), Gpu0),
    New = maps:map(fun(_Name, Mesh) -> build_mesh(Mesh, Mats) end,
                   maps:without(maps:keys(Gpu0), Meshes)),
    delete_buffers(maps:without(maps:keys(Meshes), Gpu0)),
    M = Model#{scene => Scene, gpu => maps:merge(Keep, New)},
    case {maps:get(csg, Scene, []), M} of
        {[], _} -> M;
        {_, #{csg := _}} -> M;
        _ -> csg_init(M)
    end.

%% one GL texture per image, shared by the materials that use it; a
%% material gets tex => TexId when its image could be loaded
load_textures(Mats, Dirs) ->
    maps:fold(
      fun(Name, Mat = #{texture := T}, {Ms, Texs, Ws}) when T =/= none ->
              case texture(T, Dirs, Texs) of
                  {ok, Id, Texs1} ->
                      {Ms#{Name => Mat#{tex => Id}}, Texs1, Ws};
                  {error, Why, Texs1} ->
                      W = lists:flatten(io_lib:format("texture ~ts: ~p",
                                                      [texture_name(T), Why])),
                      {Ms, Texs1, [W | Ws]}
              end;
         (_Name, _Mat, Acc) -> Acc
      end, {Mats, #{}, []}, Mats).

texture_name({file, Name}) -> Name;
texture_name({data, Mime, _}) -> ["embedded ", Mime].

%% the cache key of an embedded image is its contents (a binary shares
%% the model's buffer, comparing is cheap enough at load time)
texture(T, Dirs, Texs) ->
    case maps:find(T, Texs) of
        {ok, {ok, Id}} -> {ok, Id, Texs};
        {ok, {error, Why}} -> {error, Why, Texs};
        error ->
            R = case load_texture(T, Dirs) of
                    {ok, #{id := Id}} -> {ok, Id};
                    {error, Why} -> {error, Why};
                    false -> {error, not_found}
                end,
            texture(T, Dirs, Texs#{T => R})
    end.

load_texture({file, Name}, Dirs) ->
    case filelib:is_regular(Name) of
        true -> glp_tex:load(Name);           % a path (glTF uri)
        false ->
            case glp_tex:find(Name, Dirs) of  % a name (3ds, case ignored)
                false -> false;
                File -> glp_tex:load(File)
            end
    end;
load_texture({data, _Mime, Bin}, _Dirs) ->
    glp_tex:load_data(Bin).

info(#{scene := S}) -> glp_scene:info(S).

frames(#{scene := S}) -> glp_scene:frames(S).

node_names(#{scene := S}) -> glp_scene:node_names(S).

triangles(#{gpu := Gpu}) ->
    lists:sum([C div 3 || Draws <- maps:values(Gpu), #{count := C} <- Draws]).

bbox(#{bbox := B}) -> B.

%% bounding box without the hidden nodes
bbox(Model, Hide) when Hide =:= []; Hide =:= #{} -> bbox(Model);
bbox(#{scene := S}, Hide) -> glp_scene:bbox(S, Hide).

free(Model = #{gpu := Gpu}) ->
    case Model of
        #{csg := Csg} -> glp_csg:free(Csg);
        _ -> ok
    end,
    delete_buffers(Gpu),
    case [Id || {ok, Id} <- maps:values(maps:get(textures, Model, #{}))] of
        [] -> ok;
        Ids -> glp:deleteTextures(Ids)
    end.

delete_buffers(Gpu) ->
    Bufs = lists:append([[Vbo | [E || E <- [Ebo], E =/= none]]
                         || Draws <- maps:values(Gpu),
                            #{vbo := Vbo, ebo := Ebo} <- Draws]),
    case Bufs of
        [] -> ok;
        _ -> glp:deleteBuffers(Bufs)
    end.

%% ---------------------------------------------------------------------
%% upload: per primitive one buffer with the positions, normals and (if
%% textured) texture coordinates one after the other, and an element
%% buffer when it is indexed
%% ---------------------------------------------------------------------

build_mesh(#{prims := Prims}, Mats) ->
    [upload(P, material_of(P, Mats)) || P = #{count := N} <- Prims, N > 0].

material_of(#{material := default}, _Mats) -> glp_scene:default_material();
material_of(#{material := Name}, Mats) ->
    maps:get(Name, Mats, glp_scene:default_material()).

upload(#{positions := Pos, normals := Nrm, uv := UV, indices := Ix,
         count := N}, Mat) ->
    Tex = case {maps:get(tex, Mat, none), UV} of
              {none, _} -> none;
              {_, none} -> none;
              {Id, _} -> Id
          end,
    Data = case Tex of
               none -> [Pos, Nrm];
               _ -> [Pos, Nrm, UV]
           end,
    [Vbo] = glp:genBuffers(1),
    glp:bindBuffer(?GL_ARRAY_BUFFER, Vbo),
    glp:bufferData(?GL_ARRAY_BUFFER, glp:data(Data), ?GL_STATIC_DRAW),
    glp:bindBuffer(?GL_ARRAY_BUFFER, 0),
    {Ebo, IType} = case Ix of
                       none -> {none, none};
                       {Type, IBin} ->
                           [E] = glp:genBuffers(1),
                           glp:bindBuffer(?GL_ELEMENT_ARRAY_BUFFER, E),
                           glp:bufferData(?GL_ELEMENT_ARRAY_BUFFER, glp:data(IBin),
                                          ?GL_STATIC_DRAW),
                           glp:bindBuffer(?GL_ELEMENT_ARRAY_BUFFER, 0),
                           {E, Type}
                   end,
    #{vbo => Vbo, ebo => Ebo, itype => IType, count => N,
      noff => byte_size(Pos), uvoff => byte_size(Pos) + byte_size(Nrm),
      tex => Tex, mat => material_cmds(Mat, Tex =/= none),
      two_sided => maps:get(two_sided, Mat, false),
      transparent => maps:get(transparency, Mat, 0.0) > 0.01}.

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

%% ---------------------------------------------------------------------
%% rendering
%% ---------------------------------------------------------------------

render(Model, Opts) ->
    All = draws(Model, Opts),
    {Products, CsgIds} = products(Model, All, Opts),
    Draws = [{D, MM} || {#{id := Id}, D, MM} <- All, not maps:is_key(Id, CsgIds)],
    Opaque = [draw(D, MM) || {D = #{transparent := false}, MM} <- Draws],
    Transp = [draw(D, MM) || {D = #{transparent := true}, MM} <- Draws],
    [Opaque,
     case Products of
         [] -> [];
         _ ->
             ByNode = lists:foldl(fun({#{id := Id}, D, MM}, Acc) ->
                                          maps:update_with(Id, fun(L) -> L ++ [{D, MM}] end,
                                                           [{D, MM}], Acc)
                                  end, #{}, [X || X = {#{id := Id}, _, _} <- All,
                                                  maps:is_key(Id, CsgIds)]),
             Full = maps:map(fun(_Id, Ds) -> [draw(D, MM) || {D, MM} <- Ds] end, ByNode),
             glp_csg:render(maps:get(csg, Model), Products, ByNode, Full)
     end,
     case Transp of
         [] -> [];
         _ -> [{enable, ?GL_BLEND},
               {blendFunc, ?GL_SRC_ALPHA, ?GL_ONE_MINUS_SRC_ALPHA},
               {depthMask, false}, Transp, {depthMask, true},
               {disable, ?GL_BLEND}]
     end].

%% the CSG products of the visible nodes (a hidden positive takes its
%% product away, a hidden negative cuts nothing) and #{Id => pos | neg}
%% of the nodes in them
products(#{csg := _, scene := #{csg := Ps}}, All, Opts) ->
    case maps:get(csg, Opts, true) of
        false -> {[], #{}};
        true ->
            Visible = maps:from_list([{Id, true} || {#{id := Id}, _, _} <- All]),
            V = fun(Id) -> maps:is_key(Id, Visible) end,
            Ps1 = [#{pos => Pos, neg => [N || N <- Neg, V(N)]}
                   || #{pos := Pos, neg := Neg} <- Ps, lists:all(V, Pos)],
            Ids = lists:foldl(fun(#{pos := Pos, neg := Neg}, Acc) ->
                                      Acc1 = maps:merge(Acc, maps:from_list([{N, neg} || N <- Neg])),
                                      maps:merge(Acc1, maps:from_list([{P, pos} || P <- Pos]))
                              end, #{}, Ps1),
            %% a cutting node that no visible product uses is still out
            Cut = maps:from_list([{N, neg} || #{neg := Neg} <- Ps, N <- Neg,
                                              not maps:is_key(N, Ids)]),
            {Ps1, maps:merge(Cut, Ids)}
    end;
products(_Model, _All, _Opts) -> {[], #{}}.

%% {Node, Draw, Matrix} of the visible nodes at the frame
draws(#{scene := Scene, gpu := Gpu}, Opts) ->
    {Start, _} = glp_scene:frames(Scene),
    Frame = maps:get(frame, Opts, Start),
    Override = override_fun(maps:get(override, Opts, #{})),
    Hidden = glp_scene:hidden_fun(maps:get(hide, Opts, [])),
    Worlds = glp_scene:node_matrices(Scene, Frame, Override),
    Pre = maps:get(world, Opts, #{}),
    [{Node, D, MM}
     || {Id, {Node, World0}} <- lists:sort(maps:to_list(Worlds)),
        World <- [case maps:find(Id, Pre) of
                      {ok, M} -> glp_mat:mul(M, World0);
                      error -> World0
                  end],
        not Hidden(Node),
        {ok, Ds} <- [maps:find(maps:get(mesh, Node, none), Gpu)],
        MM <- [case maps:find(post, Node) of
                   {ok, Post} -> glp_mat:mul(World, Post);
                   error -> World
               end],
        D <- Ds].

%% every node in its own colour, for picking: {Cmds, #{Code => NodeId}}
%% with Code = R bsl 16 + G bsl 8 + B of the pixel (0 is nothing).  The
%% caller turns off lighting, texturing and blending.
render_pick(Model, Opts) ->
    {_, CsgIds} = products(Model, draws(Model, Opts), Opts),
    Draws = [X || X = {#{id := Id}, _, _} <- draws(Model, Opts),
                  maps:get(Id, CsgIds, pos) =:= pos],
    Ids = lists:usort([maps:get(id, N) || {N, _, _} <- Draws]),
    Codes = maps:from_list(lists:zip(Ids, lists:seq(1, length(Ids)))),
    Cmds = [begin
                C = maps:get(maps:get(id, N), Codes),
                [pushMatrix, {multMatrixf, MM},
                 {color3ub, (C bsr 16) band 255, (C bsr 8) band 255, C band 255},
                 {bindBuffer, ?GL_ARRAY_BUFFER, Vbo},
                 {vertexPointer, 3, ?GL_FLOAT, 0, 0},
                 primitive(D), {bindBuffer, ?GL_ARRAY_BUFFER, 0}, popMatrix]
            end || {N, D = #{vbo := Vbo}, MM} <- Draws],
    {Cmds, maps:from_list([{C, Id} || {Id, C} <- maps:to_list(Codes)])}.

draw(D = #{vbo := Vbo, mat := Mat, tex := Tex, noff := NOff}, MM) ->
    [pushMatrix, {multMatrixf, MM}, Mat,
     {bindBuffer, ?GL_ARRAY_BUFFER, Vbo},
     {vertexPointer, 3, ?GL_FLOAT, 0, 0},
     {normalPointer, ?GL_FLOAT, 0, NOff},
     case Tex of
         none -> [];
         _ -> [{enable, ?GL_TEXTURE_2D}, {bindTexture, ?GL_TEXTURE_2D, Tex},
               {enableClientState, ?GL_TEXTURE_COORD_ARRAY},
               {texCoordPointer, 2, ?GL_FLOAT, 0, maps:get(uvoff, D)}]
     end,
     primitive(D),
     case Tex of
         none -> [];
         _ -> [{disableClientState, ?GL_TEXTURE_COORD_ARRAY},
               {bindTexture, ?GL_TEXTURE_2D, 0}, {disable, ?GL_TEXTURE_2D}]
     end,
     {bindBuffer, ?GL_ARRAY_BUFFER, 0},
     popMatrix].

primitive(#{ebo := none, count := N}) ->
    {drawArrays, ?GL_TRIANGLES, 0, N};
primitive(#{ebo := Ebo, itype := Type, count := N}) ->
    [{bindBuffer, ?GL_ELEMENT_ARRAY_BUFFER, Ebo},
     {drawElements, ?GL_TRIANGLES, N, Type, 0},
     {bindBuffer, ?GL_ELEMENT_ARRAY_BUFFER, 0}].

override_fun({node, F}) when is_function(F, 2) -> F;
override_fun(F) when is_function(F, 2) ->
    fun(#{name := Name}, Frame) -> F(Name, Frame) end;
override_fun(Map) when is_map(Map) ->
    fun(#{name := Name}, _Frame) -> maps:get(Name, Map, identity) end.
