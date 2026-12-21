%%% Generate the glp op table for the GL API from the GL headers.
%%%
%%%   make -C gen_src gl
%%%
%%% Reads the doxygen XML of GL/gl.h and GL/glext.h (gl_xml/, made by
%%% doxygen with gl_doxygen.conf) and glapi.conf through Dan Gudmundsson's
%%% wx generator front end (glp_gl_gen), and writes
%%%
%%%   c_src/glp_ops_gl.h    OP(...) lines, included last by glp_ops.h
%%%   c_src/glp_gl_funcs.h  GF(...) entries (function pointers to load)
%%%   c_src/glp_pget_gl.h   getter calls for the pname getters
%%%   include/gl.hrl        the GL constants (Dan's glp_gl_gen_erl)
%%%
%%% Ops written by hand in c_src/glp_ops.h and functions already in the
%%% hand written GL_FUNCS (c_src/glp_nif.c) are left out. A function is
%%% skipped (and listed) when one of its arguments has no glp form.
%%%
%%% Argument forms (signature characters, see glp_ops.h):
%%%   i u f d     scalars
%%%   v M         float vector 1..16 / matrix (const GLfloat*)
%%%   F D I L Q   arrays of float, double, int32, uint32, int64
%%%   s S         string / list of strings
%%%   p           data (pixels, buffer contents)
%%%   R           reply: outputs and the return value
-module(glp_gen_gl).
-export([main/0, main/1]).

-include("glp_gl_gen.hrl").

main() -> main([]).

main(_) ->
    {ok, Opts} = file:consult("glapi.conf"),
    {Defines, Funcs} = glp_gl_gen:setup(glp_gl_gen:parse_gl_defs(Opts), Opts),
    glp_gl_gen_erl:gl_defines(Defines),                 %% ../include/gl.hrl
    %% setup gives a name, {Name, Alts}, or [Name, Name ++ "Bin"] for a
    %% pointer that is an offset (into a bound buffer) or data: glp's 'p'
    %% argument takes both (an integer, a binary, a data resource or
    %% null), so the Bin form is made under the plain name.  [Name,
    %% Name ++ "Matrix"] (wx's matrix tuples) is left out as before.
    Names = lists:usort(lists:flatmap(fun({N, Alts}) -> [N | Alts];
                                         ([C | _] = N) when is_integer(C) -> [N];
                                         ([N, Bin]) ->
                                             case lists:suffix("Bin", Bin) of
                                                 true -> put({glp_name, Bin}, N), [Bin];
                                                 false -> []
                                             end
                                      end, Funcs)),
    HandOps = hand_ops("../c_src/glp_ops.h"),
    HandFuns = hand_funs("../c_src/glp_nif.c"),
    {Gen, Skipped} =
        lists:foldl(
          fun(Name, {G, S}) ->
                  case get(Name) of
                      F = #func{} ->
                          Erl = erl_name(case get({glp_name, Name}) of
                                             undefined -> Name;
                                             Plain -> Plain
                                         end),
                          case lists:member(Erl, HandOps) of
                              true -> {G, S};
                              false ->
                                  try op(F, Erl) of
                                      Op -> {[Op | G], S}
                                  catch
                                      throw:{skip, Why} -> {G, [{Name, Why} | S]}
                                  end
                          end;
                      _ -> {G, S}
                  end
          end, {[], []}, Names),
    Ops = lists:reverse(Gen),
    ok = file:write_file("../c_src/glp_ops_gl.h", ops_file(Ops)),
    ok = file:write_file("../c_src/glp_gl_funcs.h", funcs_file(Ops, HandFuns)),
    ok = file:write_file("../c_src/glp_pget_gl.h", pget_file(Ops)),
    report(Ops, lists:reverse(Skipped)),
    halt(0).

report(Ops, Skipped) ->
    io:format("glp_gen_gl: ~w ops generated, ~w functions skipped~n",
              [length(Ops), length(Skipped)]),
    Why = lists:foldl(fun({_, W}, M) -> maps:update_with(W, fun(C) -> C + 1 end, 1, M) end,
                      #{}, Skipped),
    [io:format("  ~4w ~p~n", [C, W]) || {W, C} <- lists:reverse(lists:keysort(2, maps:to_list(Why)))],
    ok = file:write_file("glp_gen_gl.skipped",
                         [io_lib:format("~s ~p~n", [N, W]) || {N, W} <- Skipped]).

%% names of the hand written ops and functions
hand_ops(File) ->
    {ok, Bin} = file:read_file(File),
    {match, Ms} = re:run(Bin, "^OP\\((\\w+),", [global, multiline, {capture, all_but_first, list}]),
    [N || [N] <- Ms].

hand_funs(File) ->
    {ok, Bin} = file:read_file(File),
    {match, Ms} = re:run(Bin, "GF\\([^,]+,\\s*(gl\\w+),", [global, {capture, all_but_first, list}]),
    [N || [N] <- Ms].

erl_name("gl" ++ [C | Rest]) -> [string:to_lower(C) | Rest].

%% ---------------------------------------------------------------------
%% one function -> #{name, erl, sig, code, proto}
%% ---------------------------------------------------------------------

op(F = #func{name = Name, where = both}, Erl) ->
    case pname_op(F, Erl) of
        false -> op_(F, Erl);
        Op -> Op#{name => Name}
    end;
op(F, Erl) -> op_(F, Erl).

op_(#func{name = Name, type = Ret, params = Ps0, where = Where}, Erl) ->
    Where =:= both orelse throw({skip, {where, Where}}),
    Ps = [P || P = #arg{} <- Ps0],
    %% Erlang visible arguments get slots 0..N-1 in order
    {Slots, _} = lists:mapfoldl(
                   fun(P, K) ->
                           case visible(P) of
                               true -> {{P#arg.name, K}, K + 1};
                               false -> {{P#arg.name, none}, K}
                           end
                   end, 0, Ps),
    Env = #{slots => maps:from_list(Slots), args => Ps},
    Args = [arg(P, Env) || P <- Ps],
    Outs = [R || {outbuf, _, _, R, _, _} <- Args],
    HasLen = lists:any(fun({lenout, _}) -> true; (_) -> false end, Args),
    HasStr = lists:any(fun({outbuf, _, _, _, _, L}) -> L =/= none; (_) -> false end, Args),
    HasLen andalso not HasStr andalso throw({skip, length_out}),
    RetR = ret(Ret),
    Sync = Outs =/= [] orelse RetR =/= none,
    NErl = length([x || {_, K} <- Slots, K =/= none]),
    Sig = [C || {in, C, _, _, _} <- Args] ++ [$R || Sync],
    Call = ["fp_", Name, "(", join([call_expr(A) || A <- Args], ", "), ")"],
    Pre = lists:append([pre(A) || A <- Args]),
    Post = lists:append([post(A) || A <- Args]),
    Code =
        case Sync of
            false -> ["{ ", Pre, Call, "; ", Post, "}"];
            true ->
                Replies = [R || R <- [ret_reply(RetR) | Outs], R =/= none],
                Reply = case Replies of
                            [] -> "ATOM(ok)";
                            [R1] -> R1;
                            Rs -> ["enif_make_tuple", integer_to_list(length(Rs)),
                                   "(E, ", join(Rs, ", "), ")"]
                        end,
                ["{ ", Pre,
                 case RetR of
                     none -> [Call, "; "];
                     {_, CType, _} -> [CType, " r_ = ", Call, "; "]
                 end,
                 "REPLY(", integer_to_list(NErl), ", ", Reply, "); ", Post, "}"]
        end,
    #{name => Name, erl => Erl, sig => Sig, code => Code,
      proto => proto(Ret, Ps0)}.

%% ---------------------------------------------------------------------
%% pname getters: the number of values written depends on pname, see
%% c_src/glp_pname.h. The getter is called through a generated function
%% (glp_pget_gl.h) so that pname_get can call it more than once.
%% ---------------------------------------------------------------------

%% getters whose output pointer is not marked as output in glapi.conf, and
%% getters without pname where the size is found the same way
-define(PNAME_FORCED, ["glGetActiveUniformBlockiv", "glGetActiveAtomicCounterBufferiv",
                      "glGetUniformfv", "glGetUniformiv", "glGetUniformuiv",
                      "glGetUniformdv", "glGetUniformi64vARB", "glGetUniformui64vARB"]).

pname_op(#func{name = Name, type = void, params = Ps0}, Erl) ->
    Ps = [P || P = #arg{} <- Ps0],
    Forced = lists:member(Name, ?PNAME_FORCED),
    PN = pname_arg(Name),
    HasPname = lists:keymember(PN, #arg.name, Ps),
    {Ptrs, Vals} = lists:partition(fun(#arg{type = #type{by_val = BV}}) -> not BV end, Ps),
    case {Ptrs, HasPname orelse Forced} of
        {[Out = #arg{type = #type{name = Tn, single = Single}, in = In}], true} ->
            Kind = pname_kind(Tn),
            OutOk = Forced orelse
                (In =:= false andalso
                 (Single =:= true orelse
                  (is_tuple(Single) andalso tuple_size(Single) =:= 2 andalso
                   is_integer(element(2, Single))))),
            AllVisible = lists:all(fun(#arg{where = W}) -> W =:= both end, Vals),
            case Kind =/= none andalso OutOk andalso AllVisible of
                true -> pname_op_(Name, Erl, Ps, Vals, Out, Kind, PN);
                false -> false
            end;
        _ -> false
    end;
pname_op(_, _) -> false.

%% the indexed state getters (glGetIntegeri_v ...) call it target
pname_arg(Name) ->
    case re:run(Name, "^glGet(Boolean|Integer|Integer64|Float|Double)(i_v|Indexedv)") of
        nomatch -> "pname";
        _ -> "target"
    end.

pname_op_(Name, Erl, Ps, Vals, Out, Kind, PN) ->
    {Slots, NErl} = lists:mapfoldl(fun(#arg{name = N}, K) -> {{N, K}, K + 1} end, 0, Vals),
    Env = #{slots => maps:from_list(Slots), args => Ps},
    Scalar = fun(A = #arg{name = N}) -> scalar(A#arg.type, int(slot(N, Env))) end,
    Sig = [element(1, Scalar(A)) || A <- Vals] ++ "R",
    CallArgs = [case A of
                    Out -> ["(", ctype(Out#arg.type#type.name), "*)buf"];
                    #arg{name = PN} -> "pname";
                    _ -> element(2, Scalar(A))
                end || A <- Ps],
    PnameExpr = case lists:keyfind(PN, #arg.name, Vals) of
                    false -> "0";
                    PA -> element(2, Scalar(PA))
                end,
    Thunk = ["static void pget_", Erl, "(const slot_t* a, GLenum pname, void* buf)\n{\n",
             "    (void) a; (void) pname;\n",
             "    fp_", Name, "(", join(CallArgs, ", "), ");\n}\n\n"],
    Code = ["REPLY(", integer_to_list(NErl), ", pname_get(E, pget_", Erl, ", a, ",
            pname_family(Name), ", ", PnameExpr, ", '", Kind, "'))"],
    #{erl => Erl, sig => Sig, code => Code, pget => Thunk,
      proto => proto(void, [P || P = #arg{} <- Ps])}.

pname_kind(Tn) ->
    case Tn of
        "GLint" -> $i; "GLsizei" -> $i;
        "GLuint" -> $u; "GLenum" -> $u;
        "GLfloat" -> $f; "GLdouble" -> $d;
        "GLint64" -> $q; "GLint64EXT" -> $q;
        "GLuint64" -> $Q; "GLuint64EXT" -> $Q;
        "GLboolean" -> $b;
        _ -> none
    end.

pname_family(Name) ->
    Fams = [{"^glGet(Boolean|Integer|Integer64|Float|Double)(i_v|v|Indexedv)", "PF_STATE"},
            {"^glGet(Tex|Texture|Sampler|MultiTex)Parameter", "PF_TEX"},
            {"^glGetLight", "PF_LIGHT"},
            {"^glGetMaterial", "PF_MATERIAL"},
            {"^glGetTexEnv", "PF_TEXENV"},
            {"^glGetTexGen", "PF_TEXGEN"},
            {"^glGetVertexAttrib", "PF_VATTRIB"},
            {"^glGetProgramiv$", "PF_PROGRAM"},
            {"^glGetActiveUniformBlockiv$", "PF_UBLOCK"},
            {"^glGetActiveAtomicCounterBufferiv$", "PF_ATOMIC"},
            {"^glGetColorTableParameter", "PF_COLORTABLE"},
            {"^glGetConvolutionParameter", "PF_CONVOLUTION"}],
    case [F || {Re, F} <- Fams, re:run(Name, Re) =/= nomatch] of
        [F | _] -> F;
        [] -> "PF_OTHER"
    end.

%% an argument is visible in Erlang unless it is computed in C
visible(#arg{where = c}) -> false;
visible(#arg{in = false}) -> false;
visible(#arg{}) -> true.

slot(Name, #{slots := S}) -> maps:get(Name, S).

%% {in, SigChar, Expr} | {c, Expr} | {out, ReplyExpr} with pre/post code
%% kept in the tuple as {Kind, ..., Pre, Post}
arg(A = #arg{where = c, in = true, alt = Alt}, Env) ->
    case Alt of
        {length, Of} -> {c, length_expr(Of, Env), [], []};
        {size, Of} -> {c, ["APSZ(", int(slot(Of, Env)), ")"], [], []};
        {constant, C} -> {c, C, [], []};
        _ -> throw({skip, {c_arg, A#arg.name, Alt}})
    end;
arg(A = #arg{in = false}, Env) ->
    out_arg(A, Env);
arg(A = #arg{type = T = #type{by_val = true}}, Env) ->
    K = int(slot(A#arg.name, Env)),
    {C, Expr} = scalar(T, K),
    {in, C, Expr, [], []};
arg(A = #arg{type = T}, Env) ->
    K = int(slot(A#arg.name, Env)),
    in_ptr(A, T, K).

scalar(#type{name = Tn, base = B}, K) ->
    case B of
        int ->
            case unsigned(Tn) of
                true -> {$u, ["((", Tn, ")a[", K, "].u)"]};
                false -> {$i, ["((", Tn, ")a[", K, "].i)"]}
            end;
        bool -> {$u, ["((GLboolean)a[", K, "].u)"]};
        float ->
            case is_double(Tn) of
                true -> {$d, ["((", Tn, ")a[", K, "].d)"]};
                false -> {$f, ["((", Tn, ")a[", K, "].f)"]}
            end;
        Other -> throw({skip, {scalar, Other, Tn}})
    end.

unsigned(Tn) ->
    lists:member(Tn, ["GLenum", "GLuint", "GLbitfield", "GLubyte", "GLushort",
                      "GLuint64", "GLuint64EXT", "GLhandleARB", "GLboolean"]).

is_double(Tn) -> lists:member(Tn, ["GLdouble", "GLclampd"]).

in_ptr(A, #type{name = Tn, base = B, single = Single, ref = Ref, mod = Mod}, K) ->
    Cast = fun(Macro) -> ["((const ", ctype(Tn), "*)", Macro, "(", K, "))"] end,
    case B of
        float ->
            case {is_double(Tn), Single} of
                {false, {tuple, matrix}} -> {in, $M, Cast("AFV"), [], []};
                {false, {tuple, _}} -> {in, $v, Cast("AFV"), [], []};
                {false, true} -> {in, $v, Cast("AFV"), [], []};
                {false, _} -> {in, $F, Cast("AFV"), [], []};
                {true, _} -> {in, $D, Cast("ADV"), [], []}
            end;
        int ->
            case Tn of
                _ when Tn =:= "GLint"; Tn =:= "GLsizei" -> {in, $I, Cast("AIV"), [], []};
                _ when Tn =:= "GLuint"; Tn =:= "GLenum" -> {in, $L, Cast("AUV"), [], []};
                _ when Tn =:= "GLint64"; Tn =:= "GLuint64"; Tn =:= "GLintptr";
                       Tn =:= "GLsizeiptr" -> {in, $Q, Cast("AQV"), [], []};
                _ -> throw({skip, {in_array, Tn}})
            end;
        string ->
            case Ref of
                {pointer, 1} -> {in, $s, ["((const ", ctype(Tn), "*)ASTR(", K, "))"], [], []};
                {pointer, 2} ->
                    V = ["sv_", K],
                    {in, $S, ["(const GLchar**)", V],
                     ["const GLchar** ", V, " = ASV(", K, "); "],
                     ["enif_free((void*)", V, "); "]}
            end;
        B when B =:= memory; B =:= binary ->
            case lists:member(const, Mod) of
                true -> {in, $p, ["((const void*)AP(", K, "))"], [], []};
                %% written by GL: a data() resource, never a binary
                false -> {in, $P, ["((void*)AP(", K, "))"], [], []}
            end;
        _ ->
            throw({skip, {in_ptr, B, Tn, A#arg.name}})
    end.

%% output arguments: written by GL, sent back in the reply
out_arg(A = #arg{name = N, type = #type{name = Tn, base = B, single = Single, size = Size}},
        Env) ->
    V = ["o_", N],
    case B of
        string ->
            case Size of
                {BufSize, LenArg} ->
                    BufExpr = arg_expr(BufSize, Env),
                    {outbuf, ["GLchar* ", V, " = (GLchar*) glp_tmp((size_t)(", BufExpr, ") + 1); ",
                              "GLsizei len_ = 0; "],
                     V, ["mk_strn(E, ", V, ", len_)"], ["enif_free(", V, "); "], LenArg};
                _ -> throw({skip, {out_string, Size}})
            end;
        _ ->
            Kind = out_kind(Tn, B),
            CT = ctype(Tn),
            case Single of
                true when A#arg.where =:= c -> {lenout, N};
                true ->
                    {outbuf, [CT, " ", V, "[1] = {0}; "], V,
                     ["mk_num(E, ", V, ", 0, '", Kind, "')"], [], none};
                {T, Count} when (T =:= list orelse T =:= tuple), is_integer(Count) ->
                    array_out(V, CT, integer_to_list(Count), Kind, T =:= tuple);
                {list, Count, _} when is_list(Count) ->
                    array_out(V, CT, arg_expr(Count, Env), Kind, false);
                _ -> throw({skip, {out, Single, Tn}})
            end
    end.

array_out(V, CT, Count, Kind, Tuple) ->
    {outbuf, [CT, "* ", V, " = (", CT, "*) glp_tmp(sizeof(", CT, ") * (size_t)(", Count, ")); "],
     V, ["mk_nums(E, ", V, ", (size_t)(", Count, "), '", Kind, "', ",
         if Tuple -> "1"; true -> "0" end, ")"],
     ["enif_free(", V, "); "], none}.

out_kind(Tn, B) ->
    case {Tn, B} of
        {_, bool} -> $b;
        {"GLboolean", _} -> $b;
        {_, float} -> case is_double(Tn) of true -> $d; false -> $f end;
        {_, int} when Tn =:= "GLint64"; Tn =:= "GLint64EXT" -> $q;
        {_, int} when Tn =:= "GLuint64"; Tn =:= "GLuint64EXT" -> $Q;
        {_, int} -> case unsigned(Tn) of true -> $u; false -> $i end;
        _ -> throw({skip, {out_kind, Tn, B}})
    end.

%% the expression for a (visible) argument by name
arg_expr(Name, Env = #{args := Ps}) ->
    case lists:keyfind(Name, #arg.name, Ps) of
        #arg{type = T = #type{by_val = true}} ->
            case slot(Name, Env) of
                none -> throw({skip, {hidden_size, Name}});
                K -> {_, E} = scalar(T, int(K)), E
            end;
        _ -> throw({skip, {size_arg, Name}})
    end.

%% element count of a visible array argument
length_expr(Of, Env = #{args := Ps}) ->
    case lists:keyfind(Of, #arg.name, Ps) of
        #arg{type = #type{base = B, single = Single}} ->
            K = int(slot(Of, Env)),
            case {B, Single} of
                {_, {tuple_list, N}} when is_integer(N) ->
                    ["(ALEN(", K, ") / ", integer_to_list(N), ")"];
                {B1, _} when B1 =:= memory; B1 =:= binary -> ["((GLsizei)APSZ(", K, "))"];
                _ -> ["ALEN(", K, ")"]
            end;
        false -> throw({skip, {length_of, Of}})
    end.

%% call expression, pre and post code of an analysed argument
call_expr({in, _, E, _, _}) -> E;
call_expr({c, E, _, _}) -> E;
call_expr({outbuf, _, V, _, _, _}) -> V;
call_expr({lenout, _}) -> "&len_".

pre({in, _, _, P, _}) -> P;
pre({c, _, P, _}) -> P;
pre({outbuf, D, _, _, _, _}) -> D;
pre(_) -> [].

post({in, _, _, _, P}) -> P;
post({c, _, _, P}) -> P;
post({outbuf, _, _, _, P, _}) -> P;
post(_) -> [].

%% the reply part of each output (in argument order)
ret(void) -> none;
ret(#type{name = Tn, base = B, by_val = true}) ->
    case B of
        bool -> {bool, "GLboolean", "r_ ? ATOM(true) : ATOM(false)"};
        int ->
            Tn =:= "GLsync" andalso throw({skip, {return, Tn}}),
            Kind = out_kind(Tn, B),
            {num, ctype(Tn), ["mk_num(E, &r_, 0, '", Kind, "')"]};
        float -> {num, ctype(Tn), ["enif_make_double(E, r_)"]};
        _ -> throw({skip, {return, Tn}})
    end;
ret(#type{base = string}) ->
    {str, "const GLubyte*", "make_cstr(E, (const char*) r_)"};
ret(#type{name = Tn}) -> throw({skip, {return, Tn}}).

ret_reply(none) -> none;
ret_reply({_, _, R}) -> R.

%% ---------------------------------------------------------------------
%% output files
%% ---------------------------------------------------------------------

pget_file(Ops) ->
    ["/* Generated by gen_src/glp_gen_gl.erl from the GL headers, do not edit */\n\n",
     [T || #{pget := T} <- Ops]].

ops_file(Ops) ->
    ["/* Generated by gen_src/glp_gen_gl.erl from the GL headers, do not edit */\n\n",
     [["OP(", Erl, ", \"", Sig, "\", ", Name, ",\n   ", Code, ")\n"]
      || #{name := Name, erl := Erl, sig := Sig, code := Code} <- Ops]].

funcs_file(Ops, HandFuns) ->
    New = lists:usort([{Name, Proto} || #{name := Name, proto := Proto} <- Ops,
                                        not lists:member(Name, HandFuns)]),
    ["/* Generated by gen_src/glp_gen_gl.erl from the GL headers, do not edit */\n\n",
     "#define GL_FUNCS_GEN \\\n",
     [["    GF(", R, ", ", Name, ", (", join(As, ","), ")) \\\n"]
      || {Name, {R, As}} <- New],
     "\n"].

proto(Ret, Ps) ->
    {case Ret of void -> "void"; T -> full_type(T) end,
     case [full_type(T) || #arg{type = T} <- Ps] of [] -> ["void"]; L -> L end}.

full_type(#type{name = Tn, ref = Ref, mod = Mod}) ->
    Const = case lists:member(const, Mod) of true -> "const "; false -> "" end,
    Stars = case Ref of {pointer, N} -> lists:duplicate(N, $*); _ -> "" end,
    [Const, ctype(Tn), Stars].

ctype("GLvoid") -> "void";
ctype(T) -> T.

int(K) when is_integer(K) -> integer_to_list(K);
int(none) -> throw({skip, hidden_slot}).

join([], _) -> [];
join([X], _) -> [X];
join([X | Xs], Sep) -> [X, Sep | join(Xs, Sep)].
