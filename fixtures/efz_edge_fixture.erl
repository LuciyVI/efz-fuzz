%% Edge-transition coverage fixture: distinct clause/outcome transitions.
-module(efz_edge_fixture).
-export([run/1, chain/1]).

%% Two distinct first branches followed by a common next point.
run(1) ->
    case 1 of
        1 -> a;
        _ -> b
    end;
run(2) ->
    case 2 of
        1 -> a;
        2 -> b
    end.

%% Directed transitions between named points: ab enters a then b, ba enters b
%% then a. The observed edge sets differ.
chain(ab) ->
    A = a(),
    B = b(),
    {A, B};
chain(ba) ->
    B = b(),
    A = a(),
    {B, A}.

a() -> a.
b() -> b.
