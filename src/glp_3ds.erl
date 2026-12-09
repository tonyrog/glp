%%% @doc 3D Studio (.3ds) reader
%%%
%%% Pure Erlang, no GL.  Reads meshes, materials and the keyframer
%%% hierarchy, and evaluates node matrices at a frame.
%%%
%%% Damaged files are read as far as possible (salvage): an invalid
%%% chunk in the editor section makes the reader resync to the next
%%% plausible object chunk, face lists are cut at the first face with
%%% an invalid vertex index, duplicated objects are ignored.  What was
%%% repaired is listed in the model's warnings.
%%%
%%% Model = #{meshes    => #{Name => Mesh},
%%%           order     => [Name],                 file order
%%%           materials => #{Name => Material},
%%%           nodes     => [Node],                 keyframer, file order
%%%           frames    => {Start, End},
%%%           scale     => float(),
%%%           warnings  => [string()]}
%%% Mesh  = #{name, verts => tuple of {X,Y,Z}, faces => [{A,B,C}],
%%%           smooth => [integer()] | undefined, uv => tuple | undefined,
%%%           matrix => m16(), face_mats => [{MatName, [FaceIndex]}]}
%%% Node  = #{id, name, parent, instance, pivot, pos, rot, scl}
%%%         tracks: [{Frame, Value}], rot values accumulated quaternions
-module(glp_3ds).
-export([load/1, parse/1, summary/1, scene/1, to_scene/1]).
-export([node_matrices/2, mesh_matrix/3]).
-export([quat_axis_angle/2, quat_to_matrix/1, inverse_affine/1]).

-define(MAIN,       16#4D4D).
-define(EDIT,       16#3D3D).
-define(KEYF,       16#B000).

load(File) ->
    case file:read_file(File) of
        {ok, Bin} -> parse(Bin);
        Error -> Error
    end.

parse(<<?MAIN:16/little, Len:32/little, Rest/binary>>) ->
    put(glp_3ds_warn, []),
    M0 = #{meshes => #{}, order => [], materials => #{}, nodes => [],
           frames => {0, 0}, scale => 1.0},
    Data = take(Len - 6, Rest),
    Truncated = byte_size(Data) < Len - 6,
    put(glp_3ds_truncated, Truncated),
    Truncated andalso
        warn("file truncated: ~w of ~w bytes", [byte_size(Data) + 6, Len]),
    M1 = each(Data, fun main/3, fun resync_main/2, M0),
    M2 = M1#{order => lists:reverse(maps:get(order, M1)),
             nodes => lists:reverse(maps:get(nodes, M1))},
    erase(glp_3ds_truncated),
    {ok, M2#{warnings => lists:reverse(erase(glp_3ds_warn))}};
parse(_) ->
    {error, not_3ds}.

warn(Fmt, Args) ->
    put(glp_3ds_warn, [lists:flatten(io_lib:format(Fmt, Args)) | get(glp_3ds_warn)]).

take(N, Bin) when N =< byte_size(Bin) -> binary:part(Bin, 0, max(N, 0));
take(_, Bin) -> Bin.

%% ---------------------------------------------------------------------
%% chunk iteration with resync
%% ---------------------------------------------------------------------

each(<<Id:16/little, Len:32/little, Rest/binary>>, Fun, Resync, Acc)
  when Len >= 6, Len - 6 =< byte_size(Rest) ->
    <<Data:(Len - 6)/binary, Rest2/binary>> = Rest,
    each(Rest2, Fun, Resync, Fun(Id, Data, Acc));
each(<<>>, _Fun, _Resync, Acc) ->
    Acc;
each(<<Id:16/little, Len:32/little, Rest/binary>>, Fun, _Resync, Acc)
  when Len >= 6, Id =/= 0 ->
    %% runs past the end: in a truncated file read what is there
    case get(glp_3ds_truncated) of
        true -> Fun(Id, Rest, Acc);
        _ -> each_bad(<<Id:16/little, Len:32/little, Rest/binary>>, Fun, _Resync, Acc)
    end;
each(Bin, Fun, Resync, Acc) ->
    each_bad(Bin, Fun, Resync, Acc).

each_bad(Bin, Fun, Resync, Acc) ->
    case Resync(Bin, Acc) of
        {ok, Bin2} -> each(Bin2, Fun, Resync, Acc);
        stop -> Acc
    end.

no_resync(Bin, _Acc) ->
    warn("invalid chunk, ~w bytes skipped", [byte_size(Bin)]),
    stop.

resync_main(Bin, _Acc) ->
    resync(Bin, fun(<<Id:16/little, _/binary>>) -> Id =:= ?EDIT orelse Id =:= ?KEYF end).

resync_edit(Bin, _Acc) ->
    resync(Bin, fun plausible_object/1).

resync(Bin, Plausible) ->
    case find(Bin, 1, Plausible) of
        {ok, Skip} ->
            warn("damaged data, resynced after ~w bytes", [Skip]),
            {ok, binary:part(Bin, Skip, byte_size(Bin) - Skip)};
        false ->
            warn("damaged data, ~w bytes skipped", [byte_size(Bin)]),
            stop
    end.

%% find the next offset where a plausible chunk starts (and fits)
find(Bin, Pos, Plausible) when Pos + 6 =< byte_size(Bin) ->
    <<_:Pos/binary, C/binary>> = Bin,
    <<_:16, Len:32/little, _/binary>> = C,
    case Len >= 6 andalso Len =< byte_size(C) andalso Plausible(C) of
        true -> {ok, Pos};
        false -> find(Bin, Pos + 1, Plausible)
    end;
find(_, _, _) -> false.

%% named object: printable name, then a mesh/light/camera chunk
plausible_object(<<16#4000:16/little, _:32, Rest/binary>>) ->
    case binary:split(Rest, <<0>>) of
        [Name, <<Sub:16/little, _/binary>>] when byte_size(Name) > 0,
                                                 byte_size(Name) =< 20 ->
            printable(Name) andalso lists:member(Sub, [16#4100, 16#4600, 16#4700,
                                                       16#4010, 16#4012]);
        _ -> false
    end;
plausible_object(<<16#AFFF:16/little, _:32, 16#A000:16/little, _/binary>>) -> true;
plausible_object(_) -> false.

printable(Bin) -> lists:all(fun(C) -> C >= 32 andalso C < 127 end, binary_to_list(Bin)).

cstr(Bin) ->
    case binary:split(Bin, <<0>>) of
        [Name, Rest] -> {Name, Rest};
        [Name] -> {Name, <<>>}
    end.

%% ---------------------------------------------------------------------
%% sections
%% ---------------------------------------------------------------------

main(?EDIT, Data, M) -> each(Data, fun edit/3, fun resync_edit/2, M);
main(?KEYF, Data, M) -> each(Data, fun keyf/3, fun no_resync/2, M);
main(_, _, M) -> M.

edit(16#0100, <<S:32/float-little>>, M) -> M#{scale => S};
edit(16#AFFF, Data, M) ->
    Mat = each(Data, fun material/3, fun no_resync/2,
               #{name => <<>>, ambient => {0.2, 0.2, 0.2},
                 diffuse => {0.8, 0.8, 0.8}, specular => {0.0, 0.0, 0.0},
                 shininess => 0.0, transparency => 0.0, two_sided => false,
                 texture => undefined}),
    Mats = maps:get(materials, M),
    M#{materials => Mats#{maps:get(name, Mat) => Mat}};
edit(16#4000, Data, M) ->
    {Name, Rest} = cstr(Data),
    Meshes = maps:get(meshes, M),
    case maps:is_key(Name, Meshes) of
        true ->
            warn("duplicate object ~s ignored", [Name]),
            M;
        false ->
            case each(Rest, fun object/3, fun no_resync/2, undefined) of
                undefined -> M;
                Mesh0 ->
                    Mesh = finish_mesh(Mesh0#{name => Name}),
                    M#{meshes => Meshes#{Name => Mesh},
                       order => [Name | maps:get(order, M)]}
            end
    end;
edit(_, _, M) -> M.

object(16#4100, Data, _) ->
    each(Data, fun mesh/3, fun no_resync/2,
         #{verts => {}, faces => [], smooth => undefined, uv => undefined,
           matrix => glp_mat:identity(), face_mats => []});
object(_, _, Acc) -> Acc.

mesh(16#4110, <<N:16/little, Rest/binary>>, Mesh) ->
    Vs = [{X, Y, Z} || <<X:32/float-little, Y:32/float-little,
                         Z:32/float-little>> <= take(N * 12, Rest)],
    Mesh#{verts => list_to_tuple(Vs)};
mesh(16#4140, <<N:16/little, Rest/binary>>, Mesh) ->
    UV = [{U, V} || <<U:32/float-little, V:32/float-little>> <= take(N * 8, Rest)],
    Mesh#{uv => list_to_tuple(UV)};
mesh(16#4160, <<M:48/binary, _/binary>>, Mesh) ->
    [X1,X2,X3, Y1,Y2,Y3, Z1,Z2,Z3, O1,O2,O3] =
        [F || <<F:32/float-little>> <= M],
    Mesh#{matrix => {X1,X2,X3,0.0, Y1,Y2,Y3,0.0, Z1,Z2,Z3,0.0, O1,O2,O3,1.0}};
mesh(16#4120, <<N:16/little, Rest/binary>>, Mesh) ->
    NV = tuple_size(maps:get(verts, Mesh)),
    FaceBin = take(N * 8, Rest),
    Faces = valid_faces([{A, B, C} || <<A:16/little, B:16/little, C:16/little,
                                        _Flags:16/little>> <= FaceBin], NV, []),
    NF = length(Faces),
    NF < N andalso warn("~w of ~w faces kept (invalid vertex index)", [NF, N]),
    Mesh1 = Mesh#{faces => Faces},
    case NF < N of
        true -> Mesh1;    %% the rest of the chunk is not trustworthy
        false ->
            Sub = binary:part(Rest, byte_size(FaceBin),
                              byte_size(Rest) - byte_size(FaceBin)),
            each(Sub, fun faces/3, fun no_resync/2, Mesh1)
    end;
mesh(_, _, Mesh) -> Mesh.

valid_faces([F = {A, B, C} | Fs], NV, Acc) when A < NV, B < NV, C < NV ->
    valid_faces(Fs, NV, [F | Acc]);
valid_faces(_, _, Acc) -> lists:reverse(Acc).

faces(16#4130, Data, Mesh) ->
    {Name, <<N:16/little, Rest/binary>>} = cstr(Data),
    NF = length(maps:get(faces, Mesh)),
    Ix = [I || <<I:16/little>> <= take(N * 2, Rest), I < NF],
    Mesh#{face_mats => [{Name, Ix} | maps:get(face_mats, Mesh)]};
faces(16#4150, Data, Mesh) ->
    Mesh#{smooth => [S || <<S:32/little>> <= Data]};
faces(_, _, Mesh) -> Mesh.

finish_mesh(Mesh = #{face_mats := FM, smooth := S, faces := Fs}) ->
    S1 = case S of
             L when is_list(L), length(L) >= length(Fs) -> lists:sublist(L, length(Fs));
             _ -> undefined
         end,
    Mesh#{face_mats => lists:reverse(FM), smooth => S1}.

material(16#A000, Data, Mat) -> {Name, _} = cstr(Data), Mat#{name => Name};
material(16#A010, Data, Mat) -> Mat#{ambient => color(Data, maps:get(ambient, Mat))};
material(16#A020, Data, Mat) -> Mat#{diffuse => color(Data, maps:get(diffuse, Mat))};
material(16#A030, Data, Mat) -> Mat#{specular => color(Data, maps:get(specular, Mat))};
material(16#A040, Data, Mat) -> Mat#{shininess => percent(Data, 0.0)};
material(16#A050, Data, Mat) -> Mat#{transparency => percent(Data, 0.0)};
material(16#A081, _, Mat) -> Mat#{two_sided => true};
material(16#A200, Data, Mat) ->
    each(Data, fun(16#A300, D, M) -> {F, _} = cstr(D), M#{texture => F};
                  (_, _, M) -> M end, fun no_resync/2, Mat);
material(_, _, Mat) -> Mat.

color(Data, Default) ->
    each(Data,
         fun(16#0011, <<R, G, B, _/binary>>, _) -> {R / 255, G / 255, B / 255};
            (16#0010, <<R:32/float-little, G:32/float-little,
                        B:32/float-little, _/binary>>, _) -> {R, G, B};
            (_, _, C) -> C
         end, fun no_resync/2, Default).

percent(Data, Default) ->
    each(Data,
         fun(16#0030, <<P:16/little-signed, _/binary>>, _) -> P / 100;
            (16#0031, <<P:32/float-little, _/binary>>, _) -> P;
            (_, _, V) -> V
         end, fun no_resync/2, Default).

%% ---------------------------------------------------------------------
%% keyframer
%% ---------------------------------------------------------------------

keyf(16#B008, <<S:32/little, E:32/little, _/binary>>, M) -> M#{frames => {S, E}};
keyf(16#B002, Data, M) ->
    Nodes = maps:get(nodes, M),
    N0 = #{id => length(Nodes), name => <<>>, parent => -1, instance => undefined,
           pivot => {0.0, 0.0, 0.0}, pos => [], rot => [], scl => []},
    Node = each(Data, fun node/3, fun no_resync/2, N0),
    M#{nodes => [Node | Nodes]};
keyf(_, _, M) -> M.

node(16#B030, <<Id:16/little, _/binary>>, N) -> N#{id => Id};
node(16#B010, Data, N) ->
    {Name, Rest} = cstr(Data),
    Parent = case Rest of
                 <<_F1:16, _F2:16, P:16/little-signed, _/binary>> -> P;
                 _ -> -1
             end,
    N#{name => Name, parent => Parent};
node(16#B011, Data, N) -> {I, _} = cstr(Data), N#{instance => I};
node(16#B013, <<X:32/float-little, Y:32/float-little, Z:32/float-little,
                _/binary>>, N) -> N#{pivot => {X, Y, Z}};
node(16#B020, Data, N) -> N#{pos => track(Data, vec)};
node(16#B021, Data, N) -> N#{rot => accumulate(track(Data, rot))};
node(16#B022, Data, N) -> N#{scl => track(Data, vec)};
node(_, _, N) -> N.

track(<<_Flags:16/little, _:8/binary, N:32/little, Keys/binary>>, Kind) ->
    try keys(N, Keys, Kind, [])
    catch error:_ -> warn("bad track", []), []
    end;
track(_, _) -> [].

keys(0, _, _, Acc) -> lists:reverse(Acc);
keys(N, <<Frame:32/little, Spl:16/little, Rest/binary>>, Kind, Acc) ->
    NF = length([B || B <- [1, 2, 4, 8, 16], Spl band B =/= 0]),
    <<_Tcb:(NF * 4)/binary, R1/binary>> = Rest,
    {V, R2} = value(Kind, R1),
    keys(N - 1, R2, Kind, [{Frame, V} | Acc]).

value(vec, <<X:32/float-little, Y:32/float-little, Z:32/float-little, R/binary>>) ->
    {{X, Y, Z}, R};
value(rot, <<A:32/float-little, X:32/float-little, Y:32/float-little,
             Z:32/float-little, R/binary>>) ->
    {{A, {X, Y, Z}}, R}.

%% rotation keys are relative to the previous key
accumulate(Keys) ->
    {Qs, _} = lists:mapfoldl(
                fun({F, {A, Axis}}, Prev) ->
                        %% 3ds stores the angle with the opposite sign
                        Q = quat_mul(Prev, quat_axis_angle(Axis, -A)),
                        {{F, Q}, Q}
                end, {1.0, 0.0, 0.0, 0.0}, Keys),
    Qs.

%% ---------------------------------------------------------------------
%% evaluation
%% ---------------------------------------------------------------------

%% World matrix of every node at Frame: #{Id => {Node, Matrix}}.
%% Override(Node, Frame) -> Matrix | identity, is multiplied into the
%% node's local transform (rotation around the node's pivot point), so
%% children follow.
node_matrices(#{nodes := Nodes}, {Frame, Override}) ->
    ById = maps:from_list([{maps:get(id, N), N} || N <- Nodes]),
    lists:foldl(fun(N, Acc) -> world(N, ById, Frame, Override, Acc) end,
                #{}, Nodes).

world(N = #{id := Id, parent := P}, ById, Frame, Override, Acc) ->
    case maps:find(Id, Acc) of
        {ok, _} -> Acc;
        error ->
            Local0 = local(N, Frame),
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

local(#{fixed := M}, _Frame) -> M;      %% node made from a mesh matrix
local(#{pos := Pos, rot := Rot, scl := Scl}, Frame) ->
    {X, Y, Z} = interp(Pos, Frame, {0.0, 0.0, 0.0}, fun lerp3/3),
    Q = interp(Rot, Frame, {1.0, 0.0, 0.0, 0.0}, fun slerp/3),
    {SX, SY, SZ} = interp(Scl, Frame, {1.0, 1.0, 1.0}, fun lerp3/3),
    glp_mat:mul([glp_mat:translate(X, Y, Z), quat_to_matrix(Q),
                 glp_mat:scale(SX, SY, SZ)]).

%% the matrix that maps a mesh's stored (world) vertices to where the
%% node puts them: World * T(-pivot) * inverse(MeshMatrix)
mesh_matrix(World, #{pivot := {PX, PY, PZ}}, MeshMatrix) ->
    glp_mat:mul([World, glp_mat:translate(-PX, -PY, -PZ),
                 inverse_affine(MeshMatrix)]).

interp([], _, Default, _) -> Default;
interp([{_, V}], _, _, _) -> V;
interp([{F0, V0} | _], F, _, _) when F =< F0 -> V0;
interp([{F0, V0}, {F1, V1} | Rest], F, Default, Fun) ->
    if F =< F1 -> Fun(V0, V1, (F - F0) / max(1, F1 - F0));
       true -> interp([{F1, V1} | Rest], F, Default, Fun)
    end.

lerp3({X0, Y0, Z0}, {X1, Y1, Z1}, T) ->
    {X0 + (X1 - X0) * T, Y0 + (Y1 - Y0) * T, Z0 + (Z1 - Z0) * T}.

%% ---------------------------------------------------------------------
%% quaternions {W, X, Y, Z}
%% ---------------------------------------------------------------------

quat_axis_angle({X, Y, Z}, A) ->
    L = math:sqrt(X * X + Y * Y + Z * Z),
    case L < 1.0e-12 of
        true -> {1.0, 0.0, 0.0, 0.0};
        false ->
            S = math:sin(A / 2) / L,
            {math:cos(A / 2), X * S, Y * S, Z * S}
    end.

quat_mul({W1, X1, Y1, Z1}, {W2, X2, Y2, Z2}) ->
    {W1 * W2 - X1 * X2 - Y1 * Y2 - Z1 * Z2,
     W1 * X2 + X1 * W2 + Y1 * Z2 - Z1 * Y2,
     W1 * Y2 - X1 * Z2 + Y1 * W2 + Z1 * X2,
     W1 * Z2 + X1 * Y2 - Y1 * X2 + Z1 * W2}.

slerp(Q0 = {W0, X0, Y0, Z0}, {W1a, X1a, Y1a, Z1a}, T) ->
    D0 = W0 * W1a + X0 * X1a + Y0 * Y1a + Z0 * Z1a,
    {D, {W1, X1, Y1, Z1}} = case D0 < 0 of
                                true -> {-D0, {-W1a, -X1a, -Y1a, -Z1a}};
                                false -> {D0, {W1a, X1a, Y1a, Z1a}}
                            end,
    case D > 0.9995 of
        true -> normalize(lerp4(Q0, {W1, X1, Y1, Z1}, T));
        false ->
            Th = math:acos(D),
            S0 = math:sin((1 - T) * Th) / math:sin(Th),
            S1 = math:sin(T * Th) / math:sin(Th),
            {W0 * S0 + W1 * S1, X0 * S0 + X1 * S1, Y0 * S0 + Y1 * S1,
             Z0 * S0 + Z1 * S1}
    end.

lerp4({A0, B0, C0, D0}, {A1, B1, C1, D1}, T) ->
    {A0 + (A1 - A0) * T, B0 + (B1 - B0) * T, C0 + (C1 - C0) * T, D0 + (D1 - D0) * T}.

normalize({W, X, Y, Z}) ->
    L = math:sqrt(W * W + X * X + Y * Y + Z * Z),
    {W / L, X / L, Y / L, Z / L}.

quat_to_matrix({W, X, Y, Z}) ->
    {1 - 2 * (Y * Y + Z * Z), 2 * (X * Y + W * Z),     2 * (X * Z - W * Y),     0.0,
     2 * (X * Y - W * Z),     1 - 2 * (X * X + Z * Z), 2 * (Y * Z + W * X),     0.0,
     2 * (X * Z + W * Y),     2 * (Y * Z - W * X),     1 - 2 * (X * X + Y * Y), 0.0,
     0.0, 0.0, 0.0, 1.0}.

%% inverse of an affine matrix (3x3 + translation), column major
inverse_affine({A, B, C, _, D, E, F, _, G, H, I, _, TX, TY, TZ, _}) ->
    %% columns: (A,B,C) (D,E,F) (G,H,I) ; M = [A D G; B E H; C F I]
    Det = A * (E * I - H * F) - D * (B * I - H * C) + G * (B * F - E * C),
    case abs(Det) < 1.0e-20 of
        true -> glp_mat:identity();
        false ->
            R = 1 / Det,
            %% inverse 3x3 (row major i11..i33)
            I11 = (E * I - H * F) * R, I12 = (G * F - D * I) * R, I13 = (D * H - G * E) * R,
            I21 = (H * C - B * I) * R, I22 = (A * I - G * C) * R, I23 = (G * B - A * H) * R,
            I31 = (B * F - E * C) * R, I32 = (D * C - A * F) * R, I33 = (A * E - D * B) * R,
            NX = -(I11 * TX + I12 * TY + I13 * TZ),
            NY = -(I21 * TX + I22 * TY + I23 * TZ),
            NZ = -(I31 * TX + I32 * TY + I33 * TZ),
            {I11, I21, I31, 0.0, I12, I22, I32, 0.0, I13, I23, I33, 0.0, NX, NY, NZ, 1.0}
    end.

%% ---------------------------------------------------------------------
%% the internal format (glp_scene)
%% ---------------------------------------------------------------------

scene(File) ->
    case load(File) of
        {ok, M3} -> {ok, to_scene(M3)};
        Error -> Error
    end.

to_scene(M3 = #{meshes := Meshes, materials := Mats3, order := Order}) ->
    M3a = with_nodes(M3),
    Mats = maps:map(fun(_, M) -> material(M) end, Mats3),
    #{meshes => maps:map(fun(_, Mesh) -> scene_mesh(Mesh, Mats) end, Meshes),
      materials => Mats,
      nodes => [scene_node(N, Meshes) || N <- maps:get(nodes, M3a)],
      frames => maps:get(frames, M3a),
      objects => [{N, tuple_size(maps:get(verts, maps:get(N, Meshes))),
                   length(maps:get(faces, maps:get(N, Meshes)))} || N <- Order],
      warnings => maps:get(warnings, M3a, []),
      format => '3ds'}.

material(M = #{name := Name}) ->
    T = case maps:get(texture, M, undefined) of
            B when is_binary(B), B =/= <<>> -> {file, B};
            _ -> none
        end,
    M1 = maps:with([ambient, diffuse, specular, shininess, transparency, two_sided], M),
    glp_scene:material(M1#{name => Name, texture => T}).

%% one unindexed primitive per material group; faces without a material
%% get the default one
scene_mesh(#{name := Name, verts := V, faces := Faces, smooth := Smooth,
             face_mats := FM} = Mesh, Mats) ->
    NF = length(Faces),
    Assigned = lists:foldl(fun({_, Ix}, Set) ->
                                   lists:foldl(fun(I, S) -> S#{I => true} end, Set, Ix)
                           end, #{}, FM),
    Rest = [I || I <- lists:seq(0, NF - 1), not maps:is_key(I, Assigned)],
    Groups = [{case maps:is_key(MN, Mats) of true -> MN; false -> default end, Ix}
              || {MN, Ix} <- FM] ++ [{default, Rest} || Rest =/= []],
    %% 3ds v grows upwards, image rows are stored top first
    UV = case maps:get(uv, Mesh, undefined) of
             undefined -> undefined;
             T -> list_to_tuple([{U, 1.0 - W} || {U, W} <- tuple_to_list(T)])
         end,
    Prims = glp_scene:soup(V, Faces, Smooth, UV, Groups),
    #{name => Name, prims => Prims,
      bbox => glp_scene:positions_bbox(
                << <<X:32/float-native, Y:32/float-native, Z:32/float-native>>
                   || {X, Y, Z} <- tuple_to_list(V) >>)}.

%% the mesh vertices are stored in world space: the node's post matrix
%% takes them back to the mesh's own space, around the pivot
scene_node(N = #{id := Id, name := Name, parent := P}, Meshes) ->
    Mesh = case maps:get(instance, N, undefined) of
               I when is_binary(I), I =/= <<>>, not is_map_key(Name, Meshes) -> I;
               _ -> Name
           end,
    case maps:find(Mesh, Meshes) of
        {ok, #{matrix := MeshM}} ->
            {PX, PY, PZ} = maps:get(pivot, N, {0.0, 0.0, 0.0}),
            #{id => Id, name => Name, parent => P, mesh => Mesh,
              local => node_local(N),
              post => glp_mat:mul(glp_mat:translate(-PX, -PY, -PZ),
                                  inverse_affine(MeshM))};
        error ->
            #{id => Id, name => Name, parent => P, mesh => none,
              local => node_local(N)}
    end.

node_local(#{fixed := M}) -> M;
node_local(N) -> fun(Frame) -> local(N, Frame) end.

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

summary(#{meshes := Ms, order := Order, materials := Mats, nodes := Nodes,
          frames := Fr, warnings := W}) ->
    #{objects => [{N, tuple_size(maps:get(verts, maps:get(N, Ms))),
                   length(maps:get(faces, maps:get(N, Ms)))} || N <- Order],
      materials => maps:keys(Mats),
      nodes => [{maps:get(id, N), maps:get(name, N), maps:get(parent, N)} || N <- Nodes],
      frames => Fr,
      warnings => W}.
