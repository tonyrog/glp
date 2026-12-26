%%% @author Tony Rogvall <tony@rogvall.se>
%%% @copyright (C) 2026, Tony Rogvall
%%% @doc
%%%    OpenSCAD models (.scad) into the internal format (glp_scene), read
%%%    and evaluated with scad (https://github.com/tonyrog/scad).
%%%
%%%    The evaluated object tree becomes the node tree: a transform
%%%    (translate, rotate, scale), a color or a boolean (union,
%%%    difference, intersection) is a node without a mesh, a primitive
%%%    (cube, sphere, cylinder) a node with one, tessellated the way
%%%    OpenSCAD does it ($fn, $fa, $fs).  Equal primitives of the same
%%%    color share a mesh.  OpenSCAD is Z up.
%%%
%%%    The booleans are also a CSG expression over the primitive nodes,
%%%    normalised to a sum of products (csg => [#{pos => [Id], neg =>
%%%    [Id]}], each the intersection of pos less the union of neg; a
%%%    union is just its products): glp_model draws those with glp_csg,
%%%    on the GPU, the other primitives as usual.  The surfaces a
%%%    difference cuts get the colour of what cut them, as in OpenSCAD.
%%%
%%%    2D: square, circle and polygon in a linear_extrude or
%%%    rotate_extrude are extruded one by one (the transforms between
%%%    them and the extrusion taken into their points, so twist and
%%%    scale are right), and the 2D booleans become the same booleans of
%%%    the extruded shapes: extrusion maps the plane one to one, so
%%%    extrude(A - B) = extrude(A) - extrude(B).  A 2D shape outside an
%%%    extrusion is a plate 1 thick, as in OpenSCAD's preview.
%%%
%%%    Animation: scene(File, #{t => T}) evaluates with $t = T (0..1),
%%%    and #{cache => Meshes} (the meshes of an earlier scene) reuses the
%%%    meshes that did not change, by name (a hash of the geometry and
%%%    the colour).  A scene of a file that uses $t has animated => true.
%%% @end
%%% Created : 25 Dec 2026 by Tony Rogvall <tony@rogvall.se>

-module(glp_scad).

-export([scene/1, scene/2, to_scene/1, to_scene/2, fragments/4, animated/1]).

-define(GL_UNSIGNED_INT, 16#1405).
-define(DEFAULT_COLOR, [0.976, 0.843, 0.173]).   %% OpenSCAD's preview yellow
-define(SCAD_URL, "https://github.com/tonyrog/scad").

%% the special variables, when the file does not set them
-define(FA, 12).
-define(FS, 2).

scene(File) -> scene(File, #{}).

scene(File, Opts) ->
    case code:which(scad_eval) of
        non_existing ->
            {error, {no_scad, "OpenSCAD files need scad in the code path, "
                     "get it from " ?SCAD_URL}};
        _ ->
            T = maps:get(t, Opts, 0.0),
            Defs = [{d, "$t", float_to_list(float(T), [{decimals, 10}, compact])}],
            try eval(File, Defs) of
                Objs when is_list(Objs) ->
                    Scene = to_scene(Objs, maps:get(cache, Opts, #{})),
                    {ok, Scene#{animated => animated(File), t => T}};
                {error, _} = E -> E;
                Other -> {error, {scad, Other}}
            catch
                C:R -> {error, {scad, C, R}}
            end
    end.

eval(File, Defs) ->
    case string:lowercase(filename:extension(File)) of
        ".dxf" -> scad_eval:string(dxf_source(File), [{filename, File} | Defs]);
        _ -> scad_eval:file(File, Defs)
    end.

%% a DXF file: each layer a plate 1 thick, in a colour of its own, the
%% layers 2 apart (layer 0 at the bottom)
dxf_source(File) ->
    Name = filename:basename(File),
    Layers = lists:usort([L || {T, Cs} <- scad_dxf:entities(File),
                               T =/= 'DIMENSION',
                               L <- [proplists:get_value(8, Cs)], is_binary(L)]),
    Colors = ["SteelBlue", "Orange", "SeaGreen", "Tomato", "Gold", "MediumPurple",
              "Turquoise", "HotPink", "YellowGreen", "Peru"],
    Ls = case Layers of [] -> [<<"0">>]; _ -> Layers end,
    lists:flatten(
      ["$fn = 48;\n" |
       [io_lib:format("translate([0,0,~w]) color(\"~s\") linear_extrude(1) "
                      "import(file = \"~s\", layer = \"~s\");\n",
                      [2 * I, lists:nth(I rem length(Colors) + 1, Colors), Name, L])
        || {I, L} <- lists:zip(lists:seq(0, length(Ls) - 1), Ls)]]).

%% ---------------------------------------------------------------------
%% the object tree to nodes
%% ---------------------------------------------------------------------

-record(st, {next = 0, nodes = [], meshes = #{}, materials = #{},
             warnings = [], objects = [], cache = #{}}).

%% products at most (the normal form can grow fast)
-define(MAX_PRODUCTS, 20000).

%% does the file (not its includes) use $t
animated(File) ->
    case file:read_file(File) of
        {ok, Src} -> binary:match(Src, <<"$t">>) =/= nomatch;
        _ -> false
    end.

to_scene(Objs) -> to_scene(Objs, #{}).

to_scene(Objs, Cache) ->
    {Es, St} = lists:foldl(fun(O, {Acc, S}) ->
                                   {E, S1} = object(O, -1, #{color => ?DEFAULT_COLOR}, S),
                                   {[E | Acc], S1}
                           end, {[], #st{cache = Cache}}, Objs),
    {Csg, St1} = products({union, lists:reverse(Es)}, St),
    St2 = St1,
    #{meshes => St2#st.meshes,
      csg => Csg,
      materials => St2#st.materials,
      nodes => lists:reverse(St2#st.nodes),
      frames => {0, 0},
      objects => lists:reverse(St2#st.objects),
      warnings => lists:usort(St2#st.warnings),
      up => z,
      format => scad}.

%% Env: the color in force.  -> {CSG expression, St}:
%% {prim, Id} | {union, [E]} | {inter, [E]} | {diff, E, [E]}
%% hull(): one primitive, the convex hull of its children's corners in
%% its own coordinates (the key of its mesh is the children, so it is
%% made once in an animation where only its placement changes)
%% in an extrusion (Env x2d => {Opts, M}): a hull of 2D shapes is a 2D
%% shape, their convex hull
object({object, hull, _Ps, Children}, Parent, Env = #{x2d := {_X, M}}, St0) ->
    Points = lists:append([points2d(C, M) || C <- Children]),
    shape(<<"hull">>, [glp_poly:hull(Points)], Parent, Env#{x2d_m => identity}, St0);
object({object, hull, _Ps, Children}, Parent, Env, St0) ->
    {Id, St1} = new_id(St0),
    {Mesh, St2} = mesh({hull, Children}, Env, St1),
    St3 = add_node(#{id => Id, name => <<"hull">>, parent => Parent, mesh => Mesh,
                     local => glp_mat:identity()}, St2),
    {{prim, Id}, St3};
object({object, Type, Ps, Children}, Parent, Env, St0) ->
    {Id, St1} = new_id(St0),
    case node_of(Type, Ps, Env) of
        {group, Name, Local0, Env10, Op} ->
            %% in an extrusion the transform goes into the shapes' points
            {Local, Env1} = case Env10 of
                                #{x2d := {X, M}} ->
                                    {glp_mat:identity(),
                                     Env10#{x2d => {X, glp_mat:mul(M, Local0)}}};
                                _ -> {Local0, Env10}
                            end,
            St2 = add_node(#{id => Id, name => Name, parent => Parent, mesh => none,
                             local => Local}, St1),
            {Es, St3} = case {Op, Env1} of
                            {union, _} -> children(Children, Id, Env1, St2);
                            {_, #{x2d := _}} -> children2d(Children, Id, Env1, St2);
                            _ -> children(Children, Id, Env1, St2)
                        end,
            {case {Op, Es} of
                 {diff, [E | Rest]} -> {diff, E, Rest};
                 {diff, []} -> {union, []};
                 {inter, _} -> {inter, Es};
                 {union, _} -> {union, Es}
             end, St3};
        {extrude, Name, X} ->
            St2 = add_node(#{id => Id, name => Name, parent => Parent, mesh => none,
                             local => glp_mat:identity()}, St1),
            {Es, St3} = children(Children, Id, Env#{x2d => {X, glp_mat:identity()}}, St2),
            {{union, Es}, St3};
        {shape, Name, Contours} ->
            shape(Name, Contours, Parent, Env, St0);
        {prim, _Name, _Geo} when is_map_key(x2d, Env) ->
            {{union, []}, warn(io_lib:format("3D object in a 2D context: ~s", [Type]), St0)};
        {prim, Name, Geo} ->
            {Mesh, St2} = mesh(Geo, Env, St1),
            St3 = add_node(#{id => Id, name => Name, parent => Parent, mesh => Mesh,
                             local => glp_mat:identity()}, St2),
            %% children of a primitive: OpenSCAD ignores them
            {{prim, Id}, St3};
        {unknown, Name} ->
            St2 = add_node(#{id => Id, name => Name, parent => Parent, mesh => none,
                             local => glp_mat:identity()}, St1),
            St3 = warn(io_lib:format("not drawn: ~s", [Type]), St2),
            {Es, St4} = children(Children, Id, Env, St3),
            {{union, Es}, St4}
    end;
object(Other, _Parent, _Env, St) ->
    {{union, []}, warn(io_lib:format("not an object: ~P", [Other, 6]), St)}.

%% the children of a 2D difference or intersection: all but the first
%% extruded a little longer at both ends, so that their caps are not in
%% the plane of the first one's (no z fighting; in OpenSCAD the 2D
%% booleans are exact, the longer part is outside what is drawn)
children2d([], _Id, _Env, St) -> {[], St};
children2d([C | Cs], Id, Env, St) ->
    K = maps:get(x2d_ext, Env, 0),
    {E, St1} = object(C, Id, Env, St),
    {Es, St2} = children(Cs, Id, Env#{x2d_ext => K + 1}, St1),
    {[E | Es], St2}.

%% a 2D shape: extruded as the extrusion it is in says, else a plate
shape(Name, Contours0, Parent, Env, St0) ->
    {Id, St1} = new_id(St0),
    {X, Contours} =
        case Env of
            #{x2d := {X0, M}} ->
                M1 = case maps:get(x2d_m, Env, M) of identity -> glp_mat:identity(); _ -> M end,
                {X0, [[xy(glp_mat:transform(M1, {PX, PY, 0.0})) || {PX, PY} <- C]
                      || C <- Contours0]};
            _ ->
                {#{type => linear, height => 1.0, center => true}, Contours0}
        end,
    case glp_poly:loops(Contours) of
        [] -> {{union, []}, St0};
        _ ->
            X1 = case {X, maps:get(x2d_ext, Env, 0)} of
                     {#{type := linear, height := H}, K} when K > 0 ->
                         X#{extend => K * 0.002 * abs(H)};
                     _ -> X
                 end,
            {Mesh, St2} = mesh({extrude, extrude_opts(X1, Contours), Contours}, Env, St1),
            St3 = add_node(#{id => Id, name => Name, parent => Parent, mesh => Mesh,
                             local => glp_mat:identity()}, St2),
            {{prim, Id}, St3}
    end.

xy({X, Y, _}) -> {X, Y}.

%% slices and segments: from the shape's size and the extrusion's $fn..
extrude_opts(X = #{type := linear, twist := T, slices := undef, fparams := Ps}, Cs)
  when T /= 0 ->
    R = lists:max([0.0 | [math:sqrt(PX * PX + PY * PY) || C <- Cs, {PX, PY} <- C]]),
    maps:remove(fparams, X#{slices => max(1, ceil(fragments(R, Ps) * abs(T) / 360))});
extrude_opts(X = #{type := linear, slices := S}, _Cs) ->
    maps:remove(fparams, X#{slices => case S of N when is_integer(N), N > 0 -> N; _ -> 1 end});
extrude_opts(X = #{type := rotate, angle := A, fparams := Ps}, Cs) ->
    R = lists:max([0.0 | [PX || C <- Cs, {PX, _} <- C]]),
    maps:remove(fparams, X#{segments => max(1, ceil(fragments(R, Ps) * abs(A) / 360))});
extrude_opts(X, _Cs) -> X.

%% the points of 2D shapes, through their transforms (for a 2D hull)
points2d({object, difference, _Ps, [Body | _]}, M) ->
    points2d(Body, M);
points2d({object, Type, Ps, Children}, M) ->
    case node_of(Type, Ps, #{color => ?DEFAULT_COLOR}) of
        {group, _, Local, _, _} ->
            M1 = glp_mat:mul(M, Local),
            lists:append([points2d(C, M1) || C <- Children]);
        {shape, _, Cs} ->
            [xy(glp_mat:transform(M, {X, Y, 0.0})) || C <- Cs, {X, Y} <- C];
        {unknown, _} when Type =:= hull ->
            lists:append([points2d(C, M) || C <- Children]);
        _ -> []
    end;
points2d(_, _) -> [].

children(Cs, Id, Env, St) ->
    {Es, St1} = lists:foldl(fun(C, {Acc, S}) ->
                                    {E, S1} = object(C, Id, Env, S),
                                    {[E | Acc], S1}
                            end, {[], St}, Cs),
    {lists:reverse(Es), St1}.

%% ---------------------------------------------------------------------
%% CSG: the expression as a sum of products {Pos, Neg} (Goldfeather);
%% the products that need CSG (more than one primitive) are kept
%% ---------------------------------------------------------------------

products(Expr, St) ->
    try nf(Expr) of
        Ps ->
            {[#{pos => P, neg => N} || {P, N} <- Ps, length(P) + length(N) > 1, P =/= []], St}
    catch
        throw:too_many ->
            {[], warn(io_lib:format("CSG: more than ~w products, booleans not drawn",
                                    [?MAX_PRODUCTS]), St)}
    end.

nf({prim, Id}) -> [{[Id], []}];
nf({union, Es}) -> check(lists:append([nf(E) || E <- Es]));
nf({inter, []}) -> [];
nf({inter, [E | Es]}) ->
    lists:foldl(fun(E2, Acc) ->
                        Ps2 = nf(E2),
                        check([{P1 ++ P2, N1 ++ N2} || {P1, N1} <- Acc, {P2, N2} <- Ps2])
                end, nf(E), Es);
nf({diff, E, Subs}) ->
    %% X - (Q1 u Q2 ...) = ((X - Q1) - Q2) ...
    Qs = lists:append([nf(Sub) || Sub <- Subs]),
    lists:foldl(fun(Q, Acc) -> check(lists:append([subtract(X, Q) || X <- Acc])) end,
                nf(E), Qs).

%% X - (QP1 n QP2 ... - QN1 u ...) = u_q (X - q)  u  u_r (X n r)
subtract({P, N}, {QP, QN}) ->
    [{P, N ++ [Q]} || Q <- QP] ++ [{P ++ [R], N} || R <- QN].

check(Ps) when length(Ps) > ?MAX_PRODUCTS -> throw(too_many);
check(Ps) -> Ps.

node_of(translate, Ps, Env) ->
    V = vec3(get(v, Ps), 0),
    {group, label("translate", V), apply_vec(fun glp_mat:translate/3, V), Env, union};
node_of(scale, Ps, Env) ->
    V = vec3(get(v, Ps), 1),
    {group, label("scale", V), apply_vec(fun glp_mat:scale/3, V), Env, union};
node_of(rotate, Ps, Env) ->
    {Name, M} = rotation(get(a, Ps), get(v, Ps)),
    {group, Name, M, Env, union};
node_of(color, Ps, Env) ->
    C = try scad_eval:color(Ps) of
            L when is_list(L) -> [float(X) || X <- L];
            _ -> ?DEFAULT_COLOR
        catch _:_ -> ?DEFAULT_COLOR
        end,
    {group, label("color", C), glp_mat:identity(), Env#{color => C}, union};
node_of(union, _Ps, Env) ->
    {group, <<"union">>, glp_mat:identity(), Env, union};
node_of(difference, _Ps, Env) ->
    %% the first child is the body, the rest is taken away
    {group, <<"difference">>, glp_mat:identity(), Env, diff};
node_of(intersection, _Ps, Env) ->
    {group, <<"intersection">>, glp_mat:identity(), Env, inter};
node_of(cube, Ps, _Env) ->
    Size = vec3(get(size, Ps), 1),
    Center = get(center, Ps) =:= true,
    {prim, label("cube", Size), {cube, Size, Center}};
node_of(sphere, Ps, _Env) ->
    R = getf(r, Ps, 1.0),
    N = fragments(R, Ps),
    {prim, iolist_to_binary(io_lib:format("sphere r=~s", [num(R)])), {sphere, R, N}};
node_of(cylinder, Ps, _Env) ->
    H = getf(h, Ps, 1.0), R1 = getf(r1, Ps, 1.0), R2 = getf(r2, Ps, 1.0),
    Center = get(center, Ps) =:= true,
    N = fragments(max(R1, R2), Ps),
    Name = case R1 == R2 of
               true -> io_lib:format("cylinder h=~s r=~s", [num(H), num(R1)]);
               false -> io_lib:format("cylinder h=~s r1=~s r2=~s", [num(H), num(R1), num(R2)])
           end,
    {prim, iolist_to_binary(Name), {cylinder, H, R1, R2, Center, N}};
node_of(square, Ps, _Env) ->
    [SX, SY] = case get(size, Ps) of
                   [A, B | _] when is_number(A), is_number(B) -> [float(A), float(B)];
                   N when is_number(N) -> [float(N), float(N)];
                   _ -> [1.0, 1.0]
               end,
    {X0, Y0} = case get(center, Ps) =:= true of
                   true -> {-SX / 2, -SY / 2};
                   false -> {0.0, 0.0}
               end,
    {shape, label("square", [SX, SY]),
     [[{X0, Y0}, {X0 + SX, Y0}, {X0 + SX, Y0 + SY}, {X0, Y0 + SY}]]};
node_of(circle, Ps, _Env) ->
    R = getf(r, Ps, 1.0),
    N = fragments(R, Ps),
    {shape, iolist_to_binary(io_lib:format("circle r=~s", [num(R)])),
     [[{R * math:cos(2 * math:pi() * I / N), R * math:sin(2 * math:pi() * I / N)}
       || I <- lists:seq(0, N - 1)]]};
node_of(polygon, Ps, _Env) ->
    Points = [{float(X), float(Y)} || [X, Y | _] <- list_or(get(points, Ps)),
                                      is_number(X), is_number(Y)],
    T = list_to_tuple(Points),
    Contours = case get(paths, Ps) of
                   Paths = [P | _] when is_list(P) ->
                       [[element(I + 1, T) || I <- Path, is_integer(I),
                                              I >= 0, I < tuple_size(T)]
                        || Path <- Paths, is_list(Path)];
                   _ -> [Points]
               end,
    {shape, iolist_to_binary(io_lib:format("polygon ~w points", [length(Points)])),
     Contours};
node_of(linear_extrude, Ps, _Env) ->
    H = getf(height, Ps, 100.0),
    Scale = case get(scale, Ps) of
                [A, B | _] when is_number(A), is_number(B) -> {float(A), float(B)};
                N when is_number(N) -> float(N);
                _ -> 1.0
            end,
    Twist = getf(twist, Ps, 0.0),
    {extrude, iolist_to_binary(io_lib:format("linear_extrude h=~s", [num(H)])),
     #{type => linear, height => H, center => get(center, Ps) =:= true,
       twist => Twist, slices => get(slices, Ps), scale => Scale, fparams => Ps}};
node_of(rotate_extrude, Ps, _Env) ->
    A = getf(angle, Ps, 360.0),
    {extrude, iolist_to_binary(io_lib:format("rotate_extrude ~s", [num(A)])),
     #{type => rotate, angle => A, fparams => Ps}};
node_of(Type, _Ps, _Env) ->
    {unknown, iolist_to_binary(io_lib:format("~s (not drawn)", [Type]))}.

list_or(L) when is_list(L) -> L;
list_or(_) -> [].

%% OpenSCAD: rotate(a=[x,y,z]) is x first, then y, then z; rotate(a, v)
%% around the axis v; rotate(a) around z
rotation(A, _V) when is_list(A) ->
    [X, Y, Z] = vec3(A, 0),
    {label("rotate", [X, Y, Z]),
     glp_mat:mul([glp_mat:rotate(Z, 0, 0, 1), glp_mat:rotate(Y, 0, 1, 0),
                  glp_mat:rotate(X, 1, 0, 0)])};
rotation(A, V) when is_number(A), is_list(V) ->
    [X, Y, Z] = vec3(V, 0),
    Name = iolist_to_binary(io_lib:format("rotate ~s around [~s,~s,~s]",
                                          [num(A), num(X), num(Y), num(Z)])),
    case X == 0 andalso Y == 0 andalso Z == 0 of
        true -> {Name, glp_mat:identity()};
        false -> {Name, glp_mat:rotate(float(A), X, Y, Z)}
    end;
rotation(A, _) when is_number(A) ->
    {iolist_to_binary(io_lib:format("rotate ~s", [num(A)])), glp_mat:rotate(float(A), 0, 0, 1)};
rotation(_, _) ->
    {<<"rotate">>, glp_mat:identity()}.

apply_vec(F, [X, Y, Z]) -> F(X, Y, Z).

get(K, Ps) -> proplists:get_value(K, Ps, undef).

%% a number parameter as a float, Default when it is not a number
getf(K, Ps, Default) ->
    case get(K, Ps) of
        X when is_number(X) -> float(X);
        _ -> Default
    end.

%% a number or vector parameter as [X,Y,Z] floats (missing parts: Default)
vec3(N, _D) when is_number(N) -> [float(N), float(N), float(N)];
vec3(L, D) when is_list(L) ->
    L1 = [float(X) || X <- L, is_number(X)],
    case L1 ++ lists:duplicate(3, float(D)) of
        [X, Y, Z | _] -> [X, Y, Z]
    end;
vec3(_, D) -> [float(D), float(D), float(D)].

label(Op, V) ->
    iolist_to_binary([Op, " [", lists:join(",", [num(X) || X <- V]), "]"]).

num(X) when is_integer(X) -> integer_to_list(X);
num(X) when X == trunc(X), abs(X) < 1.0e15 -> integer_to_list(trunc(X));
num(X) -> float_to_list(X, [{decimals, 4}, compact]).

new_id(St = #st{next = N}) -> {N, St#st{next = N + 1}}.

add_node(N, St = #st{nodes = Ns}) -> St#st{nodes = [N | Ns]}.

warn(W, St = #st{warnings = Ws}) -> St#st{warnings = [lists:flatten(W) | Ws]}.

%% ---------------------------------------------------------------------
%% materials and meshes (one mesh per geometry and material)
%% ---------------------------------------------------------------------

material(#{color := C}, St = #st{materials = Ms}) ->
    {RGB, Alpha} = case C of
                       [R, G, B, A | _] -> {{R, G, B}, A};
                       [R, G, B] -> {{R, G, B}, 1.0};
                       _ -> {list_to_tuple(?DEFAULT_COLOR), 1.0}
                   end,
    {Diffuse, Tr} = {RGB, 1.0 - Alpha},
    Name = iolist_to_binary(io_lib:format("~w", [{Diffuse, Tr}])),
    {Name, case maps:is_key(Name, Ms) of
               true -> St;
               false ->
                   {DR, DG, DB} = Diffuse,
                   M = glp_scene:material(#{name => Name, diffuse => Diffuse,
                                            ambient => {DR * 0.4, DG * 0.4, DB * 0.4},
                                            specular => {0.3, 0.3, 0.3},
                                            shininess => 0.3, transparency => Tr,
                                            two_sided => true}),
                   St#st{materials = Ms#{Name => M}}
           end}.

mesh(Geo, Env, St0) ->
    {Mat, St1} = material(Env, St0),
    Key = iolist_to_binary(io_lib:format("~w", [{Geo, Mat}])),
    Name = <<"m", (integer_to_binary(erlang:phash2(Key), 36))/binary, "-",
             (atom_to_binary(element(1, Geo)))/binary>>,
    case maps:is_key(Name, St1#st.meshes) of
        true -> {Name, St1};
        false when is_map_key(Name, St1#st.cache) ->
            Mesh = #{prims := [#{positions := P, count := C}]} = maps:get(Name, St1#st.cache),
            Obj = {Name, byte_size(P) div 12, C div 3},
            {Name, St1#st{meshes = (St1#st.meshes)#{Name => Mesh},
                          objects = [Obj | St1#st.objects]}};
        false ->
            {Pos, Nrm, Tris} = tessellate(Geo),
            Posb = glp_scene:f32(lists:append([[X, Y, Z] || {X, Y, Z} <- Pos])),
            Nrmb = glp_scene:f32(lists:append([[X, Y, Z] || {X, Y, Z} <- Nrm])),
            Ix = << <<A:32/native, B:32/native, C:32/native>> || {A, B, C} <- Tris >>,
            Prim = #{material => Mat, positions => Posb, normals => Nrmb, uv => none,
                     indices => {?GL_UNSIGNED_INT, Ix}, count => 3 * length(Tris)},
            Mesh = #{name => Name, prims => [Prim], bbox => glp_scene:positions_bbox(Posb)},
            Obj = {Name, length(Pos), length(Tris)},
            {Name, St1#st{meshes = (St1#st.meshes)#{Name => Mesh},
                          objects = [Obj | St1#st.objects]}}
    end.

%% ---------------------------------------------------------------------
%% tessellation, as OpenSCAD does it
%% ---------------------------------------------------------------------

%% the number of fragments of a circle of radius R
fragments(R, Ps) ->
    fragments(R, num_or(get('$fn', Ps), 0), num_or(get('$fs', Ps), ?FS),
              num_or(get('$fa', Ps), ?FA)).

fragments(R, _Fn, _Fs, _Fa) when R < 1.0e-6 -> 3;
fragments(_R, Fn, _Fs, _Fa) when Fn > 0 -> max(3, trunc(Fn));
fragments(R, _Fn, Fs, Fa) ->
    trunc(ceil(max(min(360.0 / Fa, R * 2 * math:pi() / Fs), 5.0))).

num_or(N, _) when is_number(N) -> N;
num_or(_, D) -> D.

%% -> {[Position], [Normal], [{A,B,C}]} (0 based, counter clockwise)
tessellate({cube, [SX, SY, SZ], Center}) ->
    {X0, Y0, Z0} = case Center of
                       true -> {-SX / 2, -SY / 2, -SZ / 2};
                       false -> {0.0, 0.0, 0.0}
                   end,
    {X1, Y1, Z1} = {X0 + SX, Y0 + SY, Z0 + SZ},
    %% each face: normal and its corners counter clockwise seen from outside
    Faces = [{{-1.0, 0.0, 0.0}, [{X0,Y0,Z0}, {X0,Y0,Z1}, {X0,Y1,Z1}, {X0,Y1,Z0}]},
             {{1.0, 0.0, 0.0},  [{X1,Y0,Z0}, {X1,Y1,Z0}, {X1,Y1,Z1}, {X1,Y0,Z1}]},
             {{0.0, -1.0, 0.0}, [{X0,Y0,Z0}, {X1,Y0,Z0}, {X1,Y0,Z1}, {X0,Y0,Z1}]},
             {{0.0, 1.0, 0.0},  [{X0,Y1,Z0}, {X0,Y1,Z1}, {X1,Y1,Z1}, {X1,Y1,Z0}]},
             {{0.0, 0.0, -1.0}, [{X0,Y0,Z0}, {X0,Y1,Z0}, {X1,Y1,Z0}, {X1,Y0,Z0}]},
             {{0.0, 0.0, 1.0},  [{X0,Y0,Z1}, {X1,Y0,Z1}, {X1,Y1,Z1}, {X0,Y1,Z1}]}],
    quads(Faces);
tessellate({extrude, X = #{type := linear}, Contours}) ->
    glp_poly:linear_extrude(Contours, X);
tessellate({extrude, X = #{type := rotate}, Contours}) ->
    glp_poly:rotate_extrude(Contours, X);
tessellate({hull, Children}) ->
    glp_hull:mesh(lists:append([corners(C, glp_mat:identity()) || C <- Children]));
%% rings at the middle of (N+1) div 2 bands, a pole cap on each end
tessellate({sphere, R, N}) ->
    Rings = (N + 1) div 2,
    Ring = fun(I) ->
                   Phi = math:pi() * (I + 0.5) / Rings,
                   [{R * math:sin(Phi) * math:cos(2 * math:pi() * J / N),
                     R * math:sin(Phi) * math:sin(2 * math:pi() * J / N),
                     R * math:cos(Phi)} || J <- lists:seq(0, N - 1)]
           end,
    Pos = lists:append([Ring(I) || I <- lists:seq(0, Rings - 1)]),
    Nrm = [norm(P) || P <- Pos],
    V = fun(I, J) -> I * N + (J rem N) end,
    Bands = lists:append([[{V(I, J), V(I + 1, J), V(I + 1, J + 1)},
                           {V(I, J), V(I + 1, J + 1), V(I, J + 1)}]
                          || I <- lists:seq(0, Rings - 2), J <- lists:seq(0, N - 1)]),
    Top = [{V(0, 0), V(0, J), V(0, J + 1)} || J <- lists:seq(1, N - 2)],
    L = Rings - 1,
    Bottom = [{V(L, 0), V(L, J + 1), V(L, J)} || J <- lists:seq(1, N - 2)],
    {Pos, Nrm, Top ++ Bands ++ Bottom};
tessellate({cylinder, H, R1, R2, Center, N}) ->
    {Z0, Z1} = case Center of
                   true -> {-H / 2, H / 2};
                   false -> {0.0, H}
               end,
    Ang = [2 * math:pi() * J / N || J <- lists:seq(0, N - 1)],
    Slope = case abs(H) < 1.0e-12 of true -> 0.0; false -> (R1 - R2) / H end,
    %% the side: smooth normals, a vertex per corner
    Side = lists:append([[{R1 * math:cos(A), R1 * math:sin(A), Z0},
                          {R2 * math:cos(A), R2 * math:sin(A), Z1}] || A <- Ang]),
    SideN = lists:append([[norm({math:cos(A), math:sin(A), Slope}),
                           norm({math:cos(A), math:sin(A), Slope})] || A <- Ang]),
    S = fun(J, K) -> 2 * (J rem N) + K end,
    SideT = lists:append([[{S(J, 0), S(J + 1, 0), S(J + 1, 1)},
                           {S(J, 0), S(J + 1, 1), S(J, 1)}] || J <- lists:seq(0, N - 1)]),
    %% the caps (none where the radius is 0)
    {Pos1, Nrm1, Tri1} = cap(R1, Z0, Ang, {0.0, 0.0, -1.0}, length(Side), down),
    {Pos2, Nrm2, Tri2} = cap(R2, Z1, Ang, {0.0, 0.0, 1.0}, length(Side) + length(Pos1), up),
    {Side ++ Pos1 ++ Pos2, SideN ++ Nrm1 ++ Nrm2, SideT ++ Tri1 ++ Tri2}.

cap(R, _Z, _Ang, _N, _Base, _Dir) when R < 1.0e-9 -> {[], [], []};
cap(R, Z, Ang, Nrm, Base, Dir) ->
    Pos = [{R * math:cos(A), R * math:sin(A), Z} || A <- Ang],
    N = length(Pos),
    Tris = [case Dir of
                up -> {Base, Base + J, Base + J + 1};
                down -> {Base, Base + J + 1, Base + J}
            end || J <- lists:seq(1, N - 2)],
    {Pos, lists:duplicate(N, Nrm), Tris}.

%% the corners of an object's primitives, in the coordinates M is from;
%% of a difference the body only (the hull of what is left is inside it)
corners({object, difference, _Ps, [Body | _]}, M) ->
    corners(Body, M);
corners({object, Type, Ps, Children}, M) ->
    case node_of(Type, Ps, #{color => ?DEFAULT_COLOR}) of
        {group, _, Local, _, _} ->
            M1 = glp_mat:mul(M, Local),
            lists:append([corners(C, M1) || C <- Children]);
        {prim, _, Geo} ->
            {Pos, _, _} = tessellate(Geo),
            [glp_mat:transform(M, P) || P <- Pos];
        {shape, _, Cs} ->
            [glp_mat:transform(M, {X, Y, 0.0}) || C <- Cs, {X, Y} <- C];
        {unknown, _} when Type =:= hull ->
            lists:append([corners(C, M) || C <- Children]);
        _ -> []
    end;
corners(_, _) -> [].

quads(Faces) ->
    {Pos, Nrm, Tris, _} =
        lists:foldl(fun({Nm, Cs}, {P, Nn, T, B}) ->
                            {P ++ Cs, Nn ++ [Nm, Nm, Nm, Nm],
                             T ++ [{B, B + 1, B + 2}, {B, B + 2, B + 3}], B + 4}
                    end, {[], [], [], 0}, Faces),
    {Pos, Nrm, Tris}.

norm({X, Y, Z}) ->
    L = math:sqrt(X * X + Y * Y + Z * Z),
    case L < 1.0e-12 of
        true -> {0.0, 0.0, 1.0};
        false -> {X / L, Y / L, Z / L}
    end.
