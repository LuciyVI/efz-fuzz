-module(efz_edge_tests).
-include_lib("eunit/include/eunit.hrl").

%% The edge metric is opt-in. Both the point metric and the edge metric share
%% the same manifest/validation/lifecycle machinery; only the observation
%% identity and the novelty unit change. The module-private probe id order is
%% fixed by the transform: it numbers probes in source order.

edge_metric_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(S) ->
        [{"edge manifest validates and uses the edge metric", fun() -> validate_manifest(S) end},
         {"case 1 -> A: start and directed transitions", fun() -> case1(S) end},
         {"case 2 -> B: start and directed transitions", fun() -> case2(S) end},
         {"A->B and B->A are distinct", fun() -> directed(S) end},
         {"hit without previous observation is start -> probe", fun() -> no_previous(S) end},
         {"default point metric is unchanged", fun() -> default_metric(S) end},
         {"edge novelty drives feedback", fun() -> feedback(S) end}]
    end}.

setup() ->
    unload(),
    {ok, EdgeA} = efz_instrument:compile("fixtures/efz_edge_fixture.erl",
        #{modules => [efz_edge_fixture], source_root => ".",
          outdir => "_build/edge-tests/instrumented/edge",
          coverage_metric => edge_transition}),
    {ok, PointA} = efz_instrument:compile("fixtures/efz_edge_fixture.erl",
        #{modules => [efz_edge_fixture], source_root => ".",
          outdir => "_build/edge-tests/instrumented/point"}),
    {ok, EdgeM} = efz_cov_manifest:from_beam(maps:get(beam, EdgeA)),
    {ok, PointM} = efz_cov_manifest:from_beam(maps:get(beam, PointA)),
    #{edge_artifact => EdgeA, edge_manifest => EdgeM,
      point_artifact => PointA, point_manifest => PointM}.

cleanup(_) ->
    unload(),
    _ = file:del_dir_r("_build/edge-tests"),
    ok.

unload() ->
    lists:foreach(fun(M) ->
        _ = code:purge(M), _ = code:delete(M), _ = code:purge(M)
    end, [efz_edge_fixture]).

load(Artifact) ->
    Beam = maps:get(beam, Artifact),
    {ok, Bin} = file:read_file(Beam),
    {module, efz_edge_fixture} = code:load_binary(efz_edge_fixture, Beam, Bin),
    ok.

probe_id(Manifest, Function, Line) ->
    [maps:get(probe_id, P) || P <- maps:get(probes, Manifest),
        maps:get(function, P) =:= Function, maps:get(line, P) =:= Line].

run_edges(Input) ->
    Ctx = efz_cov_ets:open(ets, presence),
    ok = efz_cov_ets:attach(Ctx),
    Result = efz_edge_fixture:run(Input),
    {ok, Hits} = efz_cov_ets:snapshot(Ctx),
    efz_cov_ets:close(Ctx),
    {Result, Hits}.

run_chain(Input) ->
    Ctx = efz_cov_ets:open(ets, presence),
    ok = efz_cov_ets:attach(Ctx),
    Result = efz_edge_fixture:chain(Input),
    {ok, Hits} = efz_cov_ets:snapshot(Ctx),
    efz_cov_ets:close(Ctx),
    {Result, Hits}.

edge_pairs(Hits) ->
    [{norm(From), To} || {_M, _B, {edge, From, To}} <- Hits].

norm(start) -> start;
norm({_M, _B, Id}) -> Id;
norm(Id) -> Id.

is_edge({_M, _B, {edge, _, _}}) -> true;
is_edge(_) -> false.

validate_manifest(S) ->
    M = maps:get(edge_manifest, S),
    ?assertEqual(ok, efz_cov_manifest:validate(M)),
    ?assertEqual(edge_transition, maps:get(metric, M)),
    ?assertEqual(clause_outcome_probe, maps:get(metric, maps:get(point_manifest, S))),
    %% The same manifest is accepted as automatic observed identities for
    %% both start->probe and probe->probe transitions.
    First = 1,
    B = maps:get(build_id, M),
    ?assertEqual(ok, efz_cov_manifest:validate_observed(automatic,
        [{efz_edge_fixture, B, {edge, start, First}},
         {efz_edge_fixture, B, {edge, {efz_edge_fixture, B, First}, 2}}], [M])),
    %% A bogus transition (unknown probe id) is rejected.
    ?assertMatch({error, {unexpected_probe_or_build, _}},
        efz_cov_manifest:validate_observed(automatic,
            [{efz_edge_fixture, B, {edge, start, 999}}], [M])).

case1(S) ->
    M = maps:get(edge_manifest, S), load(maps:get(edge_artifact, S)),
    Func1 = hd(probe_id(M, run, 6)),      %% function_clause of run/1, line 6
    A = hd(probe_id(M, run, 8)),          %% case_clause = 1 -> a
    {a, Hits} = run_edges(1),
    Pairs = edge_pairs(Hits),
    ?assert(lists:member({start, Func1}, Pairs)),
    ?assert(lists:member({Func1, A}, Pairs)).

case2(S) ->
    M = maps:get(edge_manifest, S), load(maps:get(edge_artifact, S)),
    Func2 = hd(probe_id(M, run, 11)),     %% function_clause of run/1, line 11
    B = hd(probe_id(M, run, 14)),         %% case_clause = 2 -> b
    {b, Hits} = run_edges(2),
    Pairs = edge_pairs(Hits),
    ?assert(lists:member({start, Func2}, Pairs)),
    ?assert(lists:member({Func2, B}, Pairs)).

directed(S) ->
    M = maps:get(edge_manifest, S), load(maps:get(edge_artifact, S)),
    A = hd(probe_id(M, a, 28)),
    B = hd(probe_id(M, b, 29)),
    {_, HitsAB} = run_chain(ab),
    {_, HitsBA} = run_chain(ba),
    PairsAB = edge_pairs(HitsAB), PairsBA = edge_pairs(HitsBA),
    ?assert(lists:member({A, B}, PairsAB)),
    ?assert(lists:member({B, A}, PairsBA)),
    ?assertNot(lists:member({A, B}, PairsBA)),
    ?assertNot(lists:member({B, A}, PairsAB)).

no_previous(S) ->
    M = maps:get(edge_manifest, S), load(maps:get(edge_artifact, S)),
    First = hd(probe_id(M, run, 6)),
    {a, Hits} = run_edges(1),
    Pairs = edge_pairs(Hits),
    ?assert(lists:member({start, First}, Pairs)),
    ?assertEqual(false, lists:any(fun({F, _}) -> F =:= none end, Pairs)).

default_metric(S) ->
    M = maps:get(point_manifest, S),
    ?assertEqual(clause_outcome_probe, maps:get(metric, M)),
    load(maps:get(point_artifact, S)),
    {_, Hits} = run_edges(1),
    ?assert(length(Hits) > 0),
    ?assertNot(lists:any(fun is_edge/1, Hits)).

feedback(S) ->
    M = maps:get(edge_manifest, S),
    Builds = #{efz_edge_fixture => maps:get(build_id, M)},
    First = hd(probe_id(M, run, 6)),
    Observed = [{efz_edge_fixture, maps:get(build_id, M), {edge, start, First}}],
    S1 = efz_feedback:new(Builds, presence),
    {ok, S2, D1} = efz_feedback:evaluate(S1,
        #{builds => Builds, outcome => {ok, a}, coverage_status => ok, coverage => Observed}, mutation),
    ?assertEqual(new_coverage, maps:get(retention_reason, D1)),
    ?assertEqual(Observed, maps:get(new_probes, D1)),
    %% The same edge a second time is not novel and does not retain.
    {ok, _S3, D2} = efz_feedback:evaluate(S2,
        #{builds => Builds, outcome => {ok, a}, coverage_status => ok, coverage => Observed}, mutation),
    ?assertEqual(equivalent_coverage, maps:get(retention_reason, D2)),
    ?assertEqual([], maps:get(new_probes, D2)).

%% Edge bitmap: dense arithmetic slots over same-module probe pairs and
%% start->probe transitions. Exact identities, no hashing.
edge_bitmap_test_() ->
    {setup, fun setup/0, fun cleanup/1, fun(S) ->
        [{"bitmap schema decodes exact start and pair edges", fun() -> bitmap_decode(S) end},
         {"bitmap rejects mixed metrics", fun() -> bitmap_mixed(S) end}]
    end}.

bitmap_decode(S) ->
    M = maps:get(edge_manifest, S),
    {ok, Schema} = efz_cov_bitmap:prepare([M], 65536, edge_transition),
    ?assertEqual(edge_transition, maps:get(metric, Schema)),
    load(maps:get(edge_artifact, S)),
    Ctx = efz_cov_bitmap:open(Schema),
    ok = efz_cov_bitmap:attach(Ctx),
    _ = efz_edge_fixture:run(1),
    {ok, Bits} = efz_cov_bitmap:snapshot_bits(Ctx),
    {ok, Ids} = efz_cov_bitmap:decode(Schema, Bits),
    Pairs = [{From, To} || {_M, _B, {edge, From, To}} <- Ids],
    ?assert(lists:member({start, 1}, Pairs)),
    ?assert(lists:member({{efz_edge_fixture, maps:get(build_id, M), 1}, 2}, Pairs)),
    efz_cov_bitmap:close(Ctx),
    efz_cov_bitmap:release(Schema).

bitmap_mixed(S) ->
    %% Two different modules with different metrics are rejected before any
    %% slot layout is prepared.
    EdgeM = maps:get(edge_manifest, S),
    PointM = maps:get(point_manifest, S),
    Mixed = [EdgeM, PointM],
    ?assertMatch({error, duplicate_selected_module},
        efz_cov_bitmap:check_capacity(Mixed, 65536, edge_transition)),
    %% A single manifest checked under the wrong metric is rejected explicitly.
    ?assertMatch({error, {incompatible_bitmap_metric, clause_outcome_probe, _}},
        efz_cov_bitmap:check_capacity([EdgeM], 65536, clause_outcome_probe)).
