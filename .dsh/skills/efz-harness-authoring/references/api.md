# EFZ harness API reference

This file is a quick reference for writing harnesses under EFZ. It reflects
the code in `src/` and docs in `docs/`; when they disagree, the code and the
CLI `--help` win.

## Harness contract

```erlang
-module(my_harness).
-export([run/1]).

run(Input) when is_binary(Input) -> term().
```

- `run/1` is called once per input in an isolated EFZ execution process.
- The input is raw binary. No size validation is done by EFZ beyond
  `max_input_bytes`; the harness must not assume a particular length.
- The return value is an arbitrary term; EFZ does not interpret it. It is
  recorded as the execution result.
- Exceptions, exits and timeouts are preserved as outcomes and appear in
  results; they are not infrastructure failures unless EFZ itself fails.

Optional metadata for semantic dispatch (only read when an adapter is selected):

```erlang
-export([options/0, input_limits/0, semantic_contract/0]).

options() -> #{entrypoint => {Module, Function, Arity},
               arguments => [ArgSpec, ...]}.
input_limits() -> #{bytes => 4096, depth => 8, nodes => 128,
                    collection => 32, operations => 1}.
semantic_contract() -> (options())#{kind => term_api}.
```

`semantic_contract/0` is checked by each adapter; see `references/semantic.md`
for the expected shapes.

## Compilation and instrumentation

Compile ordinary harness and dependency modules into a directory:

```sh
erlc -o harness-ebin my_harness.erl my_parser.erl
```

Instrument only target/product modules:

```erlang
{ok, Artifact} = efz_instrument:compile("src/my_parser.erl",
    #{modules => [my_parser], source_root => ".", outdir => "instrumented"}).
```

Returns `#{module, build_id, beam, manifest, warnings}`. The output directory
contains `<module>.beam` and `<module>.efz-manifest` pairs. Do not place
ordinary (non-instrumented) BEAM files in `--artifacts`; preflight rejects
unpaired or non-instrumented entries.

Useful CLI equivalents:

```sh
ERL_FLAGS='+S 2:2' rebar3 compile
escript scripts/prepare.escript            # quickstart helper: builds + instruments the example parser
```

## Coverable target instrumentation

- Select modules with `modules => [...]` and `source_root => "."` or a real
  source directory.
- Do not instrument harness, adapter, model, codec or property helpers.
- For OTP stdlib APIs without a prepared coverage backend, use
  `coverage_backend => none` and record the limitation separately.
- Instrumented modules are loaded from `--artifacts`; ordinary harness/deps
  are loaded from `--code-path` (repeatable).

## Minimal campaign command

```sh
ERL_FLAGS='+S 2:2' escript scripts/fuzz.escript \
  --target my_harness \
  --code-path ./harness-ebin \
  --seeds ./corpus \
  --out ./findings \
  --artifacts ./instrumented \
  --mutation staged \
  --timeout 1000 \
  --max-input-bytes 4096 \
  --max-iterations 1000
```

Defaults: `--mutation staged`, `--max-iterations 1000`, `--max-input-bytes
4096`, `--timeout 100`. `--coverage-policy diagnostic|strict`,
`--coverage-feedback presence|hit_count`, `--mutation-provider
native|erlamsa|hybrid`, `--corpus-dir`, `--corpus-build-policy
reject|recalibrate`, `--gleam-layer`, `--semantic-feedback
disabled|observation_only|guided`, `--semantic-oracle disabled|inline`.

Exit codes: `0` normal completion including target crashes; `2` invalid
arguments/config; `1` execution infrastructure or report-storage failure.

## Output artifacts

- `findings/report.term` — binary ETF campaign report written with
  `term_to_binary/1` (status, stats, active corpus, coverage, crash groups).
  Read it with `binary_to_term/1`; do not `file:consult` it.
- `findings/crashes/<signature-hex>/<occurrence-hex>/` — bounded crash
  representative `artifact.input` + `artifact.term` + `artifact.recipe` +
  `artifact.replay` + `manifest`, plus the group `summary` and `.lock`.
  Groups are selected by crash signature, not by filename. `.input` is
  authoritative; `.recipe`/`.term` are diagnostic.
- `--corpus-dir` — durable corpus of successful inputs (SHA-256 content
  identity); restored in a new VM. Corpus restore is not a campaign
  checkpoint: planner cursors, RNG state, global coverage and queue IDs are
  not restored.

## Instrumentation checks and edge cases

- Coverage of a function clause or branch is collected automatically from
  instrumented code. Ordinary targets need no EFZ calls.
- `efz_target:spawn/1` and `efz_target:spawn_link/1` are the only permitted
  child-process constructors inside an execution. They return a PID after the
  guardian installs monitoring; the child starts after a closed start gate.
- Nested children use the same API.
- An ordinary `spawn`/`spawn_link`/`gen_server:start_link` inside an execution
  is rejected as unsupported spawn.
- If the return/exception of an unlinked child matters, the harness must wait
  for it and reflect it in its own result.
- When the root returns, live descendants are forcibly stopped and recorded
  probes are included in that execution's snapshot.

## Stateful harness fixture

```erlang
run(Raw) -> efz_term_codec:execute(Raw, options()).

scenario(Commands) ->
    {ok, Pid} = start_counter(),
    try
        Trace = [efz_stateful_counter:command(resolve(H, Pid), N, V)
                 || {H, N, V} <- Commands],
        #{scenario_executions => 1, library_operations => length(Commands),
          trace => Trace}
    after
        case catch gen_server:stop(Pid, normal, 1000) of
            ok -> ok; _ -> exit(Pid, kill)
        end
    end.

start_counter() ->
    Parent = self(), Tag = make_ref(),
    try
        Pid = efz_target:spawn_link(fun() ->
            _ = process_flag(trap_exit, true),
            _ = put('$ancestors', [Parent]),
            _ = put('$initial_call', {efz_stateful_counter, init, 1}),
            {ok, Initial} = efz_stateful_counter:init([]),
            Parent ! {counter_ready, Tag, self()},
            gen_server:enter_loop(efz_stateful_counter, [], Initial)
        end),
        receive {counter_ready, Tag, Pid} -> {ok, Pid}
        after 1000 -> exit(Pid, kill), error(counter_setup_timeout) end
    catch
        error:{efz_infrastructure, no_execution_owner} ->
            efz_stateful_counter:start_link()
    end.
```

The `'$ancestors'`/`'$initial_call'` process dictionary keys are OTP 27
`proc_lib` metadata required by `gen:get_parent/0`; this is a documented
OTP-version-specific bootstrap fixture, not core engine behavior.

## Replay

```sh
escript scripts/replay.escript --help
```

```sh
escript scripts/replay.escript \
  --input findings/crashes/<signature>/<occurrence>/artifact.input \
  --target my_harness --artifacts ./instrumented --code-path ./harness-ebin \
  --timeout 1000 --max-input-bytes 4096
```

Expected build, harness identity and crash signature are checked; the default
expectation is the sibling `.replay` file (`--expect FILE.replay` overrides).
Exit codes: `0` reproduced, `3` not reproduced, `2` invalid invocation or
incompatibility, `1` infrastructure. Raw `.input` is authoritative and does
not need `.recipe`/`.term`.

For semantic findings use `scripts/gleam_replay.escript --config
trusted-campaign.term --finding finding-prefix --budget 64 --out NEW_DIR
--code-path ...`.

## Useful commands

```sh
ERL_FLAGS='+S 2:2' rebar3 compile
ERL_FLAGS='+S 2:2' rebar3 eunit --module=efz_phase2_tests
ERL_FLAGS='+S 2:2' rebar3 eunit --module=efz_feedback_loop_tests
ERL_FLAGS='+S 2:2' rebar3 xref
ERL_FLAGS='+S 2:2' rebar3 dialyzer
escript scripts/fuzz.escript --help
escript scripts/semantic_scaffold.escript --help 2>/dev/null || true
escript scripts/coverage_bench.escript
```

Verified baseline: OTP 27.0 / ERTS 15.0, Rebar3 3.25.0, x86_64 Linux.
