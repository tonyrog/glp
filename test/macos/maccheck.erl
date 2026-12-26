%%% glp on macOS: what works.  Run by run.sh; every step on its own, with
%%% a time limit, as OK or FAIL and what it found, into report.txt.
-module(maccheck).
-export([run/1]).

-include("../../include/gl.hrl").

-define(W, 640).
-define(H, 480).

run([Dir, Window]) ->
    {ok, Fd} = file:open(filename:join(Dir, "report.txt"), [append]),
    put(report, Fd),
    out("~n== Erlang ==~n~s ~s, ~s~n",
        [erlang:system_info(otp_release), erlang:system_info(version),
         erlang:system_info(system_architecture)]),
    out("code paths: glp ~s, epx ~s, scad ~s, cl ~s~n",
        [where(glp), where(epx), where(scad_eval), where(cl)]),
    step("glp NIF loads, glp:info()", fun() -> glp:info() end),
    step("hidden context (CGL, no window, no main thread)", fun hidden/0),
    step("GL strings", fun gl_strings/0),
    step("framebuffer object, float texture", fun fbo/0),
    step("CSG shaders (glp_csg:init)", fun csg_init/0),
    step("render csg.scad offscreen -> csg.png", fun() -> render(Dir, "csg.scad", "csg.png", 0.0) end),
    step("render anim.scad at $t = 0.3 -> anim.png", fun() -> render(Dir, "anim.scad", "anim.png", 0.3) end),
    step("$t steps: re-evaluate 50 times", fun() -> anim_bench(Dir) end),
    step("compute shaders (glp_life needs GL 4.3)", fun compute/0),
    step("OpenCL (cl): platforms and devices", fun opencl/0),
    case Window of
        "window" ->
            step("glp_view in an epx window, 5 s (closes itself)",
                 fun() -> glp_view:show(filename:join(Dir, "csg.scad"),
                                        #{seconds => 5, outline => false}) end, 60000);
        _ ->
            out("~n(window test skipped: ./run.sh window)~n", [])
    end,
    out("~ndone~n", []),
    file:close(Fd),
    halt().

%% ---------------------------------------------------------------------

hidden() ->
    {ok, Ctx} = glp:create_context(#{width => ?W, height => ?H, visible => false}),
    put(ctx, Ctx),
    glp:make_current(Ctx),
    ok.

ctx() ->
    case get(ctx) of
        undefined -> hidden(), get(ctx);
        Ctx -> glp:make_current(Ctx), Ctx
    end.

gl_strings() ->
    ctx(),
    Ext = binary:split(glp:getString(?GL_EXTENSIONS), <<" ">>, [global, trim_all]),
    Want = [<<"GL_ARB_framebuffer_object">>, <<"GL_EXT_framebuffer_object">>,
            <<"GL_EXT_packed_depth_stencil">>, <<"GL_ARB_texture_float">>,
            <<"GL_ARB_texture_rg">>, <<"GL_ARB_vertex_buffer_object">>,
            <<"GL_ARB_shading_language_100">>, <<"GL_APPLE_flush_buffer_range">>],
    #{version => glp:getString(?GL_VERSION),
      renderer => glp:getString(?GL_RENDERER),
      vendor => glp:getString(?GL_VENDOR),
      glsl => glp:getString(?GL_SHADING_LANGUAGE_VERSION),
      extensions => length(Ext),
      has => [{W, lists:member(W, Ext)} || W <- Want]}.

fbo() ->
    ctx(),
    F = glp_fbo:new(64, 64),
    glp_fbo:bind(F),
    glp:exec([{clearColor, 0.25, 0.5, 0.75, 1.0}, {clear, ?GL_COLOR_BUFFER_BIT}]),
    <<R, G, B, _/binary>> = glp:readPixels(0, 0, 1, 1, ?GL_RGB, ?GL_UNSIGNED_BYTE),
    [T] = glp:genTextures(1),
    glp:exec([{bindTexture, ?GL_TEXTURE_2D, T},
              {texImage2D, ?GL_TEXTURE_2D, 0, ?GL_RGBA32F, 16, 16, 0, ?GL_RGBA, ?GL_FLOAT, null},
              {bindTexture, ?GL_TEXTURE_2D, 0}]),
    E = glp:getError(),
    glp:deleteTextures([T]),
    glp_fbo:unbind(),
    glp_fbo:free(F),
    #{pixel => {R, G, B}, expected => {64, 128, 191}, rgba32f_error => E}.

csg_init() ->
    ctx(),
    R = glp_csg:init(),
    glp_csg:free(R),
    #{programs => ok, gl_error => glp:getError()}.

render(Dir, Scad, Png, T) ->
    ctx(),
    F = glp_fbo:new(?W, ?H),
    glp_fbo:bind(F),
    {ok, V} = glp_view:load(filename:join(Dir, Scad),
                            #{t => T, period => 1.0, spin => 0, view => {30.0, 30.0},
                              outline => false}),
    glp_view:setup(?W, ?H),
    glp:exec(glp_view:scene(V)),
    Pixels = glp:readPixels(0, 0, ?W, ?H, ?GL_RGB, ?GL_UNSIGNED_BYTE),
    ok = glp_demo:write_png(filename:join(Dir, Png), ?W, ?H, Pixels),
    Err = glp:getError(),
    glp_view:free(V),
    glp_fbo:unbind(),
    glp_fbo:free(F),
    Bg = binary:part(Pixels, 0, 3),
    Drawn = length([1 || <<P:3/binary>> <= Pixels, P =/= Bg]),
    #{png => Png, pixels_not_background => Drawn, gl_error => Err}.

anim_bench(Dir) ->
    ctx(),
    F = glp_fbo:new(?W, ?H),
    glp_fbo:bind(F),
    {ok, V0} = glp_view:load(filename:join(Dir, "anim.scad"),
                             #{period => 1.0, steps => 100000, spin => 0, outline => false}),
    glp_view:setup(?W, ?H),
    Loop = fun L(0, V) -> V;
               L(N, V) -> V1 = glp_view:tick(V, 0.01), glp:exec(glp_view:scene(V1)),
                          glp:finish(), L(N - 1, V1) end,
    {Us, V1} = timer:tc(fun() -> Loop(50, V0) end),
    glp_view:free(V1),
    glp_fbo:unbind(),
    glp_fbo:free(F),
    #{ms_per_frame => Us / 50000}.

compute() ->
    ctx(),
    S = glp:createShader(?GL_COMPUTE_SHADER),
    E = glp:getError(),
    case S of
        0 -> error({no_compute_shaders, #{gl_error => E}});
        _ -> glp:deleteShader(S), #{create_compute_shader => S, gl_error => E}
    end.

opencl() ->
    case code:which(cl) of
        non_existing -> not_in_code_path;
        _ ->
            cl:start(),
            {ok, Ps} = cl:get_platform_ids(),
            [begin
                 {ok, PI} = cl:get_platform_info(P),
                 Ds = case cl:get_device_ids(P, all) of
                          {ok, L} -> L;
                          Err -> [Err]
                      end,
                 #{platform => maps:with([name, version, vendor], maps:from_list(PI)),
                   devices => [device(D) || D <- Ds]}
             end || P <- Ps]
    end.

device(D) ->
    case cl:get_device_info(D) of
        {ok, I} ->
            M = maps:from_list(I),
            Ext = maps:get(extensions, M, ""),
            #{name => maps:get(name, M, undefined),
              type => maps:get(type, M, undefined),
              version => maps:get(version, M, undefined),
              gl_sharing => [X || X <- ["cl_APPLE_gl_sharing", "cl_khr_gl_sharing"],
                                  string:find(Ext, X) =/= nomatch]};
        Err -> Err
    end.

%% ---------------------------------------------------------------------

step(Name, F) -> step(Name, F, 30000).

step(Name, F, Timeout) ->
    %% the steps run in this process (the context is its own); a hung
    %% step is reported by the watchdog, which then stops the VM
    Fd = get(report),
    W = spawn(fun() ->
                      receive done -> ok
                      after Timeout ->
                              S = io_lib:format("~nTIMEOUT ~s (~w s), stopped~n",
                                                [Name, Timeout div 1000]),
                              io:put_chars(S), io:put_chars(Fd, S),
                              file:close(Fd),
                              erlang:halt(1)
                      end
              end),
    R = try F() of
            V -> {ok, V}
        catch
            C:Why:St -> {fail, {C, Why, lists:sublist(St, 4)}}
        end,
    W ! done,
    case R of
        {ok, V1} -> out("~nOK    ~s~n      ~P~n", [Name, V1, 40]);
        {fail, E} -> out("~nFAIL  ~s~n      ~P~n", [Name, E, 60])
    end.

where(M) ->
    case code:which(M) of
        non_existing -> "MISSING";
        P -> filename:dirname(filename:dirname(P))
    end.

out(F, A) ->
    S = io_lib:format(F, A),
    io:put_chars(S),
    io:put_chars(get(report), S).
