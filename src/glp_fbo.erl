%%% @doc Offscreen rendering: a framebuffer object with an RGBA colour
%%% and a 24 bit depth renderbuffer, read back as an image (rows top
%%% first, ready for epx:pixmap_put_pixels/7 or a PNG).
%%%
%%%   F0 = glp_fbo:new(W, H),
%%%   F = glp_fbo:ensure(F0, W1, H1),      % grows when needed, never shrinks
%%%   glp_fbo:bind(F), glp:viewport(0, 0, W1, H1), ...draw...,
%%%   Rgba = glp_fbo:read(F, W1, H1),      % also unbinds
%%%   glp_fbo:free(F).
%%%
%%% Needs GL 3.0 or ARB_framebuffer_object; the ops answer notsup
%%% otherwise.
-module(glp_fbo).
-export([new/2, ensure/3, bind/1, unbind/0, read/3, free/1, size/1]).

-include("../include/gl.hrl").

new(W, H) ->
    [Fbo] = glp:genFramebuffers(1),
    [Color, Depth] = glp:genRenderbuffers(2),
    glp:exec([{bindRenderbuffer, ?GL_RENDERBUFFER, Color},
              {renderbufferStorage, ?GL_RENDERBUFFER, ?GL_RGBA8, W, H},
              {bindRenderbuffer, ?GL_RENDERBUFFER, Depth},
              {renderbufferStorage, ?GL_RENDERBUFFER, ?GL_DEPTH_COMPONENT24, W, H},
              {bindRenderbuffer, ?GL_RENDERBUFFER, 0},
              {bindFramebuffer, ?GL_FRAMEBUFFER, Fbo},
              {framebufferRenderbuffer, ?GL_FRAMEBUFFER, ?GL_COLOR_ATTACHMENT0,
               ?GL_RENDERBUFFER, Color},
              {framebufferRenderbuffer, ?GL_FRAMEBUFFER, ?GL_DEPTH_ATTACHMENT,
               ?GL_RENDERBUFFER, Depth}]),
    Status = glp:checkFramebufferStatus(?GL_FRAMEBUFFER),
    glp:bindFramebuffer(?GL_FRAMEBUFFER, 0),
    case Status of
        ?GL_FRAMEBUFFER_COMPLETE ->
            #{fbo => Fbo, color => Color, depth => Depth, width => W, height => H};
        _ ->
            free(#{fbo => Fbo, color => Color, depth => Depth}),
            error({framebuffer_incomplete, Status})
    end.

%% a framebuffer at least W x H (renders use the lower left part)
ensure(undefined, W, H) -> new(W, H);
ensure(F = #{width := FW, height := FH}, W, H) when W =< FW, H =< FH -> F;
ensure(F = #{width := FW, height := FH}, W, H) ->
    free(F),
    new(max(W, FW), max(H, FH)).

size(#{width := W, height := H}) -> {W, H}.

bind(#{fbo := Fbo}) -> glp:bindFramebuffer(?GL_FRAMEBUFFER, Fbo).

unbind() -> glp:bindFramebuffer(?GL_FRAMEBUFFER, 0).

%% the W x H lower left part as RGBA, top row first
read(#{fbo := Fbo}, W, H) ->
    glp:bindFramebuffer(?GL_FRAMEBUFFER, Fbo),
    Pixels = glp:readImage(0, 0, W, H, ?GL_RGBA, ?GL_UNSIGNED_BYTE),
    glp:bindFramebuffer(?GL_FRAMEBUFFER, 0),
    Pixels.

free(#{fbo := Fbo, color := Color, depth := Depth}) ->
    glp:exec([{bindFramebuffer, ?GL_FRAMEBUFFER, 0},
              {deleteFramebuffers, [Fbo]},
              {deleteRenderbuffers, [Color, Depth]}]).
