%%% Benchmark the glp call models
%%%
%%%   glp_bench:run().          % 1M vertex3f per model
%%%   glp_bench:run(N).
-module(glp_bench).
-export([run/0, run/1]).

-include("../include/gl.hrl").

run() -> run(1000000).

run(N) ->
    put(bench_n, N),
    {ok, Ctx} = glp:create_context(#{width => 256, height => 256,
                                     title => "glp_bench",
                                     swap_interval => 0}),
    glp:make_current(Ctx),
    S = glp:current(),
    glp:finish(),
    %% warm up (allocator carriers, stream buffer growth)
    points(fun() -> a_loop(N), a2_loop(S, N) end), glp:finish(),
    io:format("~w x vertex3f, ns per command~n", [N]),
    io:format("~-34s ~10s ~10s ~10s~n",
              ["model", "erlang", "gl thread", "wall"]),
    bench("baseline: empty erlang loop", Ctx,
          fun() -> empty(N) end),
    bench("A  glp:vertex3f(X,Y,Z)", Ctx,
          fun() -> points(fun() -> a_loop(N) end) end),
    bench("A' glp:vertex3f(S,X,Y,Z)", Ctx,
          fun() -> points(fun() -> a2_loop(S, N) end) end),
    bench("C  build list + exec", Ctx,
          fun() -> points(fun() -> glp:exec(c_list(N, [])) end) end),
    L = c_list(N, []),
    bench("C  exec prebuilt list", Ctx,
          fun() -> points(fun() -> glp:exec(L) end) end),
    Chunks = chunk(L, 1000),
    bench("C  exec 1000 x prebuilt chunks", Ctx,
          fun() -> points(fun() -> [glp:exec(C) || C <- Chunks] end) end),
    glp:close(Ctx),
    ok.

bench(Name, _Ctx, Fun) ->
    erlang:garbage_collect(),
    {_, _, Ns0} = glp:stats(),
    T0 = erlang:monotonic_time(nanosecond),
    {Te, _} = timer:tc(Fun, nanosecond),
    glp:finish(),
    T1 = erlang:monotonic_time(nanosecond),
    {_, _, Ns1} = glp:stats(),
    N = n(),
    io:format("~-34s ~10.1f ~10.1f ~10.1f~n",
              [Name, Te / N, (Ns1 - Ns0) / N, (T1 - T0) / N]).

n() -> case get(bench_n) of undefined -> 1000000; N -> N end.

points(Fun) ->
    glp:'begin'(?GL_POINTS),
    Fun(),
    glp:'end'().

empty(0) -> ok;
empty(I) -> _ = id(I * 1.0e-6), empty(I - 1).

id(X) -> X.

a_loop(0) -> ok;
a_loop(I) ->
    X = I * 1.0e-6,
    glp:vertex3f(X, X, 0.0),
    a_loop(I - 1).

a2_loop(_S, 0) -> ok;
a2_loop(S, I) ->
    X = I * 1.0e-6,
    glp:vertex3f(S, X, X, 0.0),
    a2_loop(S, I - 1).

c_list(0, Acc) -> Acc;
c_list(I, Acc) ->
    X = I * 1.0e-6,
    c_list(I - 1, [{vertex3f, X, X, 0.0} | Acc]).

chunk([], _) -> [];
chunk(L, N) -> take(L, N, N, []).

take([], _, _, Acc) -> [lists:reverse(Acc)];
take(L, 0, N, Acc) -> [lists:reverse(Acc) | chunk(L, N)];
take([X | L], K, N, Acc) -> take(L, K - 1, N, [X | Acc]).
