-module(efz_cov_rt).
-export([hit/1, edge/1]).

%% Registry membership is independent of the mutable target dictionary. Missing
%% context is inactive only outside an executor-owned process.
hit(Id) ->
    case efz_cov_integrity:expected() of
        {ok,Expected} -> ok=efz_cov_integrity:check(Expected);
        none -> ok
    end,
    efz_coverage:hit(Id,get('$efz_execution_context')).

%% Exact edge transition observation. The previous probe is execution-scoped
%% state shared by the root and admitted descendants, so an edge is
%% {Module, BuildId, {edge, FromProbeId | start, ToProbeId}}.
edge(Id) ->
    case efz_cov_integrity:expected() of
        {ok,Expected} -> ok=efz_cov_integrity:check(Expected);
        none -> ok
    end,
    efz_coverage:edge(Id,get('$efz_execution_context')).
