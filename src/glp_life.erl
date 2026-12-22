%%% @doc Life, from 2D to 3D: a word drawn with a TrueType font (epx) is
%%% the seed of Conway's Life on a plane; zoomed in you see the cells
%%% work.  Then the camera tilts, the plane turns out to be one layer of
%%% a volume, and a 3D rule takes over from what the 2D one left.
%%%
%%%   glp_life:start()                       % or erl -s glp_life main
%%%   glp_life:start(#{text => "LIFE", rule => 2})
%%%
%%% The simulation runs on the GPU (compute shaders on an r8ui 3D texture,
%%% a cell holds its age, 0 is dead); every frame the live cells with an
%%% open face are packed into a buffer and drawn as instanced cubes with
%%% drawArraysIndirect, so nothing comes back to Erlang.
%%%
%%% Keys: space pause   n next phase   r restart   a auto camera on/off
%%%       + / - speed   1..9 3D rule   q / Esc quit
%%%       g  gliders of rule 4555 (12, flying out from the middle)
%%%       G  gliders of rule 5766
%%% Mouse: left drag orbit, right drag pan, wheel zoom (auto camera off)
%%%
%%% Opts: text, font (name), width, height, depth (cells), rule (index),
%%%       rate3 (3D steps per second), thick (layers of the plane when 3D
%%%       starts), seconds (quit after),
%%%       extrude (layers: when 3D starts, the letters are stretched to a
%%%       slab this thick, 0 = no), porosity (the part of the slab alive),
%%%       from (seed: the letters as drawn | plane: the 2D Life now),
%%%       gliders (4555 | 5766: start with the gliders, not the word)
%%%
%%%   glp_life:start(#{gliders => 4555})
-module(glp_life).
-export([start/0, start/1, main/0, main/1]).
-export([snap/1, rules/0]).
%% for experiments (see snap/1)
-export([init_gl/1, restart/1, step/1, start3/1, draw/1, tilt_cam/1, stats/1,
         gliders/2, glider/1]).

-include("../include/gl.hrl").

%%-define(W, 1100).
%%-define(H, 600).
-define(W, 1600).
-define(H, 900).

-define(FOV, 45.0).
-define(CAP, (4 * 1024 * 1024)).        %% cubes drawn at most

%% 3D rules: {Name, Survive, Birth}, neighbour counts of 26
rules() ->
    #{ 1 => {"bays4555", [4, 5], [5]},
       "bays4555" => 1,
       2 => {"bays5766", [5, 6, 7], [6]},
       "bays5766" => 2,
       3 => {"445 crystal",[4], [4]},
       "445 crystal" => 3,
       4 => {"clouds",lists:seq(13, 26), [13, 14, 17, 18, 19]},
       "clouds" => 4,
       5 => {"amoeba", lists:seq(9, 26), [5, 6, 7, 12, 13, 15]},
       "amoeba" => 5,
       6 => {"pyroclastic",[4, 5, 6, 7], [6, 7, 8]},
       "pyroclastic" => 6,
       7 => {"builder", [2, 6, 9], [4, 6, 8, 9]},
       "builder" =>  7,
       8 => {"spiky",[9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20], 
	     [5, 6, 7, 8]},
       "spiky" => 8,
       9 => {"slow decay",[1, 4, 8, 11] ++ lists:seq(13, 26), [13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26]},
       "slow decay" => 9
     }.

main() -> main([]).
main(Args) ->
    Opts = case Args of
               [Text | _] -> #{text => atom_or_list(Text)};
               [] -> #{}
           end,
    start(Opts),
    halt().

atom_or_list(A) when is_atom(A) -> atom_to_list(A);
atom_or_list(L) -> L.

start() -> start(#{}).

start(Opts0) ->
    Opts = maps:merge(#{text => "LIFE", font => "Arial", width => 512, height => 192,
                        depth => 64, rule => "spiky", rate3 => 6.0, thick => 2,
                        extrude => 0, porosity => 0.25, from => seed},
                      Opts0),
    epx:start(),
    Win = epx:window_create(40, 40, ?W, ?H,
                            [key_press, key_release, button_press, button_release, motion,
                             left, middle, right, wheel, resize]),
    epx:window_attach(Win),
    epx:window_adjust(Win, [{name, "glp life"}, {background, none}]),
    wait_xid(Win, 100),
    {ok, Ctx} = glp:create_context(#{window => Win, swap_interval => 1}),
    glp:make_current(Ctx),
    S0 = init_gl(Opts),
    S1 = restart(S0#{ctx => Ctx, win => Win, w => ?W, h => ?H}),
    S = case maps:get(gliders, Opts, false) of
            false -> S1;
            Kind -> gliders(Kind, S1)
        end,
    setup_view(?W, ?H),
    try loop(S, now_ms())
    after
        glp:release_current(),
        glp:close(Ctx),
        receive {glp_event, _, destroyed} -> ok after 2000 -> ok end,
        epx:window_detach(Win)
    end.

wait_xid(_Win, 0) -> error(no_window);
wait_xid(Win, N) ->
    case epx:window_info(Win, window) of
        <<0:64>> -> timer:sleep(20), wait_xid(Win, N - 1);
        Bin when is_binary(Bin) -> Bin;
        _ -> timer:sleep(20), wait_xid(Win, N - 1)
    end.

now_ms() -> erlang:monotonic_time(millisecond).

%% ---------------------------------------------------------------------
%% the seed: the text in a font as large as fits, alive where it is drawn
%% ---------------------------------------------------------------------

seed(#{text := Text, font := FontName, width := W, height := H}) ->
    Size = font_size(FontName, Text, W, H, H),
    {ok, Font} = epx_font:match([{name, FontName}, {weight, bold}, {size, Size}]),
    epx_gc:set_font(Font),
    {TW, TH} = epx_font:dimension(Font, Text),
    Asc = epx:font_info(Font, ascent),
    P = epx:pixmap_create(W, H, argb),
    epx:pixmap_fill(P, {255, 0, 0, 0}),
    epx_gc:set_foreground_color({0, 255, 255, 255}),   %% alpha is inverted for glyphs
    epx:draw_utf8(P, (W - TW) div 2, (H - TH) div 2 + Asc, Text),
    Bin = epx:pixmap_get_pixels(P, 0, 0, W, H),
    << <<(case G > 127 of true -> 1; false -> 0 end)>> || <<_A, _R, G, _B>> <= Bin >>.

%% the largest size (points) whose text fits in 92% of W x H
font_size(Name, Text, W, H, Try) when Try > 8 ->
    {ok, Font} = epx_font:match([{name, Name}, {weight, bold}, {size, Try}]),
    {TW, TH} = epx_font:dimension(Font, Text),
    case TW =< W * 0.92 andalso TH =< H * 0.92 of
        true -> Try;
        false -> font_size(Name, Text, W, H, round(Try * 0.9))
    end;
font_size(_, _, _, _, Try) -> Try.

%% ---------------------------------------------------------------------
%% GL objects
%% ---------------------------------------------------------------------

init_gl(Opts = #{width := W, height := H, depth := D}) ->
    Progs = #{step2 => program([{?GL_COMPUTE_SHADER, step2_src()}]),
              step3 => program([{?GL_COMPUTE_SHADER, step3_src()}]),
              extrude => program([{?GL_COMPUTE_SHADER, extrude_src()}]),
              compact => program([{?GL_COMPUTE_SHADER, compact_src()}]),
              finish => program([{?GL_COMPUTE_SHADER, finish_src()}]),
              draw => program([{?GL_VERTEX_SHADER, draw_vs()},
                               {?GL_FRAGMENT_SHADER, draw_fs()}])},
    [A, B] = glp:genTextures(2),
    [volume(T, W, H, D) || T <- [A, B]],
    [Pos, Cmd] = glp:genBuffers(2),
    glp:bindBuffer(?GL_SHADER_STORAGE_BUFFER, Pos),
    glp:bufferData(?GL_SHADER_STORAGE_BUFFER, glp:data(binary:copy(<<0:32>>, ?CAP)),
                   ?GL_DYNAMIC_COPY),
    glp:bindBuffer(?GL_SHADER_STORAGE_BUFFER, Cmd),
    glp:bufferData(?GL_SHADER_STORAGE_BUFFER, cmd_reset(), ?GL_DYNAMIC_COPY),
    glp:bindBuffer(?GL_SHADER_STORAGE_BUFFER, 0),
    [Vao] = glp:genVertexArrays(1),
    Seed = seed(Opts),
    [SeedTex] = glp:genTextures(1),
    glp:exec([{bindTexture, ?GL_TEXTURE_2D, SeedTex},
              {pixelStorei, ?GL_UNPACK_ALIGNMENT, 1},
              {texImage2D, ?GL_TEXTURE_2D, 0, ?GL_R8UI, W, H, 0,
               ?GL_RED_INTEGER, ?GL_UNSIGNED_BYTE, Seed},
              {bindTexture, ?GL_TEXTURE_2D, 0}]),
    S = Opts#{progs => Progs, tex => {A, B}, pos => Pos, cmd => Cmd, vao => Vao,
              seed => Seed, seed_tex => SeedTex, zm => D div 2},
    S#{close => close_cam_(S)}.

volume(T, W, H, D) ->
    glp:exec([{bindTexture, ?GL_TEXTURE_3D, T},
              {texParameteri, ?GL_TEXTURE_3D, ?GL_TEXTURE_MIN_FILTER, ?GL_NEAREST},
              {texParameteri, ?GL_TEXTURE_3D, ?GL_TEXTURE_MAG_FILTER, ?GL_NEAREST},
              {texImage3D, ?GL_TEXTURE_3D, 0, ?GL_R8UI, W, H, D, 0,
               ?GL_RED_INTEGER, ?GL_UNSIGNED_BYTE, null},
              {bindTexture, ?GL_TEXTURE_3D, 0}]).

%% count, instanceCount, first, baseInstance (drawArraysIndirect), then
%% the counters: cells found, cells alive
cmd_reset() -> cmd_reset(36).
cmd_reset(Count) -> <<Count:32/native, 0:32, 0:32, 0:32, 0:32, 0:32>>.

%% many cells: points (one vertex) instead of cubes (36)
-define(POINTS_FROM, 250000).
points(#{stats := {Cells, _}}) -> Cells > ?POINTS_FROM;
points(_) -> false.

program(Shaders) ->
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
          end || {Type, Src} <- Shaders],
    glp:linkProgram(P),
    case glp:getProgramiv(P, ?GL_LINK_STATUS) of
        1 -> ok;
        _ -> error({link, glp:getProgramInfoLog(P, 8192)})
    end,
    [glp:deleteShader(S) || S <- Ss],
    P.

%% ---------------------------------------------------------------------
%% shaders
%% ---------------------------------------------------------------------

%% 2D Life (B3/S23) on the layer zm; the other layers stay as they are
step2_src() -> "
#version 430
layout(local_size_x = 16, local_size_y = 16) in;
layout(r8ui, binding = 0) uniform readonly uimage3D src;
layout(r8ui, binding = 1) uniform writeonly uimage3D dst;
layout(location = 0) uniform int zm;
void main() {
    ivec3 p = ivec3(gl_GlobalInvocationID.xy, zm);
    ivec3 sz = imageSize(src);
    if (p.x >= sz.x || p.y >= sz.y) return;
    uint self = imageLoad(src, p).r;
    int n = 0;
    for (int dy = -1; dy <= 1; dy++)
        for (int dx = -1; dx <= 1; dx++)
            if (dx != 0 || dy != 0)
                n += imageLoad(src, p + ivec3(dx, dy, 0)).r != 0u ? 1 : 0;
    bool alive = n == 3 || (self != 0u && n == 2);
    imageStore(dst, p, uvec4(alive ? min(self + 1u, 255u) : 0u));
}
".

%% 3D Life: Survive and Birth are bit masks of the 26-neighbour count.
%% A work group reads its 8x8x4 block and a border of one into shared
%% memory first (1.6 image reads a cell instead of 27)
step3_src() -> "
#version 430
layout(local_size_x = 8, local_size_y = 8, local_size_z = 4) in;
layout(r8ui, binding = 0) uniform readonly uimage3D src;
layout(r8ui, binding = 1) uniform writeonly uimage3D dst;
layout(location = 0) uniform uint survive;
layout(location = 1) uniform uint birth;
shared uint tile[6][10][10];
void main() {
    ivec3 base = ivec3(gl_WorkGroupID) * ivec3(8, 8, 4) - 1;
    for (uint i = gl_LocalInvocationIndex; i < 600u; i += 256u) {
        ivec3 q = base + ivec3(i % 10u, (i / 10u) % 10u, i / 100u);
        tile[q.z - base.z][q.y - base.y][q.x - base.x] = imageLoad(src, q).r != 0u ? 1u : 0u;
    }
    barrier();
    ivec3 p = ivec3(gl_GlobalInvocationID);
    if (any(greaterThanEqual(p, imageSize(src)))) return;
    ivec3 l = ivec3(gl_LocalInvocationID) + 1;
    uint n = 0u;
    for (int dz = -1; dz <= 1; dz++)
        for (int dy = -1; dy <= 1; dy++)
            for (int dx = -1; dx <= 1; dx++)
                n += tile[l.z + dz][l.y + dy][l.x + dx];
    uint self = imageLoad(src, p).r;
    if (self != 0u) n -= 1u;
    uint mask = self != 0u ? survive : birth;
    bool alive = ((mask >> n) & 1u) != 0u;
    imageStore(dst, p, uvec4(alive ? min(self + 1u, 255u) : 0u));
}
".

%% a porous slab around the plane: in layers zm - T/2 .. zm + T/2 a cell
%% is alive where the letters (or the plane) are, with probability
%% porosity (a hash of the cell and a salt); the plane itself is kept
extrude_src() -> "
#version 430
layout(local_size_x = 8, local_size_y = 8, local_size_z = 4) in;
layout(r8ui, binding = 0) uniform uimage3D vol;
layout(r8ui, binding = 2) uniform readonly uimage2D seed;
layout(location = 0) uniform int zm;
layout(location = 1) uniform int z0;
layout(location = 2) uniform float porosity;
layout(location = 3) uniform uint salt;
layout(location = 4) uniform int from_plane;
uint hash(uint v) {
    v = v * 747796405u + 2891336453u;
    uint w = ((v >> ((v >> 28u) + 4u)) ^ v) * 277803737u;
    return (w >> 22u) ^ w;
}
void main() {
    ivec3 p = ivec3(gl_GlobalInvocationID) + ivec3(0, 0, z0);
    ivec3 sz = imageSize(vol);
    if (any(greaterThanEqual(p, sz)) || p.z == zm) return;
    bool in_mask = from_plane == 1 ? imageLoad(vol, ivec3(p.xy, zm)).r != 0u
                                   : imageLoad(seed, p.xy).r != 0u;
    if (!in_mask) return;
    uint h = hash(uint(p.x) ^ hash(uint(p.y) ^ hash(uint(p.z) ^ salt)));
    if (float(h) / 4294967295.0 < porosity) imageStore(vol, p, uvec4(1u));
}
".

%% the live cells with an open face (the others cannot be seen), packed
%% x | y << 11 | z << 21.  Counted in the work group first: one global
%% atomic a group, not one a cell
compact_src() -> "
#version 430
layout(local_size_x = 8, local_size_y = 8, local_size_z = 4) in;
layout(r8ui, binding = 0) uniform readonly uimage3D vol;
layout(std430, binding = 1) buffer Cmd { uint count, inst, first, base, nfound, nalive; };
layout(std430, binding = 2) writeonly buffer Pos { uint pos[]; };
layout(location = 0) uniform uint cap;
layout(location = 1) uniform int z0;
shared uint gfound, galive, gbase;
void main() {
    if (gl_LocalInvocationIndex == 0u) { gfound = 0u; galive = 0u; }
    barrier();
    ivec3 p = ivec3(gl_GlobalInvocationID) + ivec3(0, 0, z0);
    bool live = all(lessThan(p, imageSize(vol))) && imageLoad(vol, p).r != 0u;
    bool open = live && (
        imageLoad(vol, p + ivec3(1, 0, 0)).r == 0u || imageLoad(vol, p - ivec3(1, 0, 0)).r == 0u ||
        imageLoad(vol, p + ivec3(0, 1, 0)).r == 0u || imageLoad(vol, p - ivec3(0, 1, 0)).r == 0u ||
        imageLoad(vol, p + ivec3(0, 0, 1)).r == 0u || imageLoad(vol, p - ivec3(0, 0, 1)).r == 0u);
    uint li = 0u;
    if (live) atomicAdd(galive, 1u);
    if (open) li = atomicAdd(gfound, 1u);
    barrier();
    if (gl_LocalInvocationIndex == 0u) {
        gbase = gfound > 0u ? atomicAdd(nfound, gfound) : 0u;
        if (galive > 0u) atomicAdd(nalive, galive);
    }
    barrier();
    if (open && gbase + li < cap) pos[gbase + li] = uint(p.x) | (uint(p.y) << 11) | (uint(p.z) << 21);
}
".

finish_src() -> "
#version 430
layout(local_size_x = 1) in;
layout(std430, binding = 1) buffer Cmd { uint count, inst, first, base, nfound, nalive; };
layout(location = 0) uniform uint cap;
void main() { inst = min(nfound, cap); }
".

draw_vs() -> "
#version 430
layout(std430, binding = 2) readonly buffer Pos { uint pos[]; };
layout(binding = 0) uniform usampler3D vol;
layout(location = 0) uniform mat4 mvp;
layout(location = 1) uniform vec3 origin;   // world position of cell 0,0,zm
layout(location = 2) uniform float gap;     // 0 (solid) .. 0.2 (cells apart)
layout(location = 3) uniform int zm;
layout(location = 4) uniform float zspan;   // layers from the plane to full colour
layout(location = 5) uniform int points;    // 1: a cell is a point, not a cube
layout(location = 6) uniform float focal;   // pixels per unit at distance 1
const int idx[36] = int[36](1,3,7, 1,7,5,  0,4,6, 0,6,2,  2,6,7, 2,7,3,
                            0,1,5, 0,5,4,  4,5,7, 4,7,6,  0,2,3, 0,3,1);
const vec3 nrm[6] = vec3[6](vec3(1,0,0), vec3(-1,0,0), vec3(0,-1,0),
                            vec3(0,1,0), vec3(0,0,1), vec3(0,0,-1));
out vec3 col;
void main() {
    uint c = pos[gl_InstanceID];
    ivec3 cell = ivec3(c & 2047u, (c >> 11) & 1023u, c >> 21);
    int k = idx[points == 1 ? 0 : gl_VertexID];
    vec3 corner = points == 1 ? vec3(0.5) : vec3(k & 1, (k >> 1) & 1, (k >> 2) & 1);
    corner = mix(vec3(0.5), corner, 1.0 - gap);
    // x right, y up (rows go down), z towards the viewer
    vec3 w = origin + vec3(cell.x + corner.x, -(cell.y + corner.y), cell.z + corner.z);
    gl_Position = mvp * vec4(w, 1.0);
    gl_PointSize = max(1.0, (1.0 - gap) * 1.15 * focal / gl_Position.w);
    uint age = texelFetch(vol, cell, 0).r;
    // height from the plane: yellow on it, red in front, blue behind
    float h = clamp(float(cell.z - zm) / zspan, -1.0, 1.0);
    vec3 plane = vec3(1.0, 0.9, 0.35);
    vec3 base = h >= 0.0 ? mix(plane, vec3(1.0, 0.3, 0.25), h) : mix(plane, vec3(0.25, 0.5, 1.0), -h);
    // new cells bright, old ones darker
    base *= 1.0 - 0.45 * clamp(float(age - 1u) / 40.0, 0.0, 1.0);
    vec3 n = nrm[gl_VertexID / 6];
    float l = points == 1 ? 0.85 : 0.35 + 0.65 * max(dot(n, normalize(vec3(0.4, 0.7, 0.6))), 0.0);
    col = base * l;
}
".

draw_fs() -> "
#version 430
in vec3 col;
out vec4 frag;
layout(location = 5) uniform int points;
void main() {
    if (points == 1) {   // a little bevel, so that points look like blocks
        vec2 d = abs(gl_PointCoord - 0.5);
        frag = vec4(col * (1.0 - 0.45 * smoothstep(0.25, 0.5, max(d.x, d.y))), 1.0);
    } else
        frag = vec4(col, 1.0);
}
".

%% ---------------------------------------------------------------------
%% state and timeline
%% ---------------------------------------------------------------------

%% phases: intro (the word, still), zoom_in (to a letter, 2D Life starts),
%% close (the cells at work), zoom_out (the word again, coming apart),
%% tilt (the camera turns, 3D Life starts), life3 (3D, orbiting)
restart(S = #{tex := {A, B}, seed := Seed, width := W, height := H, zm := Zm}) ->
    [glp:clearTexImage(T, 0, ?GL_RED_INTEGER, ?GL_UNSIGNED_BYTE, <<0>>) || T <- [A, B]],
    glp:bindTexture(?GL_TEXTURE_3D, A),
    glp:pixelStorei(?GL_UNPACK_ALIGNMENT, 1),
    glp:texSubImage3D(?GL_TEXTURE_3D, 0, 0, 0, Zm, W, H, 1, ?GL_RED_INTEGER,
                      ?GL_UNSIGNED_BYTE, Seed),
    glp:bindTexture(?GL_TEXTURE_3D, 0),
    S#{cur => A, nxt => B, phase => intro, dim => 2, pt => 0.0, t => 0.0, acc => 0.0,
       gen => 0, paused => false, auto => true, speed => 1.0, drag => none,
       cam => word_cam(S), z0 => Zm, z1 => Zm + 1, fps => {now_ms(), 0, 0.0},
       stats => {0, 0}}.

close_cam(#{close := C}) -> C.

%% the top of the first letter from close by
close_cam_(#{seed := Seed, width := W, height := H}) ->
    Cols = [X || X <- lists:seq(0, W - 1), column_alive(Seed, W, H, X)],
    X0 = case Cols of [] -> W div 2; _ -> hd(Cols) end,
    Rows = [Y || Y <- lists:seq(0, H - 1), binary:at(Seed, Y * W + X0 + 2) =:= 1],
    Y0 = case Rows of [] -> H div 2; _ -> hd(Rows) end,
    #{target => {X0 + 6 - W / 2, H / 2 - Y0 - 6, 0.0}, dist => 45.0, azim => 0.0, elev => 0.0}.

column_alive(Seed, W, H, X) ->
    lists:any(fun(Y) -> binary:at(Seed, Y * W + X) =:= 1 end, lists:seq(0, H - 1, 2)).

%% the whole word, face on
word_cam(#{width := W}) ->
    Aspect = ?W / ?H,
    Dist = W * 1.08 / Aspect / (2 * math:tan(?FOV * math:pi() / 360)),
    #{target => {0.0, 0.0, 0.0}, dist => Dist, azim => 0.0, elev => 0.0}.

tilt_cam(S = #{depth := D}) ->
    C = word_cam(S),
    C#{target => {0.0, 0.0, D * 0.12}, dist => maps:get(dist, C) * 1.05,
       azim => -32.0, elev => 30.0}.

phase_time(intro) -> 2.5;
phase_time(zoom_in) -> 3.5;
phase_time(close) -> 5.0;
phase_time(zoom_out) -> 4.0;
phase_time(tilt) -> 5.0;
phase_time(life3) -> infinity;
phase_time(zoo) -> infinity.

next_phase(intro) -> zoom_in;
next_phase(zoom_in) -> close;
next_phase(close) -> zoom_out;
next_phase(zoom_out) -> tilt;
next_phase(tilt) -> life3;
next_phase(life3) -> life3;
next_phase(zoo) -> zoo.

%% steps per second: slow while the cells are seen, the word must still
%% be there (about 30 generations) when 3D takes over
rate(intro, _) -> 0.0;
rate(zoom_in, #{pt := PT}) when PT < 1.5 -> 0.0;
rate(zoom_in, _) -> 2.0;
rate(close, _) -> 3.0;
rate(zoom_out, _) -> 4.0;
rate(zoo, _) -> 6.0;
rate(_, S) -> maps:get(rate3, S).

advance(S = #{paused := true}, _Dt) -> S;
advance(S = #{phase := zoo, gen := G, zoo := {Kind, Last}}, Dt) when G >= Last ->
    advance(gliders(Kind, S), Dt);
advance(S = #{phase := Ph, pt := PT, t := T}, Dt) ->
    S1 = S#{pt => PT + Dt, t => T + Dt},
    S2 = case phase_time(Ph) of
             infinity -> S1;
             Len when PT + Dt >= Len -> enter(next_phase(Ph), S1);
             _ -> S1
         end,
    simulate(camera(S2, Dt), Dt).

enter(Ph, S) ->
    io:format("phase ~p~n", [Ph]),
    S1 = S#{phase => Ph, pt => 0.0, acc => 0.0},
    case Ph of
        tilt -> start3(S1);
        life3 -> start3(S1);
        _ -> S1
    end.

%% 3D from here (dim 3): the plane is copied to the layers next to it (a single
%% layer is too thin for most 3D rules), and all of the volume is
%% simulated
start3(S = #{dim := 3}) -> S;
start3(S = #{extrude := T}) when T > 1 -> extrude(S);
start3(S = #{depth := D, cur := A, zm := Zm, width := W, height := H}) ->
    Thick = maps:get(thick, S, 2),
    [glp:copyImageSubData(A, ?GL_TEXTURE_3D, 0, 0, 0, Zm,
                          A, ?GL_TEXTURE_3D, 0, 0, 0, Zm + Dz, W, H, 1)
     || Dz <- lists:seq(1, Thick - 1)],
    S#{z0 => 0, z1 => D, dim => 3}.

extrude(S = #{progs := #{extrude := P}, cur := A, seed_tex := Seed, extrude := T,
              porosity := Por, from := From, depth := D, zm := Zm, width := W, height := H}) ->
    Z0 = max(0, Zm - T div 2),
    Z1 = min(D, Z0 + T),
    io:format("extrude ~w layers, ~w% alive, from the ~p~n", [Z1 - Z0, round(Por * 100), From]),
    glp:exec([{useProgram, P},
              {bindImageTexture, 0, A, 0, ?GL_TRUE, 0, ?GL_READ_WRITE, ?GL_R8UI},
              {bindImageTexture, 2, Seed, 0, ?GL_FALSE, 0, ?GL_READ_ONLY, ?GL_R8UI},
              {uniform1i, 0, Zm}, {uniform1i, 1, Z0}, {uniform1f, 2, float(Por)},
              {uniform1ui, 3, erlang:unique_integer([positive]) band 16#ffffffff},
              {uniform1i, 4, case From of plane -> 1; seed -> 0 end},
              {dispatchCompute, ceil_div(W, 8), ceil_div(H, 8), ceil_div(Z1 - Z0, 4)},
              {memoryBarrier, ?GL_SHADER_IMAGE_ACCESS_BARRIER_BIT bor ?GL_TEXTURE_FETCH_BARRIER_BIT},
              {useProgram, 0}]),
    S#{z0 => 0, z1 => D, dim => 3}.

%% ---------------------------------------------------------------------
%% gliders (found by a search of random soups, see test/life3)
%% ---------------------------------------------------------------------

%% {Rule, Cells, Move per Period, Period}, cells as {X, Y, Z} in the
%% volume (Y is the row, down)
glider(4555) ->
    {"bays4555", [{1,0,0},{2,0,0},{0,1,0},{0,2,0},{1,3,0},{2,3,0},
                  {1,1,1},{2,1,1},{1,2,1},{2,2,1}], {-1,0,1}, 4};
%% the 2D Life glider, two layers thick
glider(5766) ->
    {"bays5766", [{X,Y,Z} || Z <- [0, 1], {X,Y} <- [{1,0},{2,1},{0,2},{1,2},{2,2}]],
     {1,1,0}, 4}.

%% the volume emptied, and a glider in each of the 12 directions it can
%% go (it turned and mirrored), all from the middle out
gliders(Kind, S = #{tex := {A, B}, width := W, height := H, depth := D}) ->
    {Rule, Cells, Move, Period} = glider(Kind),
    Ways = maps:values(maps:from_list(
                         [{orient(Move, P, Sg), {P, Sg}} || P <- perms(), Sg <- signs()])),
    {CX, CY, CZ} = {W div 2, H div 2, D div 2},
    R = 9,
    Put = lists:append(
            [begin
                 {DX, DY, DZ} = orient(Move, P, Sg),
                 Cs = normalise([orient(C, P, Sg) || C <- Cells]),
                 {MX, MY, MZ} = lists:foldl(fun({X, Y, Z}, {AX, AY, AZ}) ->
                                                    {max(X, AX), max(Y, AY), max(Z, AZ)}
                                            end, {0, 0, 0}, Cs),
                 {OX, OY, OZ} = {CX + R * DX - MX div 2, CY + R * DY - MY div 2,
                                 CZ + R * DZ - MZ div 2},
                 [{X + OX, Y + OY, Z + OZ} || {X, Y, Z} <- Cs]
             end || {P, Sg} <- Ways]),
    [glp:clearTexImage(T, 0, ?GL_RED_INTEGER, ?GL_UNSIGNED_BYTE, <<0>>) || T <- [A, B]],
    glp:exec([{bindTexture, ?GL_TEXTURE_3D, A}, {pixelStorei, ?GL_UNPACK_ALIGNMENT, 1}] ++
             [{texSubImage3D, ?GL_TEXTURE_3D, 0, X, Y, Z, 1, 1, 1, ?GL_RED_INTEGER,
               ?GL_UNSIGNED_BYTE, <<1>>} || {X, Y, Z} <- Put] ++
             [{bindTexture, ?GL_TEXTURE_3D, 0}]),
    %% gens until the first one is 3 cells from a wall (z is the shortest way)
    Room = lists:min([CZ, CY, CX]) - R - 6,
    io:format("~w gliders of ~s, ~w cells each~n", [length(Ways), Rule, length(Cells)]),
    S#{cur => A, nxt => B, dim => 3, z0 => 0, z1 => D, gen => 0, acc => 0.0,
       phase => zoo, pt => 0.0, rule => Rule, auto => true,
       zoo => {Kind, Room * Period}}.

perms() -> [{1,2,3}, {1,3,2}, {2,1,3}, {2,3,1}, {3,1,2}, {3,2,1}].
signs() -> [{SX, SY, SZ} || SX <- [1, -1], SY <- [1, -1], SZ <- [1, -1]].

orient(V, {P1, P2, P3}, {SX, SY, SZ}) ->
    {SX * element(P1, V), SY * element(P2, V), SZ * element(P3, V)}.

normalise(Cs) ->
    {MX, MY, MZ} = lists:foldl(fun({X, Y, Z}, {AX, AY, AZ}) ->
                                       {min(X, AX), min(Y, AY), min(Z, AZ)}
                               end, hd(Cs), Cs),
    [{X - MX, Y - MY, Z - MZ} || {X, Y, Z} <- Cs].

%% steps due: rate * speed per second, at most 4 a frame
simulate(S = #{phase := Ph, acc := Acc, speed := Sp}, Dt) ->
    Rate = rate(Ph, S),
    Acc1 = Acc + Dt * Rate * Sp,
    N = min(4, trunc(Acc1)),
    S1 = lists:foldl(fun(_, Si) -> step(Si) end, S, lists:seq(1, N)),
    S1#{acc => Acc1 - N}.

step(S = #{dim := 2, progs := #{step2 := P}, cur := A, nxt := B,
           width := W, height := H, zm := Zm, gen := G}) ->
    glp:exec([{useProgram, P},
              {bindImageTexture, 0, A, 0, ?GL_TRUE, 0, ?GL_READ_ONLY, ?GL_R8UI},
              {bindImageTexture, 1, B, 0, ?GL_TRUE, 0, ?GL_WRITE_ONLY, ?GL_R8UI},
              {uniform1i, 0, Zm},
              {dispatchCompute, ceil_div(W, 16), ceil_div(H, 16), 1},
              {memoryBarrier, ?GL_SHADER_IMAGE_ACCESS_BARRIER_BIT bor ?GL_TEXTURE_FETCH_BARRIER_BIT}]),
    S#{cur => B, nxt => A, gen => G + 1};
step(S = #{progs := #{step3 := P}, cur := A, nxt := B, width := W, height := H,
           depth := D, rule := R, gen := G}) ->
    {_Name, Surv, Birth} = rule(R),
    glp:exec([{useProgram, P},
              {bindImageTexture, 0, A, 0, ?GL_TRUE, 0, ?GL_READ_ONLY, ?GL_R8UI},
              {bindImageTexture, 1, B, 0, ?GL_TRUE, 0, ?GL_WRITE_ONLY, ?GL_R8UI},
              {uniform1ui, 0, mask(Surv)}, {uniform1ui, 1, mask(Birth)},
              {dispatchCompute, ceil_div(W, 8), ceil_div(H, 8), ceil_div(D, 4)},
              {memoryBarrier, ?GL_SHADER_IMAGE_ACCESS_BARRIER_BIT bor ?GL_TEXTURE_FETCH_BARRIER_BIT}]),
    S#{cur => B, nxt => A, gen => G + 1}.

%% a rule by number or name
rule(R) when is_integer(R) -> maps:get(R, rules());
rule(Name) -> maps:get(maps:get(Name, rules()), rules()).

mask(Ns) -> lists:foldl(fun(N, M) -> M bor (1 bsl N) end, 0, Ns).

ceil_div(A, B) -> (A + B - 1) div B.

%% the auto camera: the word, in to a letter, out again, turn, orbit
camera(S = #{auto := false}, _) -> S;
camera(S = #{phase := intro}, _) -> S#{cam => word_cam(S)};
camera(S = #{phase := zoom_in, pt := PT}, _) ->
    S#{cam => lerp_cam(word_cam(S), close_cam(S), ease(PT / phase_time(zoom_in)))};
camera(S = #{phase := close}, _) -> S#{cam => close_cam(S)};
camera(S = #{phase := zoom_out, pt := PT}, _) ->
    S#{cam => lerp_cam(close_cam(S), word_cam(S), ease(PT / phase_time(zoom_out)))};
camera(S = #{phase := tilt, pt := PT}, _) ->
    S#{cam => lerp_cam(word_cam(S), tilt_cam(S), ease(PT / phase_time(tilt)))};
%% the gliders: a slow turn around the middle
camera(S = #{phase := zoo, pt := PT, gen := G, acc := Acc}, _) ->
    %% back off as they spread (a cell every 4 generations)
    S#{cam => #{target => {0.0, 0.0, 0.0}, dist => 42.0 + G + Acc, azim => PT * 9.0,
                elev => 25.0 + 10.0 * math:sin(PT * 0.2)}};
%% life3: swing to and fro around the tilted view, so it never goes edge on
camera(S = #{phase := life3, pt := PT}, _) ->
    C = tilt_cam(S),
    S#{cam => C#{azim => maps:get(azim, C) + 35.0 * math:sin(PT * 0.25)}}.

ease(T) when T =< 0 -> 0.0;
ease(T) when T >= 1 -> 1.0;
ease(T) -> T * T * (3 - 2 * T).

%% the distance goes geometrically, so the zoom feels even
lerp_cam(#{target := {X0, Y0, Z0}, dist := D0, azim := A0, elev := E0},
         #{target := {X1, Y1, Z1}, dist := D1, azim := A1, elev := E1}, T) ->
    L = fun(A, B) -> A + (B - A) * T end,
    #{target => {L(X0, X1), L(Y0, Y1), L(Z0, Z1)},
      dist => D0 * math:pow(D1 / D0, T), azim => L(A0, A1), elev => L(E0, E1)}.

%% ---------------------------------------------------------------------
%% drawing
%% ---------------------------------------------------------------------

setup_view(W, H) ->
    glp:viewport(0, 0, W, H).

draw(S = #{progs := #{compact := PC, finish := PF, draw := PD}, cur := A,
           pos := Pos, cmd := Cmd, vao := Vao, width := W, height := H,
           z0 := Z0, z1 := Z1, zm := Zm, w := VW, h := VH}) ->
    Dz = max(1, Z1 - Z0),
    Points = points(S),
    {Prim, Count} = case Points of true -> {?GL_POINTS, 1}; false -> {?GL_TRIANGLES, 36} end,
    Mvp = mvp(S, VW, VH),
    glp:exec([{bindBuffer, ?GL_SHADER_STORAGE_BUFFER, Cmd},
              {bufferSubData, ?GL_SHADER_STORAGE_BUFFER, 0, cmd_reset(Count)},
              {bindBufferBase, ?GL_SHADER_STORAGE_BUFFER, 1, Cmd},
              {bindBufferBase, ?GL_SHADER_STORAGE_BUFFER, 2, Pos},
              {useProgram, PC},
              {bindImageTexture, 0, A, 0, ?GL_TRUE, 0, ?GL_READ_ONLY, ?GL_R8UI},
              {uniform1ui, 0, ?CAP}, {uniform1i, 1, Z0},
              {dispatchCompute, ceil_div(W, 8), ceil_div(H, 8), ceil_div(Dz, 4)},
              {memoryBarrier, ?GL_SHADER_STORAGE_BARRIER_BIT},
              {useProgram, PF}, {uniform1ui, 0, ?CAP},
              {dispatchCompute, 1, 1, 1},
              {memoryBarrier, ?GL_COMMAND_BARRIER_BIT bor ?GL_SHADER_STORAGE_BARRIER_BIT},
              {clearColor, 0.04, 0.045, 0.06, 1.0},
              {clear, ?GL_COLOR_BUFFER_BIT bor ?GL_DEPTH_BUFFER_BIT},
              {enable, ?GL_DEPTH_TEST}, {disable, ?GL_CULL_FACE},
              {useProgram, PD},
              {activeTexture, ?GL_TEXTURE0}, {bindTexture, ?GL_TEXTURE_3D, A},
              {uniformMatrix4fv, 0, ?GL_FALSE, Mvp},
              {uniform3f, 1, -W / 2, H / 2, float(-Zm)},
              {uniform1f, 2, gap(S)},
              {uniform1i, 3, Zm}, {uniform1f, 4, max(4.0, maps:get(depth, S) / 4)},
              {uniform1i, 5, case Points of true -> 1; false -> 0 end},
              {uniform1f, 6, lists:nth(6, Mvp) * VH / 2},
              {enable, ?GL_PROGRAM_POINT_SIZE},
              {bindVertexArray, Vao},
              {bindBuffer, ?GL_DRAW_INDIRECT_BUFFER, Cmd},
              {drawArraysIndirect, Prim, 0},
              {bindVertexArray, 0}, {useProgram, 0},
              {bindTexture, ?GL_TEXTURE_3D, 0}]).

%% cells apart when close, solid when far
%% (no gap from afar: thin gaps alias into stripes)
gap(#{cam := #{dist := D}}) -> max(0.0, min(0.18, 0.18 * (1 - (D - 40) / 120))).

mvp(#{cam := #{target := {TX, TY, TZ}, dist := D, azim := Az, elev := El}}, VW, VH) ->
    R = math:pi() / 180,
    Eye = {TX + D * math:cos(El * R) * math:sin(Az * R),
           TY + D * math:sin(El * R),
           TZ + D * math:cos(El * R) * math:cos(Az * R)},
    P = perspective(?FOV, VW / max(1, VH), D * 0.02, D * 4 + 1000),
    V = look_at(Eye, {TX, TY, TZ}, {0.0, 1.0, 0.0}),
    mul(P, V).

perspective(Fovy, Aspect, N, F) ->
    T = 1 / math:tan(Fovy * math:pi() / 360),
    [T / Aspect, 0.0, 0.0, 0.0,
     0.0, T, 0.0, 0.0,
     0.0, 0.0, (F + N) / (N - F), -1.0,
     0.0, 0.0, 2 * F * N / (N - F), 0.0].

look_at(E = {EX, EY, EZ}, C, Up) ->
    F = norm(sub(C, E)),
    Sv = {SX, SY, SZ} = norm(cross(F, Up)),
    {UX, UY, UZ} = cross(Sv, F),
    {FX, FY, FZ} = F,
    [SX, UX, -FX, 0.0,
     SY, UY, -FY, 0.0,
     SZ, UZ, -FZ, 0.0,
     -dot(Sv, E), -dot({UX, UY, UZ}, E), dot(F, {EX, EY, EZ}), 1.0].

%% column major 4x4
mul(A, B) ->
    At = list_to_tuple(A), Bt = list_to_tuple(B),
    [lists:sum([element(K * 4 + Rw + 1, At) * element(Cl * 4 + K + 1, Bt) || K <- [0, 1, 2, 3]])
     || Cl <- [0, 1, 2, 3], Rw <- [0, 1, 2, 3]].

sub({A, B, C}, {D, E, F}) -> {A - D, B - E, C - F}.
dot({A, B, C}, {D, E, F}) -> A * D + B * E + C * F.
cross({A, B, C}, {D, E, F}) -> {B * F - C * E, C * D - A * F, A * E - B * D}.
norm(V = {A, B, C}) ->
    L = math:sqrt(dot(V, V)),
    {A / L, B / L, C / L}.

%% cubes drawn and cells alive in the last frame (a sync read)
stats(#{cmd := Cmd}) ->
    D = glp:data(binary:copy(<<0>>, 24)),
    glp:bindBuffer(?GL_SHADER_STORAGE_BUFFER, Cmd),
    glp:getBufferSubData(?GL_SHADER_STORAGE_BUFFER, 0, 24, D),
    glp:bindBuffer(?GL_SHADER_STORAGE_BUFFER, 0),
    _ = glp:getError(),
    <<_:32, Inst:32/native, _:32, _:32, _Found:32/native, Alive:32/native>> = glp:data_to_binary(D),
    {Inst, Alive}.

%% ---------------------------------------------------------------------
%% loop and input
%% ---------------------------------------------------------------------

loop(S = #{ctx := Ctx}, Last) ->
    Now = now_ms(),
    S1 = advance(S, (Now - Last) / 1000),
    glp:frame(Ctx, fun() -> draw(S1) end),
    S2 = fps(S1, Now),
    case events(S2) of
        quit -> ok;
        S3 = #{t := T} ->
            case maps:get(seconds, S3, infinity) of
                Secs when Secs =/= infinity, T >= Secs -> ok;
                _ -> loop(S3, Now)
            end
    end.

fps(S = #{fps := {T0, N, Fps}}, Now) when Now - T0 < 500 ->
    S#{fps => {T0, N + 1, Fps}};
fps(S = #{fps := {T0, N, _}, win := Win, phase := Ph, gen := G, rule := R}, Now) ->
    Fps = (N + 1) * 1000 / (Now - T0),
    {Cubes, Alive} = glp:with(maps:get(ctx, S), fun() -> stats(S) end),
    epx:window_adjust(Win, [{name, lists:flatten(
                                      io_lib:format("glp life  ~p  gen ~w  alive ~w  cubes ~w  "
                                                    "3D rule ~s  ~w fps",
                                                    [Ph, G, Alive, Cubes, R, round(Fps)]))}]),
    S#{fps => {Now, 0, Fps}, stats => {Cubes, Alive}}.

events(S = #{win := Win}) ->
    receive
        {epx_event, Win, Ev} ->
            case event(Ev, S) of
                quit -> quit;
                S1 -> events(S1)
            end;
        {glp_life, Ev} ->                       %% remote control: {key, K}
            case event(Ev, S) of
                quit -> quit;
                S1 -> events(S1)
            end;
        {glp_event, _, _} -> events(S)
    after 0 -> S
    end.

event(close, _) -> quit;
event({resize, {W, H, _}}, S) ->
    glp:resizeSurface(W, H),
    glp:with(maps:get(ctx, S), fun() -> setup_view(W, H) end),
    S#{w => W, h => H};
event({key_press, Sym, _, _}, S) -> key(Sym, S);
event({key, K}, S) -> key(K, S);
event({button_press, Bs, {X, Y, _}}, S = #{cam := C = #{dist := D}}) ->
    case {lists:member(wheel_up, Bs), lists:member(wheel_down, Bs)} of
        {true, _} -> S#{auto => false, cam => C#{dist => max(3.0, D * 0.88)}};
        {_, true} -> S#{auto => false, cam => C#{dist => min(5000.0, D / 0.88)}};
        _ ->
            B = case lists:member(left, Bs) of true -> left; false -> pan end,
            S#{drag => {B, X, Y}}
    end;
event({button_release, _, _}, S) -> S#{drag => none};
event({motion, _, {X, Y, _}}, S = #{drag := {B, X0, Y0}, cam := C}) ->
    S#{auto => false, drag => {B, X, Y}, cam => drag(B, X - X0, Y - Y0, C, S)};
event(_, S) -> S.

drag(left, DX, DY, C = #{azim := A, elev := E}, _) ->
    C#{azim => A - DX * 0.3, elev => max(-85.0, min(85.0, E + DY * 0.3))};
drag(pan, DX, DY, C = #{target := {TX, TY, TZ}, dist := D, azim := Az}, #{h := H}) ->
    K = 2 * math:tan(?FOV * math:pi() / 360) * D / max(1, H),
    R = Az * math:pi() / 180,
    C#{target => {TX - DX * K * math:cos(R), TY + DY * K, TZ + DX * K * math:sin(R)}}.

key($q, _) -> quit;
key(27, _) -> quit;
key($\s, S = #{paused := P}) -> S#{paused => not P};
key($n, S = #{phase := Ph}) -> camera(enter(next_phase(Ph), S), 0.0);
key($r, S) -> io:format("restart~n"), restart(S);
key($a, S = #{auto := A}) -> S#{auto => not A};
key($g, S) -> gliders(4555, S);
key($G, S) -> gliders(5766, S);
key($+, S = #{speed := Sp}) -> S#{speed => min(8.0, Sp * 1.5)};
key($-, S = #{speed := Sp}) -> S#{speed => max(0.1, Sp / 1.5)};
key(K, S) when K >= $1, K =< $9 ->
    R = K - $0,
    Num = maps:size(rules()) div 2,
    case R =< Num of
        true ->
            {Name, _, _} = maps:get(R, rules()),
            io:format("3D rule ~w: ~s~n", [R, Name]),
            S#{rule => Name};
        false -> S
    end;
key(_, S) -> S.

%% ---------------------------------------------------------------------
%% offscreen: run N2 2D steps, then N3 3D steps with a rule, and save a
%% picture from the tilted camera (for trying rules)
%%   glp_life:snap(#{n2 => 120, n3 => 40, rule => 1, file => "x.png"})
%% ---------------------------------------------------------------------

snap(Opts0) ->
    Opts = maps:merge(#{text => "LIFE", font => "Arial", width => 512, height => 192,
                        depth => 64, rule => 3, rate3 => 6.0, thick => 2,
                        extrude => 0, porosity => 0.25, from => seed,
                        n2 => 120, n3 => 40, file => "life.png", vw => 960, vh => 540},
                      Opts0),
    epx:start(),
    #{vw := VW, vh := VH, n2 := N2, n3 := N3} = Opts,
    {ok, Ctx} = glp:create_context(#{visible => false, width => 16, height => 16}),
    glp:make_current(Ctx),
    S0 = restart(init_gl(Opts)),
    S1 = lists:foldl(fun(_, S) -> step(S) end, S0#{phase => close}, lists:seq(1, N2)),
    S2 = start3(S1#{phase => life3}),
    Pops = lists:foldl(fun(I, {S, Acc}) ->
                               S3 = step(S),
                               case I rem max(1, N3 div 8) of
                                   0 -> draw(S3#{w => VW, h => VH, cam => tilt_cam(S3)}),
                                        {S3, [{I, element(2, stats(S3))} | Acc]};
                                   _ -> {S3, Acc}
                               end
                       end, {S2, []}, lists:seq(1, N3)),
    {S4, Ps} = Pops,
    Fbo = glp_fbo:new(VW, VH),
    glp_fbo:bind(Fbo),
    glp:viewport(0, 0, VW, VH),
    draw(S4#{w => VW, h => VH, cam => maps:get(cam, Opts, tilt_cam(S4))}),
    Pixels = glp:readPixels(0, 0, VW, VH, ?GL_RGB, ?GL_UNSIGNED_BYTE),
    glp_fbo:unbind(),
    ok = glp_demo:write_png(maps:get(file, Opts), VW, VH, Pixels),
    {Name, _, _} = rule(maps:get(rule, Opts)),
    io:format("~s: alive after 3D steps ~w~n", [Name, lists:reverse(Ps)]),
    glp:release_current(),
    glp:close(Ctx),
    ok.
