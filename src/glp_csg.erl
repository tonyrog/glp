%%% @author Tony Rogvall <tony@rogvall.se>
%%% @copyright (C) 2026, Tony Rogvall
%%% @doc
%%%    CSG on the GPU, by depth and stencil (as OpenCSG, OpenSCAD's
%%%    preview): no mesh is cut, a moved part costs nothing.
%%%
%%%    The model is a sum of products, each the intersection of its pos
%%%    primitives less the union of its neg ones (glp_scad makes them).
%%%    For every product and every primitive X in it, the candidate
%%%    surface of X (its front faces when positive, its back faces when
%%%    negative) is drawn to the depth of an offscreen framebuffer, and
%%%    for every other primitive Y of the product the stencil counts
%%%    whether the candidate point is inside Y: the front faces of Y in
%%%    front of it count +1, the back faces in front of it -1, so a
%%%    closed convex Y gives 1 inside and 0 outside (negated for a
%%%    negative Y).  Where the count says inside all of pos and outside
%%%    all of neg, the depth of X is kept, the least of all candidates and
%%%    products (blend MIN in an R32F target).  That depth is then written
%%%    to the depth buffer of the target, and the primitives are drawn as
%%%    usual with depth func EQUAL: each pixel gets the colour and light
%%%    of the surface it shows.
%%%
%%%    Exact for convex primitives (cube, sphere, cylinder, and any
%%%    affine image of them); the camera inside a primitive is not handled.
%%%    GLSL 1.20 and GL 2.1 with framebuffer objects and float textures,
%%%    so it also runs in the legacy context of macOS.
%%% @end
%%% Created : 25 Dec 2026 by Tony Rogvall <tony@rogvall.se>

-module(glp_csg).

-export([init/0, free/1, render/4]).

-include("../include/gl.hrl").

%% GL resources: three small programs and a quad; the framebuffers are
%% made at the first render (and grow with the viewport)
init() ->
    Depth = program(surface_vs(), depth_fs()),
    Shade = program(surface_vs(), shade_fs()),
    Comp = program(quad_vs(), comp_fs()),
    Loc = fun(P, Name) -> glp:getUniformLocation(P, Name) end,
    [Quad] = glp:genBuffers(1),
    glp:bindBuffer(?GL_ARRAY_BUFFER, Quad),
    glp:bufferData(?GL_ARRAY_BUFFER,
                   glp:data(<< <<F:32/float-native>> ||
                                F <- [-1.0, -1.0, 1.0, -1.0, 1.0, 1.0, -1.0, 1.0] >>),
                   ?GL_STATIC_DRAW),
    glp:bindBuffer(?GL_ARRAY_BUFFER, 0),
    #{depth => Depth, shade => Shade, comp => Comp, quad => Quad, key => make_ref(),
      shade_cand => Loc(Shade, "cand"), shade_size => Loc(Shade, "size"),
      comp_color => Loc(Comp, "color"), comp_depth => Loc(Comp, "depth"),
      comp_origin => Loc(Comp, "origin"), comp_size => Loc(Comp, "size")}.

free(R = #{depth := D, shade := S, comp := C, quad := Q}) ->
    [glp:deleteProgram(P) || P <- [D, S, C]],
    glp:deleteBuffers([Q]),
    case erase({?MODULE, maps:get(key, R)}) of
        undefined -> ok;
        Fbo -> free_fbo(Fbo)
    end.

%% Products: [#{pos => [Id], neg => [Id]}]; Geo: #{Id => [{Draw, Matrix}]}
%% (glp_model's draws of the node's prims); Full: #{Id => Commands}, the
%% normal drawing of the node (material and all).  -> commands
render(_R, [], _Geo, _Full) -> [];
render(R = #{comp := CP, quad := Quad, comp_color := LC, comp_depth := LD,
              comp_origin := LO, comp_size := LS}, Products, Geo, Full) ->
    {VX, VY, VW, VH} = glp:getIntegerv(?GL_VIEWPORT),
    Prev = glp:getIntegerv(?GL_DRAW_FRAMEBUFFER_BINDING),
    F = #{acc := Acc, color := Color, depth := Depth, width := FW, height := FH} =
        fbo(R, VW, VH),
    [{pushAttrib, ?GL_ENABLE_BIT bor ?GL_COLOR_BUFFER_BIT bor ?GL_DEPTH_BUFFER_BIT
      bor ?GL_STENCIL_BUFFER_BIT bor ?GL_POLYGON_BIT bor ?GL_VIEWPORT_BIT},
     {viewport, 0, 0, VW, VH},
     {bindFramebuffer, ?GL_FRAMEBUFFER, Acc},
     {depthMask, ?GL_TRUE},
     {colorMask, ?GL_TRUE, ?GL_TRUE, ?GL_TRUE, ?GL_TRUE},
     {clearColor, 0.0, 0.0, 0.0, 0.0}, {clearDepth, 1.0},
     {clear, ?GL_COLOR_BUFFER_BIT bor ?GL_DEPTH_BUFFER_BIT},
     {disable, ?GL_BLEND},
     {enable, ?GL_CULL_FACE}, {enable, ?GL_DEPTH_TEST},
     [product(P, Geo, Full, R, F) || P <- Products],
     {useProgram, 0},
     %% the result into the target, tested against the rest of the scene
     {bindFramebuffer, ?GL_FRAMEBUFFER, Prev},
     popAttrib,
     {viewport, VX, VY, VW, VH},
     {pushAttrib, ?GL_ENABLE_BIT bor ?GL_DEPTH_BUFFER_BIT},
     {disable, ?GL_CULL_FACE}, {disable, ?GL_BLEND}, {disable, ?GL_STENCIL_TEST},
     {enable, ?GL_DEPTH_TEST}, {depthFunc, ?GL_LESS}, {depthMask, ?GL_TRUE},
     {useProgram, CP},
     {activeTexture, ?GL_TEXTURE1}, {bindTexture, ?GL_TEXTURE_2D, Color},
     {activeTexture, ?GL_TEXTURE2}, {bindTexture, ?GL_TEXTURE_2D, Depth},
     {activeTexture, ?GL_TEXTURE0},
     {uniform1i, LC, 1}, {uniform1i, LD, 2}, {uniform2f, LO, float(VX), float(VY)},
     {uniform2f, LS, float(FW), float(FH)},
     {bindBuffer, ?GL_ARRAY_BUFFER, Quad},
     {vertexPointer, 2, ?GL_FLOAT, 0, 0},
     {disableClientState, ?GL_NORMAL_ARRAY},
     {drawArrays, ?GL_TRIANGLE_FAN, 0, 4},
     {enableClientState, ?GL_NORMAL_ARRAY},
     {bindBuffer, ?GL_ARRAY_BUFFER, 0},
     {activeTexture, ?GL_TEXTURE1}, {bindTexture, ?GL_TEXTURE_2D, 0},
     {activeTexture, ?GL_TEXTURE2}, {bindTexture, ?GL_TEXTURE_2D, 0},
     {activeTexture, ?GL_TEXTURE0},
     {useProgram, 0},
     popAttrib].

%% one product: every primitive a candidate
product(#{pos := Pos, neg := Neg}, Geo, Full, R, F) ->
    All = [{I, pos} || I <- Pos] ++ [{I, neg} || I <- Neg],
    [candidate(X, All -- [X], Geo, Full, R, F) || X <- All].

%% In the scratch framebuffer the stencil finds where the candidate
%% surface of X is inside all of pos and outside all of neg, and that
%% surface's depth goes to the cand texture; then X is drawn, shaded,
%% into the accumulation framebuffer where (and only where) it is that
%% surface, nearest wins.  X is only ever compared with its own depth.
candidate({X, XS}, Others, Geo, Full,
          #{depth := DP, shade := SP, shade_cand := LC, shade_size := LS},
          #{scratch := Scratch, acc := Acc, cand := Cand, width := FW, height := FH}) ->
    NNeg = length([1 || {_, neg} <- Others]),
    NPos = length(Others) - NNeg,
    XFace = case XS of pos -> ?GL_BACK; neg -> ?GL_FRONT end,   %% the face culled
    [{bindFramebuffer, ?GL_FRAMEBUFFER, Scratch},
     {useProgram, DP},
     {enable, ?GL_STENCIL_TEST},
     {depthMask, ?GL_TRUE}, {stencilMask, 255},
     {clearStencil, NNeg},
     {clear, ?GL_DEPTH_BUFFER_BIT bor ?GL_STENCIL_BUFFER_BIT},
     {colorMask, ?GL_TRUE, ?GL_TRUE, ?GL_TRUE, ?GL_TRUE},
     {clearColor, 1.0, 1.0, 1.0, 1.0},
     {clear, ?GL_COLOR_BUFFER_BIT},
     %% the candidate surface, depth only
     {colorMask, ?GL_FALSE, ?GL_FALSE, ?GL_FALSE, ?GL_FALSE},
     {depthFunc, ?GL_LESS},
     {stencilFunc, ?GL_ALWAYS, 0, 255}, {stencilOp, ?GL_KEEP, ?GL_KEEP, ?GL_KEEP},
     {cullFace, XFace},
     geometry(X, Geo),
     %% the others count, where their faces are in front
     {depthMask, ?GL_FALSE},
     [begin
          {Up, Down} = case YS of
                           pos -> {?GL_INCR_WRAP, ?GL_DECR_WRAP};
                           neg -> {?GL_DECR_WRAP, ?GL_INCR_WRAP}
                       end,
          [{cullFace, ?GL_BACK}, {stencilOp, ?GL_KEEP, ?GL_KEEP, Up}, geometry(Y, Geo),
           {cullFace, ?GL_FRONT}, {stencilOp, ?GL_KEEP, ?GL_KEEP, Down}, geometry(Y, Geo)]
      end || {Y, YS} <- Others],
     %% where all agree: the depth of the surface
     {stencilFunc, ?GL_EQUAL, NNeg + NPos, 255},
     {stencilOp, ?GL_KEEP, ?GL_KEEP, ?GL_KEEP},
     {depthFunc, ?GL_EQUAL},
     {colorMask, ?GL_TRUE, ?GL_FALSE, ?GL_FALSE, ?GL_FALSE},
     {cullFace, XFace},
     geometry(X, Geo),
     {disable, ?GL_STENCIL_TEST},
     %% X shaded, there, into the accumulation
     {bindFramebuffer, ?GL_FRAMEBUFFER, Acc},
     {colorMask, ?GL_TRUE, ?GL_TRUE, ?GL_TRUE, ?GL_TRUE},
     {depthMask, ?GL_TRUE}, {depthFunc, ?GL_LESS},
     {useProgram, SP},
     {activeTexture, ?GL_TEXTURE1}, {bindTexture, ?GL_TEXTURE_2D, Cand},
     {activeTexture, ?GL_TEXTURE0},
     {uniform1i, LC, 1}, {uniform2f, LS, float(FW), float(FH)},
     {cullFace, XFace},
     maps:get(X, Full, []),
     {activeTexture, ?GL_TEXTURE1}, {bindTexture, ?GL_TEXTURE_2D, 0},
     {activeTexture, ?GL_TEXTURE0}].

%% the positions of a node's prims
geometry(Id, Geo) ->
    [[pushMatrix, {multMatrixf, MM},
      {bindBuffer, ?GL_ARRAY_BUFFER, Vbo},
      {vertexPointer, 3, ?GL_FLOAT, 0, 0},
      {normalPointer, ?GL_FLOAT, 0, NOff},
      primitive(D),
      {bindBuffer, ?GL_ARRAY_BUFFER, 0},
      popMatrix]
     || {D = #{vbo := Vbo, noff := NOff}, MM} <- maps:get(Id, Geo, [])].

primitive(#{ebo := none, count := N}) ->
    {drawArrays, ?GL_TRIANGLES, 0, N};
primitive(#{ebo := Ebo, itype := Type, count := N}) ->
    [{bindBuffer, ?GL_ELEMENT_ARRAY_BUFFER, Ebo},
     {drawElements, ?GL_TRIANGLES, N, Type, 0},
     {bindBuffer, ?GL_ELEMENT_ARRAY_BUFFER, 0}].

%% ---------------------------------------------------------------------
%% framebuffers: scratch (cand RGBA32F, R used, as R32F is GL 3 or
%% ARB_texture_rg; depth + stencil) and accumulation
%% (colour RGBA8, depth texture), the same size
%% ---------------------------------------------------------------------

fbo(#{key := Key}, W, H) ->
    case get({?MODULE, Key}) of
        F = #{width := FW, height := FH} when FW >= W, FH >= H -> F;
        Old ->
            case Old of undefined -> ok; _ -> free_fbo(Old) end,
            F = new_fbo(max(W, 16), max(H, 16)),
            put({?MODULE, Key}, F),
            F
    end.

new_fbo(W, H) ->
    [Scratch, Acc] = glp:genFramebuffers(2),
    [Cand, Color, Depth] = glp:genTextures(3),
    [DS] = glp:genRenderbuffers(1),
    Tex = fun(T, IFmt, Fmt, Type) ->
                  [{bindTexture, ?GL_TEXTURE_2D, T},
                   {texImage2D, ?GL_TEXTURE_2D, 0, IFmt, W, H, 0, Fmt, Type, null},
                   {texParameteri, ?GL_TEXTURE_2D, ?GL_TEXTURE_MIN_FILTER, ?GL_NEAREST},
                   {texParameteri, ?GL_TEXTURE_2D, ?GL_TEXTURE_MAG_FILTER, ?GL_NEAREST}]
          end,
    glp:exec([Tex(Cand, ?GL_RGBA32F, ?GL_RGBA, ?GL_FLOAT),
              Tex(Color, ?GL_RGBA8, ?GL_RGBA, ?GL_UNSIGNED_BYTE),
              Tex(Depth, ?GL_DEPTH_COMPONENT24, ?GL_DEPTH_COMPONENT, ?GL_UNSIGNED_INT),
              {bindTexture, ?GL_TEXTURE_2D, 0},
              {bindRenderbuffer, ?GL_RENDERBUFFER, DS},
              {renderbufferStorage, ?GL_RENDERBUFFER, ?GL_DEPTH24_STENCIL8, W, H},
              {bindRenderbuffer, ?GL_RENDERBUFFER, 0}]),
    Prev = glp:getIntegerv(?GL_DRAW_FRAMEBUFFER_BINDING),
    glp:exec([{bindFramebuffer, ?GL_FRAMEBUFFER, Scratch},
              {framebufferTexture2D, ?GL_FRAMEBUFFER, ?GL_COLOR_ATTACHMENT0,
               ?GL_TEXTURE_2D, Cand, 0},
              %% packed depth stencil, attached twice (GL 2.1 + FBO has no
              %% DEPTH_STENCIL_ATTACHMENT)
              {framebufferRenderbuffer, ?GL_FRAMEBUFFER, ?GL_DEPTH_ATTACHMENT,
               ?GL_RENDERBUFFER, DS},
              {framebufferRenderbuffer, ?GL_FRAMEBUFFER, ?GL_STENCIL_ATTACHMENT,
               ?GL_RENDERBUFFER, DS}]),
    S1 = glp:checkFramebufferStatus(?GL_FRAMEBUFFER),
    glp:exec([{bindFramebuffer, ?GL_FRAMEBUFFER, Acc},
              {framebufferTexture2D, ?GL_FRAMEBUFFER, ?GL_COLOR_ATTACHMENT0,
               ?GL_TEXTURE_2D, Color, 0},
              {framebufferTexture2D, ?GL_FRAMEBUFFER, ?GL_DEPTH_ATTACHMENT,
               ?GL_TEXTURE_2D, Depth, 0}]),
    S2 = glp:checkFramebufferStatus(?GL_FRAMEBUFFER),
    glp:bindFramebuffer(?GL_FRAMEBUFFER, Prev),
    F = #{scratch => Scratch, acc => Acc, cand => Cand, color => Color, depth => Depth,
          ds => DS, width => W, height => H},
    case {S1, S2} of
        {?GL_FRAMEBUFFER_COMPLETE, ?GL_FRAMEBUFFER_COMPLETE} -> F;
        _ -> free_fbo(F), error({csg_framebuffer_incomplete, S1, S2})
    end.

free_fbo(#{scratch := S, acc := A, cand := C, color := Co, depth := D, ds := DS}) ->
    glp:exec([{deleteFramebuffers, [S, A]}, {deleteTextures, [C, Co, D]},
              {deleteRenderbuffers, [DS]}]).

%% ---------------------------------------------------------------------
%% shaders: the scratch and the shading draws have the same vertex
%% shader, with an invariant position, so X gets the same depth in both
%% ---------------------------------------------------------------------

surface_vs() -> "
#version 120
invariant gl_Position;
varying vec3 n;
varying vec3 v;
void main() {
    n = gl_NormalMatrix * gl_Normal;
    v = vec3(gl_ModelViewMatrix * gl_Vertex);
    gl_Position = gl_ModelViewProjectionMatrix * gl_Vertex;
}
".

depth_fs() -> "
#version 120
void main() { gl_FragColor = vec4(gl_FragCoord.z); }
".

%% X where it is the product's surface, with the light of the fixed
%% function state (lights 0 and 1, the material, two sided: a cut face
%% is the back of what cut it).  size: of the framebuffer textures, a
%% pixel centre (gl_FragCoord) over it is that texel exactly (NEAREST)
shade_fs() -> "
#version 120
uniform sampler2D cand;
uniform vec2 size;
varying vec3 n;
varying vec3 v;
void main() {
    float d = texture2D(cand, gl_FragCoord.xy / size).r;
    if (d >= 1.0 || abs(gl_FragCoord.z - d) > 1.0e-6) discard;
    vec3 N = normalize(gl_FrontFacing ? n : -n);
    vec3 E = normalize(-v);
    vec4 c = gl_FrontMaterial.emission + gl_LightModel.ambient * gl_FrontMaterial.ambient;
    for (int i = 0; i < 2; i++) {
        vec3 L = normalize(gl_LightSource[i].position.w == 0.0 ?
                           gl_LightSource[i].position.xyz :
                           gl_LightSource[i].position.xyz - v);
        float nl = max(dot(N, L), 0.0);
        c += gl_LightSource[i].ambient * gl_FrontMaterial.ambient;
        c += nl * gl_LightSource[i].diffuse * gl_FrontMaterial.diffuse;
        if (nl > 0.0) {
            float s = pow(max(dot(N, normalize(L + E)), 0.0), gl_FrontMaterial.shininess);
            c += s * gl_LightSource[i].specular * gl_FrontMaterial.specular;
        }
    }
    gl_FragColor = vec4(c.rgb, 1.0);
}
".

quad_vs() -> "
#version 120
void main() { gl_Position = vec4(gl_Vertex.xy, 0.0, 1.0); }
".

%% the accumulation into the target: its colour at its depth
comp_fs() -> "
#version 120
uniform sampler2D color;
uniform sampler2D depth;
uniform vec2 origin;
uniform vec2 size;
void main() {
    vec2 p = (gl_FragCoord.xy - origin) / size;
    float d = texture2D(depth, p).r;
    if (d >= 1.0) discard;
    gl_FragColor = texture2D(color, p);
    gl_FragDepth = d;
}
".

program(VS, FS) ->
    P = glp:createProgram(),
    Ss = [begin
              S = glp:createShader(Type),
              glp:shaderSource(S, [Src]),
              glp:compileShader(S),
              case glp:getShaderiv(S, ?GL_COMPILE_STATUS) of
                  1 -> ok;
                  _ -> error({shader, Type, glp:getShaderInfoLog(S, 8192)})
              end,
              glp:attachShader(P, S),
              S
          end || {Type, Src} <- [{?GL_VERTEX_SHADER, VS}, {?GL_FRAGMENT_SHADER, FS}]],
    glp:linkProgram(P),
    case glp:getProgramiv(P, ?GL_LINK_STATUS) of
        1 -> ok;
        _ -> error({link, glp:getProgramInfoLog(P, 8192)})
    end,
    [glp:deleteShader(S) || S <- Ss],
    P.
