%%% @doc glTF 2.0 reader (.glb and .gltf) into the internal format
%%% (glp_scene).  Pure Erlang (json from OTP 27), no GL.
%%%
%%%   {ok, Scene} = glp_gltf:scene("ToyCar.glb")
%%%
%%% Read: the default scene's node tree (matrix or translation, rotation,
%%% scale), meshes with triangle primitives (POSITION, NORMAL,
%%% TEXCOORD_0, indices), materials (pbrMetallicRoughness: base colour
%%% factor and texture, alpha mode, double sided) and images (in the
%%% .glb, data: URIs or files next to the .gltf).
%%%
%%% Approximated: metallic/roughness become a fixed function specular
%%% colour and shininess.  Not read yet: animations, skins, morph
%%% targets, cameras, sparse accessors, other primitive modes,
%%% COLOR_0, normal/occlusion/emissive maps, extensions (a file that
%%% requires one is refused).  What was left out is in the warnings.
%%%
%%% glTF is Y up (up => y, glp_scene:load/2 turns it Z up).
-module(glp_gltf).
-export([scene/1, parse/2]).

-include("../include/gl.hrl").

-define(MAGIC, "glTF").

scene(File) ->
    case file:read_file(File) of
        {ok, Bin} -> parse(Bin, filename:dirname(File));
        Error -> Error
    end.

parse(<<?MAGIC, 2:32/little, Len:32/little, Rest/binary>>, Dir)
  when Len =< byte_size(Rest) + 12 ->
    case chunks(Rest, []) of
        [{json, J} | More] ->
            Bin = case More of
                      [{bin, B} | _] -> B;
                      _ -> none
                  end,
            gltf(json:decode(J), Bin, Dir);
        _ -> {error, no_json_chunk}
    end;
parse(<<?MAGIC, V:32/little, _/binary>>, _Dir) ->
    {error, {unsupported_version, V}};
parse(Json, Dir) ->
    try json:decode(Json) of
        G when is_map(G) -> gltf(G, none, Dir);
        _ -> {error, not_gltf}
    catch
        error:_ -> {error, not_gltf}
    end.

chunks(<<Len:32/little, Type:4/binary, Rest/binary>>, Acc) when Len =< byte_size(Rest) ->
    <<Data:Len/binary, Rest1/binary>> = Rest,
    T = case Type of
            <<"JSON">> -> json;
            <<"BIN", 0>> -> bin;
            _ -> other
        end,
    chunks(Rest1, [{T, Data} | Acc]);
chunks(_, Acc) ->
    lists:reverse(Acc).

gltf(G, GlbBin, Dir) ->
    put(glp_gltf_warn, []),
    try
        case maps:get(<<"extensionsRequired">>, G, []) of
            [] -> ok;
            Req -> throw({error, {extensions_required, Req}})
        end,
        Buffers = list_to_tuple([buffer(B, GlbBin, Dir)
                                 || B <- maps:get(<<"buffers">>, G, [])]),
        Ctx = #{g => G, buffers => Buffers, dir => Dir},
        Materials = materials(Ctx),
        Meshes = meshes(Ctx),
        {Nodes, Objects} = scene_nodes(Ctx, Meshes),
        [warn("~w animation(s) not read", [N])
         || N <- [length(maps:get(<<"animations">>, G, []))], N > 0],
        [warn("~w skin(s) not read", [N])
         || N <- [length(maps:get(<<"skins">>, G, []))], N > 0],
        [warn("extensions used, not read: ~ts", [lists:join(", ", E)])
         || E <- [maps:get(<<"extensionsUsed">>, G, [])], E =/= []],
        {ok, #{meshes => Meshes, materials => Materials, nodes => Nodes,
               frames => {0, 0}, objects => Objects, up => y,
               warnings => lists:reverse(erase(glp_gltf_warn)),
               format => gltf}}
    catch
        throw:{error, _} = E -> erase(glp_gltf_warn), E
    end.

warn(Fmt, Args) ->
    put(glp_gltf_warn, [lists:flatten(io_lib:format(Fmt, Args)) | get(glp_gltf_warn)]).

%% ---------------------------------------------------------------------
%% buffers and accessors
%% ---------------------------------------------------------------------

buffer(#{<<"uri">> := Uri}, _Glb, Dir) -> uri(Uri, Dir);
buffer(_, none, _Dir) -> throw({error, no_glb_buffer});
buffer(_, Glb, _Dir) -> Glb.

uri(<<"data:", Rest/binary>>, _Dir) ->
    case binary:split(Rest, <<",">>) of
        [Head, Data] ->
            case binary:match(Head, <<";base64">>) of
                nomatch -> uri_decode(Data);
                _ -> base64:decode(Data)
            end;
        _ -> throw({error, bad_data_uri})
    end;
uri(Uri, Dir) ->
    File = filename:join(Dir, uri_decode(Uri)),
    case file:read_file(File) of
        {ok, B} -> B;
        {error, E} -> throw({error, {File, E}})
    end.

uri_decode(B) -> uri_string:percent_decode(B).

-define(BYTE, 5120). -define(UBYTE, 5121). -define(SHORT, 5122).
-define(USHORT, 5123). -define(UINT, 5125). -define(FLOAT, 5126).

csize(?BYTE) -> 1; csize(?UBYTE) -> 1; csize(?SHORT) -> 2;
csize(?USHORT) -> 2; csize(?UINT) -> 4; csize(?FLOAT) -> 4.

ncomp(<<"SCALAR">>) -> 1; ncomp(<<"VEC2">>) -> 2; ncomp(<<"VEC3">>) -> 3;
ncomp(<<"VEC4">>) -> 4; ncomp(<<"MAT2">>) -> 4; ncomp(<<"MAT3">>) -> 9;
ncomp(<<"MAT4">>) -> 16.

%% the accessor's elements tightly packed: {ComponentType, NComp, Count, Bin}
accessor(Ix, #{g := G, buffers := Bufs}) ->
    A = lists:nth(Ix + 1, maps:get(<<"accessors">>, G)),
    CT = maps:get(<<"componentType">>, A),
    NC = ncomp(maps:get(<<"type">>, A)),
    Count = maps:get(<<"count">>, A),
    Elem = csize(CT) * NC,
    maps:is_key(<<"sparse">>, A) andalso warn("sparse accessor ~w read as dense", [Ix]),
    Bin = case maps:find(<<"bufferView">>, A) of
              error -> binary:copy(<<0>>, Elem * Count);   % all zeros
              {ok, BV} ->
                  V = lists:nth(BV + 1, maps:get(<<"bufferViews">>, G)),
                  Buf = element(maps:get(<<"buffer">>, V) + 1, Bufs),
                  Off = maps:get(<<"byteOffset">>, V, 0) + maps:get(<<"byteOffset">>, A, 0),
                  Stride = maps:get(<<"byteStride">>, V, Elem),
                  pack(Buf, Off, Stride, Elem, Count)
          end,
    {CT, NC, Count, Bin, maps:get(<<"normalized">>, A, false), A}.

pack(Buf, Off, Stride, Elem, Count) when Stride =:= Elem ->
    binary:part(Buf, Off, Elem * Count);
pack(Buf, Off, Stride, Elem, Count) ->
    << <<(binary:part(Buf, Off + I * Stride, Elem))/binary>>
       || I <- lists:seq(0, Count - 1) >>.

%% as float32, native order (positions, normals, uv)
floats({?FLOAT, _NC, _N, Bin, _, _}) ->
    << <<F:32/float-native>> || <<F:32/float-little>> <= Bin >>;
floats({CT, _NC, _N, Bin, Norm, _}) ->
    Size = csize(CT) * 8,
    Signed = CT =:= ?BYTE orelse CT =:= ?SHORT,
    Max = (1 bsl (Size - case Signed of true -> 1; false -> 0 end)) - 1,
    Conv = fun(I) when Norm -> max(-1.0, I / Max);
              (I) -> float(I)
           end,
    case Signed of
        true -> << <<(Conv(I)):32/float-native>> || <<I:Size/signed-little>> <= Bin >>;
        false -> << <<(Conv(I)):32/float-native>> || <<I:Size/unsigned-little>> <= Bin >>
    end.

%% indices for drawElements: {GLType, native order binary}
indices({?UBYTE, 1, _, Bin, _, _}) -> {?GL_UNSIGNED_BYTE, Bin};
indices({?USHORT, 1, _, Bin, _, _}) ->
    {?GL_UNSIGNED_SHORT, << <<I:16/native>> || <<I:16/little>> <= Bin >>};
indices({?UINT, 1, _, Bin, _, _}) ->
    {?GL_UNSIGNED_INT, << <<I:32/native>> || <<I:32/little>> <= Bin >>}.

index_list({?GL_UNSIGNED_BYTE, B}) -> binary_to_list(B);
index_list({?GL_UNSIGNED_SHORT, B}) -> [I || <<I:16/native>> <= B];
index_list({?GL_UNSIGNED_INT, B}) -> [I || <<I:32/native>> <= B].

%% ---------------------------------------------------------------------
%% meshes
%% ---------------------------------------------------------------------

meshes(Ctx = #{g := G}) ->
    Ms = maps:get(<<"meshes">>, G, []),
    maps:from_list([{{mesh, I}, mesh(I, M, Ctx)}
                    || {I, M} <- lists:zip(lists:seq(0, length(Ms) - 1), Ms)]).

mesh(I, M, Ctx) ->
    Name = maps:get(<<"name">>, M, iolist_to_binary(io_lib:format("mesh ~w", [I]))),
    Prims = [P || P0 <- maps:get(<<"primitives">>, M), P <- [prim(Name, P0, Ctx)], P =/= skip],
    Box = boxes([B || #{bbox := B} <- Prims]),
    #{name => Name, prims => [maps:remove(bbox, P) || P <- Prims], bbox => Box}.

prim(Mesh, P = #{<<"attributes">> := As}, Ctx) ->
    case maps:get(<<"mode">>, P, 4) of
        4 when is_map_key(<<"POSITION">>, As) ->
            PosA = accessor(maps:get(<<"POSITION">>, As), Ctx),
            Pos = floats(PosA),
            NVerts = element(3, PosA),
            {Ix, NIx} = case maps:find(<<"indices">>, P) of
                            {ok, IA} ->
                                IAcc = accessor(IA, Ctx),
                                {indices(IAcc), element(3, IAcc)};
                            error -> {none, NVerts}
                        end,
            UV = case maps:find(<<"TEXCOORD_0">>, As) of
                     {ok, TA} -> floats(accessor(TA, Ctx));
                     error -> none
                 end,
            Mat = case maps:find(<<"material">>, P) of
                      {ok, MI} -> {material, MI};
                      error -> default
                  end,
            Box = case element(6, PosA) of
                      #{<<"min">> := [X0, Y0, Z0], <<"max">> := [X1, Y1, Z1]} ->
                          {{float(X0), float(Y0), float(Z0)}, {float(X1), float(Y1), float(Z1)}};
                      _ -> glp_scene:positions_bbox(Pos)
                  end,
            Prim = case maps:find(<<"NORMAL">>, As) of
                       {ok, NA} ->
                           #{positions => Pos, normals => floats(accessor(NA, Ctx)),
                             uv => UV, indices => Ix, count => NIx};
                       error ->
                           %% the spec: no normals means flat shading
                           flat(Pos, UV, Ix, NVerts)
                   end,
            Prim#{material => Mat, bbox => Box};
        4 ->
            warn("~ts: primitive without POSITION skipped", [Mesh]),
            skip;
        Mode ->
            warn("~ts: primitive mode ~w skipped (only triangles)", [Mesh, Mode]),
            skip
    end.

%% unindexed triangles with face normals
flat(Pos, UV, Ix, NVerts) ->
    Order = case Ix of
                none -> lists:seq(0, NVerts - 1);
                _ -> index_list(Ix)
            end,
    Ps = list_to_tuple([{X, Y, Z} || <<X:32/float-native, Y:32/float-native,
                                       Z:32/float-native>> <= Pos]),
    Tris = tris(Order),
    P3 = fun({X, Y, Z}) -> <<X:32/float-native, Y:32/float-native, Z:32/float-native>> end,
    Pos1 = << <<(P3(element(A + 1, Ps)))/binary, (P3(element(B + 1, Ps)))/binary,
                (P3(element(C + 1, Ps)))/binary>> || {A, B, C} <- Tris >>,
    Nrm = << <<(binary:copy(P3(normal(element(A + 1, Ps), element(B + 1, Ps),
                                      element(C + 1, Ps))), 3))/binary>>
             || {A, B, C} <- Tris >>,
    UV1 = case UV of
              none -> none;
              _ ->
                  Ts = list_to_tuple([<<U:32/float-native, V:32/float-native>>
                                      || <<U:32/float-native, V:32/float-native>> <= UV]),
                  << <<(element(A + 1, Ts))/binary, (element(B + 1, Ts))/binary,
                       (element(C + 1, Ts))/binary>> || {A, B, C} <- Tris >>
          end,
    #{positions => Pos1, normals => Nrm, uv => UV1, indices => none,
      count => 3 * length(Tris)}.

tris([A, B, C | Rest]) -> [{A, B, C} | tris(Rest)];
tris(_) -> [].

normal({AX, AY, AZ}, {BX, BY, BZ}, {CX, CY, CZ}) ->
    {UX, UY, UZ} = {BX - AX, BY - AY, BZ - AZ},
    {WX, WY, WZ} = {CX - AX, CY - AY, CZ - AZ},
    {NX, NY, NZ} = {UY * WZ - UZ * WY, UZ * WX - UX * WZ, UX * WY - UY * WX},
    case math:sqrt(NX * NX + NY * NY + NZ * NZ) of
        L when L < 1.0e-20 -> {0.0, 0.0, 1.0};
        L -> {NX / L, NY / L, NZ / L}
    end.

boxes([]) -> {{-1.0, -1.0, -1.0}, {1.0, 1.0, 1.0}};
boxes([B | Bs]) ->
    lists:foldl(fun({{A, B1, C}, {D, E, F}}, {{G, H, I}, {J, K, L}}) ->
                        {{min(A, G), min(B1, H), min(C, I)}, {max(D, J), max(E, K), max(F, L)}}
                end, B, Bs).

%% ---------------------------------------------------------------------
%% materials
%% ---------------------------------------------------------------------

materials(Ctx = #{g := G}) ->
    Ms = maps:get(<<"materials">>, G, []),
    maps:from_list([{{material, I}, material(I, M, Ctx)}
                    || {I, M} <- lists:zip(lists:seq(0, length(Ms) - 1), Ms)]).

%% PBR to fixed function: the base colour is the diffuse colour, a
%% smooth surface gets a sharp highlight, a metal one tinted by the
%% base colour
material(I, M, Ctx) ->
    Pbr = maps:get(<<"pbrMetallicRoughness">>, M, #{}),
    [R, G, B, A] = [float(X) || X <- maps:get(<<"baseColorFactor">>, Pbr, [1, 1, 1, 1])],
    Metal = float(maps:get(<<"metallicFactor">>, Pbr, 1.0)),
    Rough = float(maps:get(<<"roughnessFactor">>, Pbr, 1.0)),
    Spec = fun(C) -> (0.04 * (1 - Metal) + C * Metal) * (1 - Rough) + 0.05 end,
    Tex = case maps:find(<<"baseColorTexture">>, Pbr) of
              {ok, #{<<"index">> := TI} = T} ->
                  maps:get(<<"texCoord">>, T, 0) =/= 0 andalso
                      warn("material ~w: texCoord ~w read as 0", [I, maps:get(<<"texCoord">>, T)]),
                  texture(TI, Ctx);
              error -> none
          end,
    Transp = case maps:get(<<"alphaMode">>, M, <<"OPAQUE">>) of
                 <<"BLEND">> -> 1.0 - A;
                 _ -> 0.0
             end,
    glp_scene:material(
      #{name => maps:get(<<"name">>, M, iolist_to_binary(io_lib:format("material ~w", [I]))),
        ambient => {R * 0.3, G * 0.3, B * 0.3}, diffuse => {R, G, B},
        specular => {Spec(R), Spec(G), Spec(B)},
        shininess => (1.0 - Rough) * (1.0 - Rough) * 0.8 + 0.05,
        transparency => Transp, texture => Tex,
        two_sided => maps:get(<<"doubleSided">>, M, false)}).

texture(TI, Ctx = #{g := G, dir := Dir}) ->
    T = lists:nth(TI + 1, maps:get(<<"textures">>, G, [])),
    case maps:find(<<"source">>, T) of
        {ok, SI} ->
            Img = lists:nth(SI + 1, maps:get(<<"images">>, G, [])),
            Mime = maps:get(<<"mimeType">>, Img, <<>>),
            case Img of
                #{<<"bufferView">> := BV} ->
                    {data, Mime, view(BV, Ctx)};
                #{<<"uri">> := <<"data:", _/binary>> = Uri} ->
                    {data, Mime, uri(Uri, Dir)};
                #{<<"uri">> := Uri} ->
                    {file, filename:join(Dir, uri_decode(Uri))};
                _ -> none
            end;
        error ->
            warn("texture ~w: no source (an extension's image?)", [TI]),
            none
    end.

view(BV, #{g := G, buffers := Bufs}) ->
    V = lists:nth(BV + 1, maps:get(<<"bufferViews">>, G)),
    binary:part(element(maps:get(<<"buffer">>, V) + 1, Bufs),
                maps:get(<<"byteOffset">>, V, 0), maps:get(<<"byteLength">>, V)).

%% ---------------------------------------------------------------------
%% nodes
%% ---------------------------------------------------------------------

scene_nodes(#{g := G}, Meshes) ->
    Ns = list_to_tuple(maps:get(<<"nodes">>, G, [])),
    Roots = case maps:get(<<"scenes">>, G, []) of
                [] -> top_nodes(Ns);
                Scenes ->
                    S = lists:nth(maps:get(<<"scene">>, G, 0) + 1, Scenes),
                    maps:get(<<"nodes">>, S, [])
            end,
    Nodes = lists:append([tree(I, -1, Ns, Meshes) || I <- Roots]),
    Objects = [{Name, verts(maps:get(Mesh, Meshes)), mesh_tris(maps:get(Mesh, Meshes))}
               || #{name := Name, mesh := Mesh} <- Nodes, Mesh =/= none],
    {Nodes, Objects}.

%% nodes that are nobody's child
top_nodes(Ns) ->
    Children = lists:append([maps:get(<<"children">>, N, []) || N <- tuple_to_list(Ns)]),
    [I || I <- lists:seq(0, tuple_size(Ns) - 1), not lists:member(I, Children)].

tree(I, Parent, Ns, Meshes) ->
    N = element(I + 1, Ns),
    Mesh = case maps:find(<<"mesh">>, N) of
               {ok, MI} when is_map_key({mesh, MI}, Meshes) -> {mesh, MI};
               _ -> none
           end,
    %% a node without a name is called by its mesh (Buggy: only the
    %% meshes have names)
    Name = case {maps:find(<<"name">>, N), Mesh} of
               {{ok, Nm}, _} -> Nm;
               {error, none} -> iolist_to_binary(io_lib:format("node ~w", [I]));
               {error, _} -> maps:get(name, maps:get(Mesh, Meshes))
           end,
    Node = #{id => I, name => Name, parent => Parent, mesh => Mesh, local => local(N)},
    [Node | lists:append([tree(C, I, Ns, Meshes) || C <- maps:get(<<"children">>, N, [])])].

local(#{<<"matrix">> := M}) when length(M) =:= 16 ->
    list_to_tuple([float(X) || X <- M]);           % column major, as glp_mat
local(N) ->
    [TX, TY, TZ] = maps:get(<<"translation">>, N, [0, 0, 0]),
    [QX, QY, QZ, QW] = maps:get(<<"rotation">>, N, [0, 0, 0, 1]),
    [SX, SY, SZ] = maps:get(<<"scale">>, N, [1, 1, 1]),
    glp_mat:mul([glp_mat:translate(float(TX), float(TY), float(TZ)),
                 glp_3ds:quat_to_matrix({float(QW), float(QX), float(QY), float(QZ)}),
                 glp_mat:scale(float(SX), float(SY), float(SZ))]).

verts(#{prims := Ps}) -> lists:sum([byte_size(P) div 12 || #{positions := P} <- Ps]).
mesh_tris(#{prims := Ps}) -> lists:sum([C div 3 || #{count := C} <- Ps]).
