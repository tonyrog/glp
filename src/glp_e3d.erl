%%% @author Tony Rogvall <tony@rogvall.se>
%%% @copyright (C) 2026, Tony Rogvall
%%% @doc
%%%    Models read with the wings e3d importers (.obj, .bzw; e3d_tds
%%%    too, but glp_3ds keeps the keyframer) into the internal format
%%%    (glp_scene).  Needs wings (e3d) in the code path.
%%%
%%%    Polygons are triangulated; a mesh without normals gets them from
%%%    e3d_mesh:vertex_normals/1 (smooth, hard edges kept).  Materials
%%%    use the opengl properties and the diffuse map.  e3d is Y up
%%%    (up => y), except an OpenSCAD export (Z up, as written).
%%% @end
%%% Created :  9 Dec 2026 by Tony Rogvall <tony@rogvall.se>

-module(glp_e3d).

-export([load/1, scene/1, to_scene/1]).

-include("e3d/e3d.hrl").

maybe_set_code_path() ->
    case code:is_loaded(e3d_obj) of
	false ->
	    OnPath = lists:any(fun(X) -> X end, 
			       [lists:suffix("glp/ebin/e3d", P)||
				   P <- code:get_path()]),
	    if OnPath ->
		    ok;
	       true ->
		    Dir = filename:join([code:lib_dir(glp),"ebin","e3d"]),
		    code:add_path(Dir)
	    end;
	true ->
	    ok
    end.

load(Filename) ->
    maybe_set_code_path(),
    try
        case string:lowercase(filename:extension(Filename)) of
            ".bzw" -> e3d_bzw:import(Filename);
            ".obj" -> e3d_obj:import(Filename);
            ".3ds" -> e3d_tds:import(Filename);
            ".tds" -> e3d_tds:import(Filename);
            ".stl" -> e3d_stl:import(Filename);
            Ext -> {error, {unknown_format, Ext}}
        end
    catch
        error:undef -> {error, no_e3d}
    end.

scene(File) ->
    case load(File) of
        {ok, E3d = #e3d_file{}} ->
            Dir = case E3d#e3d_file.dir of
                      undefined -> filename:dirname(File);
                      D -> D
                  end,
            S = to_scene(E3d#e3d_file{dir = Dir}),
            {ok, S#{up => up(File)}};
        {error, _} = E -> E;
        Other -> {error, Other}
    end.

to_scene(#e3d_file{objs = Objs, mat = Mat0, dir = Dir}) ->
    Mats = maps:from_list([{Name, material(Name, Props, Dir)} || {Name, Props} <- Mat0]),
    Numbered = lists:zip(lists:seq(0, length(Objs) - 1), Objs),
    Meshes = maps:from_list([{{mesh, I}, mesh(I, O, Mats)} || {I, O} <- Numbered]),
    Nodes = [#{id => I, name => name(I, O), parent => -1, mesh => {mesh, I},
               local => e3d_mat:expand((O#e3d_object.obj)#e3d_mesh.matrix)}
             || {I, O} <- Numbered],
    #{meshes => Meshes, materials => Mats, nodes => Nodes, up => y,
      frames => {0, 0},
      objects => [{name(I, O), length((O#e3d_object.obj)#e3d_mesh.vs),
                   lists:sum([C div 3 || #{count := C} <- maps:get(prims, maps:get({mesh, I}, Meshes))])}
                  || {I, O} <- Numbered],
      warnings => [], format => e3d}.

%% OpenSCAD writes its own Z up coordinates
up(File) ->
    case file:open(File, [read, binary, raw]) of
        {ok, Fd} ->
            Head = case file:read(Fd, 256) of {ok, B} -> B; _ -> <<>> end,
            file:close(Fd),
            case binary:match(Head, <<"OpenSCAD">>) of
                nomatch -> y;
                _ -> z
            end;
        _ -> y
    end.

name(I, #e3d_object{name = undefined}) -> iolist_to_binary(io_lib:format("object ~w", [I]));
name(_, #e3d_object{name = Name}) -> unicode:characters_to_binary(Name).

%% ---------------------------------------------------------------------

mesh(I, #e3d_object{obj = Mesh0}, Mats) ->
    Mesh1 = e3d_mesh:triangulate(Mesh0),
    Mesh = case Mesh1#e3d_mesh.ns of
               [] -> e3d_mesh:vertex_normals(Mesh1);
               _ -> Mesh1
           end,
    #e3d_mesh{vs = Vs0, ns = Ns0, tx = Tx0, fs = Fs} = Mesh,
    Vs = list_to_tuple(Vs0), Ns = list_to_tuple(Ns0), Tx = list_to_tuple(Tx0),
    %% faces by their (first) material
    Groups = lists:foldl(fun(F = #e3d_face{mat = M}, Acc) ->
                                 Key = case M of
                                           [Name | _] when is_map_key(Name, Mats) -> Name;
                                           _ -> default
                                       end,
                                 maps:update_with(Key, fun(L) -> [F | L] end, [F], Acc)
                         end, #{}, Fs),
    Prims = [prim(Mat, lists:reverse(Faces), Vs, Ns, Tx)
             || {Mat, Faces} <- maps:to_list(Groups)],
    #{name => iolist_to_binary(io_lib:format("mesh ~w", [I])), prims => Prims,
      bbox => glp_scene:positions_bbox(glp_scene:f32(lists:append([[X, Y, Z] || {X, Y, Z} <- Vs0])))}.

%% unindexed triangles: e3d faces index positions, normals and texture
%% coordinates separately
prim(Mat, Faces, Vs, Ns, Tx) ->
    Tris = [F || F = #e3d_face{vs = [_, _, _]} <- Faces],
    V3 = fun({X, Y, Z}) -> <<X:32/float-native, Y:32/float-native, Z:32/float-native>> end,
    Pos = << <<(V3(element(A + 1, Vs)))/binary, (V3(element(B + 1, Vs)))/binary,
               (V3(element(C + 1, Vs)))/binary>> || #e3d_face{vs = [A, B, C]} <- Tris >>,
    Nrm = << <<(V3(element(A + 1, Ns)))/binary, (V3(element(B + 1, Ns)))/binary,
               (V3(element(C + 1, Ns)))/binary>> || #e3d_face{ns = [A, B, C]} <- Tris >>,
    Textured = tuple_size(Tx) > 0 andalso
        lists:all(fun(#e3d_face{tx = T}) -> length(T) =:= 3 end, Tris),
    %% e3d (obj) v grows upwards, image rows are stored top first
    T2 = fun(I) -> {U, V} = element(I + 1, Tx),
                   <<U:32/float-native, (1.0 - V):32/float-native>> end,
    UV = case Textured of
             false -> none;
             true -> << <<(T2(A))/binary, (T2(B))/binary, (T2(C))/binary>>
                        || #e3d_face{tx = [A, B, C]} <- Tris >>
         end,
    #{material => Mat, positions => Pos,
      normals => case byte_size(Nrm) =:= byte_size(Pos) of
                     true -> Nrm;
                     false -> flat_normals(Pos)
                 end,
      uv => UV, indices => none, count => 3 * length(Tris)}.

flat_normals(Pos) ->
    << <<(binary:copy(n(A, B, C), 3))/binary>>
       || <<A:12/binary, B:12/binary, C:12/binary>> <= Pos >>.

n(<<AX:32/float-native, AY:32/float-native, AZ:32/float-native>>,
  <<BX:32/float-native, BY:32/float-native, BZ:32/float-native>>,
  <<CX:32/float-native, CY:32/float-native, CZ:32/float-native>>) ->
    {X, Y, Z} = e3d_vec:norm(e3d_vec:cross({BX - AX, BY - AY, BZ - AZ},
                                           {CX - AX, CY - AY, CZ - AZ})),
    <<X:32/float-native, Y:32/float-native, Z:32/float-native>>.

%% ---------------------------------------------------------------------

material(Name, Props, Dir) ->
    GL = proplists:get_value(opengl, Props, []),
    Maps = proplists:get_value(maps, Props, []),
    {DR, DG, DB, DA} = rgba(proplists:get_value(diffuse, GL, {0.7, 0.7, 0.7, 1.0})),
    Tex = case proplists:get_value(diffuse, Maps) of
              F when is_list(F); is_binary(F) ->
                  File = unicode:characters_to_list(F),
                  {file, case filename:pathtype(File) of
                             absolute -> File;
                             _ -> filename:join(Dir, File)
                         end};
              _ -> none
          end,
    glp_scene:material(
      #{name => unicode:characters_to_binary(atom_to_list(Name)),
        ambient => rgb(proplists:get_value(ambient, GL, {0.3, 0.3, 0.3})),
        diffuse => {DR, DG, DB},
        specular => rgb(proplists:get_value(specular, GL, {0.2, 0.2, 0.2})),
        shininess => float(proplists:get_value(shininess, GL, 0.2)),
        transparency => 1.0 - DA,
        texture => Tex}).

rgba({R, G, B}) -> {float(R), float(G), float(B), 1.0};
rgba({R, G, B, A}) -> {float(R), float(G), float(B), float(A)}.

rgb(C) -> {R, G, B, _} = rgba(C), {R, G, B}.
