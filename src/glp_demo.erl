%%% Hierarchical scene demo: sun, planet and moon, each level with its
%%% own animated local matrix.  Meshes are uploaded once as VBOs
%%% (glp:data/2 -> bufferData), per frame only the matrix stack and a
%%% drawElements per node are sent.
%%%
%%%   glp_demo:start().                       own window, model A
%%%   glp_demo:start(#{model => c}).          commands as data
%%%   glp_demo:start(#{epx => true}).         render into an epx window
%%%   glp_demo:snapshot("frame.png", #{t => 2.0}).
-module(glp_demo).
-export([start/0, start/1, snapshot/2]).
-export([scene/0, render/2, write_png/4]).

-include("../include/gl.hrl").

-define(W, 640).
-define(H, 480).

start() -> start(#{}).

start(Opts) ->
    Model = maps:get(model, Opts, a),
    Secs = maps:get(seconds, Opts, infinity),
    {Ctx, Win} = open(Opts),
    glp:make_current(Ctx),
    Scene = setup(?W, ?H),
    T0 = erlang:monotonic_time(millisecond),
    Frames = loop(Ctx, Win, Model, Scene, T0, Secs, 0),
    T1 = erlang:monotonic_time(millisecond),
    io:format("~w frames in ~.2f s, ~.1f fps~n",
              [Frames, (T1 - T0) / 1000, Frames * 1000 / max(1, T1 - T0)]),
    close(Ctx, Win).

%% Render one frame at time T and save it as PNG
snapshot(File, Opts) ->
    {Ctx, Win} = open(Opts#{debug => true}),
    glp:make_current(Ctx),
    Scene = setup(?W, ?H),
    T = maps:get(t, Opts, 1.0),
    draw(maps:get(model, Opts, a), Scene, T),
    Pixels = glp:readPixels(0, 0, ?W, ?H, ?GL_RGB, ?GL_UNSIGNED_BYTE),
    glp:swapBuffers(),
    ok = write_png(File, ?W, ?H, Pixels),
    Errors = flush_errors(),
    close(Ctx, Win),
    {ok, Errors}.

flush_errors() ->
    receive {glp_error, _, Op, Code} -> [{Op, Code} | flush_errors()]
    after 0 -> []
    end.

open(Opts) ->
    Debug = maps:get(debug, Opts, false),
    case maps:get(epx, Opts, false) of
        false ->
            {ok, Ctx} = glp:create_context(#{width => ?W, height => ?H,
                                             title => "glp demo",
                                             debug => Debug,
                                             swap_interval => 1}),
            {Ctx, undefined};
        true ->
            epx:start(),
            Win = epx:window_create(40, 40, ?W, ?H, [key_press]),
            epx:window_attach(Win),
            Xid = wait_xid(Win, 100),
            {ok, Ctx} = glp:create_context(#{window => Xid, debug => Debug,
                                             swap_interval => 1}),
            {Ctx, Win}
    end.

%% the backend creates the X window asynchronously
wait_xid(_Win, 0) -> error(no_window);
wait_xid(Win, N) ->
    case epx:window_info(Win, window) of
        <<0:64>> -> timer:sleep(20), wait_xid(Win, N - 1);
        Bin when is_binary(Bin) -> Bin;
        _ -> timer:sleep(20), wait_xid(Win, N - 1)
    end.

close(Ctx, undefined) ->
    glp:release_current(), glp:close(Ctx);
close(Ctx, Win) ->
    glp:release_current(), glp:close(Ctx),
    %% let the GL thread let go of the window before epx destroys it
    receive {glp_event, _, destroyed} -> ok after 2000 -> ok end,
    epx:window_detach(Win).

loop(Ctx, Win, Model, Scene, T0, Secs, N) ->
    T = (erlang:monotonic_time(millisecond) - T0) / 1000,
    glp:frame(Ctx, fun() -> draw(Model, Scene, T) end),
    case quit(Win) orelse (Secs =/= infinity andalso T >= Secs) of
        true -> N + 1;
        false -> loop(Ctx, Win, Model, Scene, T0, Secs, N + 1)
    end.

quit(Win) ->
    receive
        {glp_event, _, close} -> true;
        {glp_event, _, {key, _, <<"Escape">>}} -> true;
        {glp_event, _, {key, _, <<"q">>}} -> true;
        {glp_event, _, {resize, W, H}} -> glp:viewport(0, 0, W, H), quit(Win);
        {glp_event, _, _} -> quit(Win);
        {epx_event, Win, close} -> true;
        {epx_event, Win, {key_press, $q, _, _}} -> true;
        {epx_event, Win, _} -> quit(Win)
    after 0 -> false
    end.

%% ---------------------------------------------------------------------
%% setup and scene
%% ---------------------------------------------------------------------

setup(W, H) ->
    glp:viewport(0, 0, W, H),
    glp:matrixMode(?GL_PROJECTION),
    glp:loadIdentity(),
    A = W / H,
    glp:frustum(-0.5 * A, 0.5 * A, -0.5, 0.5, 1.0, 100.0),
    glp:matrixMode(?GL_MODELVIEW),
    glp:loadIdentity(),
    [glp:enable(Cap) || Cap <- [?GL_DEPTH_TEST, ?GL_LIGHTING, ?GL_LIGHT0,
                                ?GL_NORMALIZE, ?GL_CULL_FACE]],
    glp:lightModelfv(?GL_LIGHT_MODEL_AMBIENT, {0.15, 0.15, 0.2, 1.0}),
    glp:enableClientState(?GL_VERTEX_ARRAY),
    glp:enableClientState(?GL_NORMAL_ARRAY),
    Sphere = upload(sphere(32, 16)),
    Cube = upload(cube()),
    scene(Sphere, Cube).

scene() -> scene(sphere, cube).

%% A node: #{local => fun(T) -> Matrix, mesh, color, emission, children}
scene(Sphere, Cube) ->
    node(fun(_) -> glp_mat:identity() end, none, [],
         [%% the sun spins, its children do not inherit the spin
          node(fun(T) -> glp_mat:mul(glp_mat:rotate(T * 20, 0, 1, 0),
                                     glp_mat:scale(1.6, 1.6, 1.6)) end,
               {Sphere, {1.0, 0.8, 0.2}, {0.9, 0.6, 0.1}}, [], []),
          %% planet orbit
          node(fun(T) -> glp_mat:mul(glp_mat:rotate(T * 35, 0, 1, 0),
                                     glp_mat:translate(5.5, 0, 0)) end,
               none, [],
               [node(fun(T) -> glp_mat:mul([glp_mat:rotate(23, 0, 0, 1),
                                           glp_mat:rotate(T * 90, 0, 1, 0),
                                           glp_mat:scale(0.7, 0.7, 0.7)]) end,
                     {Sphere, {0.2, 0.45, 1.0}, none}, [], []),
                %% moon orbit around the planet
                node(fun(T) -> glp_mat:mul(glp_mat:rotate(T * 140, 0.2, 1, 0),
                                           glp_mat:translate(1.5, 0, 0)) end,
                     none, [],
                     [node(fun(T) -> glp_mat:mul(glp_mat:rotate(T * 200, 1, 1, 0),
                                                 glp_mat:scale(0.25, 0.25, 0.25)) end,
                           {Cube, {0.8, 0.8, 0.8}, none}, [], [])])]),
          %% second planet with a tilted orbit
          node(fun(T) -> glp_mat:mul([glp_mat:rotate(-15, 1, 0, 0),
                                      glp_mat:rotate(T * -22, 0, 1, 0),
                                      glp_mat:translate(-8.5, 0, 0)]) end,
               none, [],
               [node(fun(T) -> glp_mat:mul(glp_mat:rotate(T * 60, 0, 1, 0),
                                           glp_mat:scale(0.9, 0.9, 0.9)) end,
                     {Sphere, {0.9, 0.3, 0.2}, none}, [], [])])]).

node(Local, Mesh, _Unused, Children) ->
    #{local => Local, mesh => Mesh, children => Children}.

camera(T) ->
    [{loadIdentity},
     {translatef, 0.0, -1.0, -20.0},
     {rotatef, 28.0 + 8 * math:sin(T * 0.3), 1.0, 0.0, 0.0},
     {lightfv, ?GL_LIGHT0, ?GL_POSITION, {0.0, 0.0, 0.0, 1.0}}].

%% ---------------------------------------------------------------------
%% Model C: the frame is a deep list of commands
%% ---------------------------------------------------------------------

draw(c, Scene, T) ->
    glp:exec([{clearColor, 0.02, 0.02, 0.06, 1.0},
              {clear, ?GL_COLOR_BUFFER_BIT bor ?GL_DEPTH_BUFFER_BIT},
              camera(T),
              render(Scene, T)]);
%% Model A: plain calls
draw(a, Scene, T) ->
    glp:clearColor(0.02, 0.02, 0.06, 1.0),
    glp:clear(?GL_COLOR_BUFFER_BIT bor ?GL_DEPTH_BUFFER_BIT),
    glp:exec(camera(T)),
    render_a(Scene, T).

render(#{local := Local, mesh := Mesh, children := Cs}, T) ->
    [pushMatrix,
     {multMatrixf, Local(T)},
     mesh_cmds(Mesh),
     [render(C, T) || C <- Cs],
     popMatrix].

mesh_cmds(none) -> [];
mesh_cmds({#{vbo := Vbo, ibo := Ibo, count := N}, {R, G, B}, Em}) ->
    {Er, Eg, Eb} = case Em of none -> {0.0, 0.0, 0.0}; _ -> Em end,
    [{materialfv, ?GL_FRONT_AND_BACK, ?GL_AMBIENT_AND_DIFFUSE, {R, G, B, 1.0}},
     {materialfv, ?GL_FRONT_AND_BACK, ?GL_EMISSION, {Er, Eg, Eb, 1.0}},
     {bindBuffer, ?GL_ARRAY_BUFFER, Vbo},
     {vertexPointer, 3, ?GL_FLOAT, 24, 0},
     {normalPointer, ?GL_FLOAT, 24, 12},
     {bindBuffer, ?GL_ELEMENT_ARRAY_BUFFER, Ibo},
     {drawElements, ?GL_TRIANGLES, N, ?GL_UNSIGNED_SHORT, 0}].

render_a(#{local := Local, mesh := Mesh, children := Cs}, T) ->
    glp:pushMatrix(),
    glp:multMatrixf(Local(T)),
    mesh_a(Mesh),
    [render_a(C, T) || C <- Cs],
    glp:popMatrix().

mesh_a(none) -> ok;
mesh_a({#{vbo := Vbo, ibo := Ibo, count := N}, {R, G, B}, Em}) ->
    {Er, Eg, Eb} = case Em of none -> {0.0, 0.0, 0.0}; _ -> Em end,
    glp:materialfv(?GL_FRONT_AND_BACK, ?GL_AMBIENT_AND_DIFFUSE, {R, G, B, 1.0}),
    glp:materialfv(?GL_FRONT_AND_BACK, ?GL_EMISSION, {Er, Eg, Eb, 1.0}),
    glp:bindBuffer(?GL_ARRAY_BUFFER, Vbo),
    glp:vertexPointer(3, ?GL_FLOAT, 24, 0),
    glp:normalPointer(?GL_FLOAT, 24, 12),
    glp:bindBuffer(?GL_ELEMENT_ARRAY_BUFFER, Ibo),
    glp:drawElements(?GL_TRIANGLES, N, ?GL_UNSIGNED_SHORT, 0).

%% ---------------------------------------------------------------------
%% meshes: interleaved {px,py,pz,nx,ny,nz} + ushort indices
%% ---------------------------------------------------------------------

upload({Verts, Indices}) ->
    [Vbo, Ibo] = glp:genBuffers(2),
    glp:bindBuffer(?GL_ARRAY_BUFFER, Vbo),
    glp:bufferData(?GL_ARRAY_BUFFER, glp:data(float, Verts), ?GL_STATIC_DRAW),
    glp:bindBuffer(?GL_ELEMENT_ARRAY_BUFFER, Ibo),
    glp:bufferData(?GL_ELEMENT_ARRAY_BUFFER, glp:data(ushort, Indices),
                   ?GL_STATIC_DRAW),
    #{vbo => Vbo, ibo => Ibo, count => length(Indices) * 3}.

sphere(Slices, Stacks) ->
    Verts = [begin
                 Phi = math:pi() * St / Stacks,
                 Theta = 2 * math:pi() * Sl / Slices,
                 X = math:sin(Phi) * math:cos(Theta),
                 Y = math:cos(Phi),
                 Z = -math:sin(Phi) * math:sin(Theta),
                 {X, Y, Z, X, Y, Z}
             end || St <- lists:seq(0, Stacks), Sl <- lists:seq(0, Slices)],
    Row = Slices + 1,
    Tris = lists:append(
             [[{I, I + Row, I + 1}, {I + 1, I + Row, I + Row + 1}]
              || St <- lists:seq(0, Stacks - 1), Sl <- lists:seq(0, Slices - 1),
                 I <- [St * Row + Sl]]),
    {Verts, Tris}.

cube() ->
    Faces = [{{1,0,0},  {0,1,0}, {0,0,-1}},
             {{-1,0,0}, {0,1,0}, {0,0,1}},
             {{0,1,0},  {0,0,-1}, {1,0,0}},
             {{0,-1,0}, {0,0,1}, {1,0,0}},
             {{0,0,1},  {0,1,0}, {1,0,0}},
             {{0,0,-1}, {0,1,0}, {-1,0,0}}],
    Verts = lists:append(
              [[{Nx + Ux*Su + Vx*Sv, Ny + Uy*Su + Vy*Sv, Nz + Uz*Su + Vz*Sv,
                 Nx, Ny, Nz}
                || {Su, Sv} <- [{-1,-1}, {-1,1}, {1,1}, {1,-1}]]
               || {{Nx,Ny,Nz}, {Ux,Uy,Uz}, {Vx,Vy,Vz}} <- Faces]),
    Tris = lists:append([[{B, B+1, B+2}, {B, B+2, B+3}]
                         || F <- lists:seq(0, 5), B <- [F * 4]]),
    {Verts, Tris}.

%% ---------------------------------------------------------------------
%% minimal PNG writer (RGB, rows bottom-up from glReadPixels)
%% ---------------------------------------------------------------------

write_png(File, W, H, Pixels) ->
    Stride = W * 3,
    Rows = [[0, binary:part(Pixels, Y * Stride, Stride)]
            || Y <- lists:seq(H - 1, 0, -1)],
    IHDR = <<W:32, H:32, 8, 2, 0, 0, 0>>,
    Data = zlib:compress(Rows),
    file:write_file(File, [<<137, "PNG", 13, 10, 26, 10>>,
                           chunk(<<"IHDR">>, IHDR),
                           chunk(<<"IDAT">>, Data),
                           chunk(<<"IEND">>, <<>>)]).

chunk(Type, Data) ->
    [<<(byte_size(Data)):32>>, Type, Data,
     <<(erlang:crc32([Type, Data])):32>>].
