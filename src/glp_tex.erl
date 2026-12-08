%%% @doc Textures from image files, read with epx_image (jpeg, png, gif,
%%% bmp, tiff, xpm ...), converted to RGBA and uploaded to the current
%%% glp context.
%%%
%%%   {ok, #{id := TexId, width := W, height := H}} = glp_tex:load("brick.jpg")
%%%   File = glp_tex:find("BRKWEA_T.JPG", [Dir1, Dir2])   % case insensitive
-module(glp_tex).
-export([load/1, find/2, read_rgba/1]).

-include("../include/gl.hrl").


%% read and upload, needs a current glp context
load(File) ->
    case read_rgba(File) of
        {ok, W, H, Pixels} ->
            [Tex] = glp:genTextures(1),
            glp:exec([{bindTexture, ?GL_TEXTURE_2D, Tex},
                      {pixelStorei, ?GL_UNPACK_ALIGNMENT, 1},
                      {texParameteri, ?GL_TEXTURE_2D, ?GL_TEXTURE_WRAP_S, ?GL_REPEAT},
                      {texParameteri, ?GL_TEXTURE_2D, ?GL_TEXTURE_WRAP_T, ?GL_REPEAT},
                      {texParameteri, ?GL_TEXTURE_2D, ?GL_TEXTURE_MAG_FILTER, ?GL_LINEAR},
                      {texParameteri, ?GL_TEXTURE_2D, ?GL_TEXTURE_MIN_FILTER,
                       ?GL_LINEAR_MIPMAP_LINEAR},
                      {texParameteri, ?GL_TEXTURE_2D, ?GL_GENERATE_MIPMAP, 1},
                      {texImage2D, ?GL_TEXTURE_2D, 0, ?GL_RGBA, W, H, 0,
                       ?GL_RGBA, ?GL_UNSIGNED_BYTE, Pixels},
                      {bindTexture, ?GL_TEXTURE_2D, 0}]),
            {ok, #{id => Tex, width => W, height => H, file => File}};
        Error ->
            Error
    end.

%% image file -> {ok, Width, Height, RGBA rows top first}
read_rgba(File) ->
    try epx_image:load(File) of
        {ok, Img} ->
            case epx_image:pixmaps(Img) of
                [Src | _] ->
                    [{width, W}, {height, H}] = epx:pixmap_info(Src, [width, height]),
                    Dst = epx:pixmap_create(W, H, rgba),
                    epx:pixmap_copy_to(Src, Dst),
                    {ok, W, H, epx:pixmap_get_pixels(Dst, 0, 0, W, H)};
                [] ->
                    {error, no_image}
            end;
        Error ->
            Error
    catch
        error:undef -> {error, no_epx};
        _:Reason -> {error, {bad_image, Reason}}
    end.

%% a texture name from a model (often an upper case DOS name) in one of
%% the directories, the name compared without case
find(Name, Dirs) ->
    Base = string:lowercase(filename:basename(unicode:characters_to_list(Name))),
    find_(Base, Dirs).

find_(_Base, []) -> false;
find_(Base, [Dir | Dirs]) ->
    case file:list_dir(Dir) of
        {ok, Files} ->
            case [F || F <- Files, string:lowercase(F) =:= Base] of
                [F | _] -> filename:join(Dir, F);
                [] -> find_(Base, Dirs)
            end;
        _ ->
            find_(Base, Dirs)
    end.
