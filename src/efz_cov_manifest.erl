-module(efz_cov_manifest).
-export([validate/1, identities/1, metric/1, common_metric/1, validate_observed/3, from_beam/1,
         prepare/2, release/1, validate_prepared/3, builds/1, pinned/1]).

validate(#{schema_version := 1, instrumentation_version := 1,
           metric := Metric, module := M, build_id := B,
           probes := Ps, limitations := Ds}) when is_atom(M), is_binary(B),
                                                  byte_size(B) =:= 32, is_list(Ps), is_list(Ds),
                                                  (Metric =:= clause_outcome_probe orelse
                                                   Metric =:= edge_transition) ->
    Ids = [I || #{probe_id := I, function := F, arity := A, kind := K,
                 structural_location := P, source_file := File, line := L,
                 column := _} <- Ps,
                is_integer(I), I > 0, is_atom(F), is_integer(A), A >= 0,
                is_atom(K), is_list(P), is_list(File), is_integer(L)],
    Paths = [P || #{structural_location := P} <- Ps],
    case length(Ids) =:= length(Ps) andalso
         length(lists:usort(Ids)) =:= length(Ids) andalso
         length(Paths) =:= length(Ps) andalso
         length(lists:usort(Paths)) =:= length(Paths) of
        true -> ok;
        false -> {error, invalid_or_duplicate_probe}
    end;
validate(_) -> {error, incompatible_manifest}.

identities(#{module := M, build_id := B, probes := Ps}) ->
    [{M, B, maps:get(probe_id, P)} || P <- Ps].

metric(#{metric := Metric}) -> Metric;
metric(_) -> clause_outcome_probe.

%% The campaign metric is derived from the selected manifests. Mixed metrics
%% are rejected at preparation so one identity namespace is never compared
%% with another.
common_metric(Manifests) when is_list(Manifests) ->
    case lists:usort([metric(M) || M <- Manifests]) of
        [One] -> {ok, One};
        [] -> {ok, clause_outcome_probe};
        _ -> {error, mixed_coverage_metrics}
    end;
common_metric(_) -> {error, invalid_manifests}.

probe_ids(#{probes := Ps}) -> sets:from_list([maps:get(probe_id, P) || P <- Ps]).

%% An edge identity is {Module, BuildId, {edge, From, To}}. `To` names a probe
%% of the manifest for that module; `From` is `start` or another selected
%% probe identity (inter-module transitions are allowed when the source
%% manifest/build/probe is selected too).
valid_edge(M, B, {edge, From, To}, Manifests) ->
    case manifest_for(M, B, Manifests) of
        {ok, Probes} ->
            Ids = sets:from_list([maps:get(probe_id, P) || P <- Probes]),
            sets:is_element(To, Ids) andalso
                (From =:= start orelse valid_edge_source(From, Manifests));
        error -> false
    end.

manifest_for(M, B, Manifests) ->
    case [maps:get(probes, M0) || #{module := MM, build_id := BB} = M0 <- Manifests,
                                     MM =:= M, BB =:= B] of
        [Ps] -> {ok, Ps};
        _ -> error
    end.

%% A transition source is the previous probe identity {Module, BuildId, ProbeId}
%% or `start`. Inter-module transitions are allowed: the source must name an
%% actual selected module/build with an existing probe id.
valid_edge_source(start, _) -> true;
valid_edge_source({FM, FB, FProbe}, Manifests) ->
    case manifest_for(FM, FB, Manifests) of
        {ok, FPs} ->
            sets:is_element(FProbe, sets:from_list([maps:get(probe_id, P) || P <- FPs]));
        error -> false
    end;
valid_edge_source(_, _) -> false.

validate_observed(manual, Observed, _) ->
    case lists:all(fun({manual, _}) -> true; (_) -> false end, Observed) of
        true -> ok;
        false -> {error, automatic_probe_in_manual_campaign}
    end;
validate_observed(automatic, Observed, Manifests) ->
    Allowed = sets:from_list(lists:append([identities(M) || M <- Manifests])),
    case [Id || Id <- Observed, not valid_automatic_identity(Id, Allowed, Manifests)] of
        [] -> ok;
        Bad -> {error, {unexpected_probe_or_build, Bad}}
    end.

valid_automatic_identity({M, B, {edge, From, To}}, _Allowed, Manifests) ->
    valid_edge(M, B, {edge, From, To}, Manifests);
valid_automatic_identity(Id, Allowed, _Manifests) ->
    sets:is_element(Id, Allowed).

from_beam(Beam) ->
    case beam_lib:chunks(Beam, [attributes]) of
        {ok, {_, [{attributes, Attrs}]}} ->
            case proplists:get_value(efz_manifest, Attrs) of
                [M] -> case validate(M) of ok -> {ok, M}; Error -> Error end;
                _ -> {error, missing_instrumentation}
            end;
        Error -> {error, {beam_attributes, Error}}
    end.

%% Prepared plans contain the same exact allowed identities as validate_observed.
%% A protected owner-held table avoids copying source manifests into every
%% coordinator. Preparation is explicit; no global cache or buffer reuse exists.
prepare(Mode, Manifests) when Mode =:= automatic; Mode =:= manual ->
    case [Error || M <- Manifests, (Error = validate(M)) =/= ok] of
        [] ->
            case {Mode, Manifests} of
                {automatic, []} -> {error, automatic_coverage_requires_manifests};
                _ -> make_plan(Mode, Manifests)
            end;
        Errors -> {error, {invalid_manifests, Errors}}
    end.
make_plan(Mode, Manifests) ->
    Bs = maps:from_list([{maps:get(module, M), maps:get(build_id, M)} || M <- Manifests]),
    case map_size(Bs) =:= length(Manifests) of
        false -> {error, duplicate_selected_module};
        true ->
            T = ets:new(efz_coverage_plan, [set, protected]),
            Atomic = [M || M <- Manifests, metric(M) =/= edge_transition],
            true = ets:insert(T, [{'$efz_plan', {Mode, Bs}} |
                [{Id} || M <- Atomic, Id <- identities(M)]]),
            true = ets:insert(T, [{{'$efz_module_probes', maps:get(module, M)},
                probe_ids(M)} || M <- Manifests]),
            true = ets:insert(T, {'$efz_metrics', maps:from_list(
                [{maps:get(module, M), metric(M)} || M <- Manifests])}),
            true = ets:insert(T, {'$efz_identities',efz_cov_integrity:selected(Manifests)}),
            {ok, {efz_cov_plan, 1, T, Bs}}
    end.
pinned({efz_cov_plan,1,T,Bs}) ->
    try case {ets:lookup(T,'$efz_plan'),ets:lookup(T,'$efz_identities')} of
        {[{'$efz_plan',{_,Bs}}],[{'$efz_identities',Pins}]} -> Pins;
        _ -> {error,invalid_coverage_plan}
    end catch error:badarg -> {error,invalid_coverage_plan} end;
pinned(_) -> {error,invalid_coverage_plan}.
builds({efz_cov_plan, 1, _, Bs}) -> Bs.
release({efz_cov_plan, 1, T, _}) -> ets:delete(T), ok.
validate_prepared(Mode, Observed, {efz_cov_plan, 1, T, Bs}) ->
    try case ets:lookup(T, '$efz_plan') of
        [{'$efz_plan', {Mode, Bs}}] ->
            case Mode of
                manual -> validate_observed(manual, Observed, []);
                automatic ->
                    case [Id || Id <- Observed, not prepared_member(Id, T)] of
                        [] -> ok;
                        Bad -> {error, {unexpected_probe_or_build, Bad}}
                    end
            end;
        _ -> {error, invalid_coverage_plan}
    end catch error:badarg -> {error, invalid_coverage_plan} end;
validate_prepared(_, _, _) -> {error, invalid_coverage_plan}.

prepared_member({M, _B, {edge, From, To}}, T) ->
    case {edge_metric(T, M), module_probes(T, M)} of
        {true, {ok, Ids}} ->
            sets:is_element(To, Ids) andalso prepared_edge_source(From, T);
        _ -> false
    end;
prepared_member(Id, T) -> ets:member(T, Id).

module_probes(T, M) ->
    case ets:lookup(T, {'$efz_module_probes', M}) of
        [{{'$efz_module_probes', M}, Ids}] -> {ok, Ids};
        _ -> error
    end.

prepared_edge_source(start, _T) -> true;
prepared_edge_source({FM, _FB, FProbe}, T) ->
    case module_probes(T, FM) of
        {ok, Ids} -> sets:is_element(FProbe, Ids);
        error -> false
    end;
prepared_edge_source(_, _T) -> false.

edge_metric(T, M) ->
    case ets:lookup(T, '$efz_metrics') of
        [{'$efz_metrics', Ms}] -> maps:get(M, Ms, clause_outcome_probe) =:= edge_transition;
        _ -> false
    end.
