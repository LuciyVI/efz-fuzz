-module(efz_config).
-export([defaults/0, prepare/1]).

defaults() -> #{max_input_bytes => efz_input:default_limit(), timeout => 100, workers => 1, mutator => efz_mutator_random, mutation_mode => random,
                coverage => automatic, coverage_backend => ets, coverage_feedback => presence,
                coverage_bitmap_bits => 65536,
                coverage_validation => prepared, coverage_policy => diagnostic, max_iterations => infinity,
                stop_after_no_new_coverage_seconds => disabled,
                performance_profile => false, gleam_layer => false, monitoring => false,
                runtime_oracles => efz_runtime_config:defaults(),
                execution => #{mode=>isolated},
                crash_dir => "_build/efz-crashes",crash_policy=>efz_crash:defaults()}.
prepare(C0) when is_map(C0) ->
    Allowed = maps:keys(defaults()) ++ [target, seeds, artifacts, mutation, random_seed, selection_seed,
                                      corpus_dir, corpus_build_policy, benchmark_replay_inputs, mutation_provider],
    case lists:sort(maps:keys(C0) -- Allowed) of
        [] -> prepare_known(C0);
        Unknown -> {error, {unknown_campaign_keys, Unknown}}
    end;
prepare(_) -> {error, campaign_configuration_must_be_map}.
prepare_known(C0) ->
    Merged = maps:merge(defaults(), C0),
    C = case {maps:get(mutation_mode,Merged),maps:is_key(max_iterations,C0)} of
        {staged,false}->Merged#{max_iterations=>1000}; _->Merged
    end,
    case [K || K <- [target, seeds], not maps:is_key(K, C)] of
        [] -> case [K || {K,V} <- lists:sort(maps:to_list(C)), not valid_field(K,V)] of
            [] -> case {maps:get(seeds, C), maps:is_key(corpus_dir, C), maps:is_key(corpus_build_policy, C)} of
                {[], false, _} -> {error, {invalid_campaign_option, seeds}};
                {_, false, true} -> {error, corpus_build_policy_requires_corpus_dir};
                {Seeds, true, _} -> prepare_inputs(C#{seeds=>unique_inputs(Seeds)});
                _ -> prepare_inputs(C)
            end;
            [Bad | _] -> {error, {invalid_campaign_option, Bad}}
        end;
        Missing -> {error, {missing_campaign_keys, Missing}}
    end.
prepare_inputs(#{coverage_backend:=none,stop_after_no_new_coverage_seconds:=Seconds})
  when is_integer(Seconds) -> {error, coverage_idle_requires_coverage};
prepare_inputs(C) ->
    Inputs=maps:get(seeds,C)++maps:get(benchmark_replay_inputs,C,[]),
    case [E || B <- Inputs, {error,E} <- [efz_input:check(B,maps:get(max_input_bytes,C),initial_seed)]] of
        [] -> case efz_crash:prepare(maps:get(crash_policy,C)) of
            {ok,P}->case efz_runtime_config:prepare(maps:get(runtime_oracles,C)) of
                {ok,R}->prepare_mutation(C#{crash_policy=>P,runtime_oracles=>R}); Error->Error end; Error->Error end;
        [Why|_] -> {error,Why}
    end.
prepare_mutation(#{mutation_mode:=random}=C) ->
    Provider=maps:get(mutation_provider,C,native),
    Native=Provider=:=native orelse (is_map(Provider) andalso maps:get(mode,Provider,undefined)=:=native),
    case Native of
        false->{error,mutation_provider_requires_staged_mode};
        true->case maps:is_key(mutation,C) of
            true->{error,mutation_options_require_staged_mode};
            false->prepare_provider(C)
        end
    end;
prepare_mutation(#{mutation_mode:=staged,max_iterations:=N,mutator:=efz_mutator_random}=C)
  when N=:=infinity; is_integer(N),N>=0,N=<1000000 ->
    Options0 = maps:get(mutation,C,#{}),
    Stages=maps:get(stages,Options0,maps:get(stages,efz_mutation_plan:defaults())),
    Options=case N=:=infinity andalso is_list(Stages) andalso Stages=/=[] andalso not lists:member(havoc,Stages) of
        true->Options0#{stages=>Stages++[havoc]};false->Options0 end,
    case N=:=infinity andalso maps:get(max_input_bytes,C)=:=0 of
        true->{error,continuous_requires_nonzero_input_limit};
        false->case maps:is_key(max_input_bytes,Options) of
        true -> {error,{campaign_level_option,max_input_bytes}};
        false -> case efz_mutation_plan:prepare(Options#{max_input_bytes=>maps:get(max_input_bytes,C)},maps:get(seeds,C)) of
            {ok,Mutation}->prepare_provider(C#{mutation=>Mutation});
            Error->Error
        end
    end end;
prepare_mutation(_) -> {error,invalid_mutation_mode_or_budget}.
prepare_provider(C)->
    case maps:find(mutation_provider,C) of
        error->prepare_coverage(C);
        {ok,Option}->case efz_mutation_provider:prepare(Option,maps:get(max_input_bytes,C)) of
            {ok,#{mode:=native}}->prepare_coverage(maps:remove(mutation_provider,C));
            {ok,P}->
                Mutation=(maps:get(mutation,C))#{provider=>P},
                Prepared=Mutation#{config_id=>efz_mutation_plan:config_identity(Mutation)},
                prepare_coverage((maps:remove(mutation_provider,C))#{mutation=>Prepared});
            Error->Error
        end
    end.
valid_field(target, V) -> is_atom(V);
valid_field(mutator, V) -> is_atom(V);
valid_field(workers, V) -> V =:= 1;
valid_field(seeds, V) -> is_list(V) andalso lists:all(fun is_binary/1, V);
valid_field(benchmark_replay_inputs,V) -> is_list(V) andalso V=/=[] andalso
    length(V)=<10000 andalso lists:all(fun is_binary/1,V);
valid_field(max_input_bytes, V) -> efz_input:valid_limit(V);
valid_field(timeout, V) -> is_integer(V) andalso V >= 0;
valid_field(max_iterations, V) -> V =:= infinity orelse (is_integer(V) andalso V >= 0);
valid_field(stop_after_no_new_coverage_seconds, disabled) -> true;
valid_field(stop_after_no_new_coverage_seconds, V) -> is_integer(V) andalso V >= 1 andalso V =< 86400;
valid_field(mutation_mode, V) -> lists:member(V, [random, staged]);
valid_field(mutation, V) -> is_map(V);
valid_field(mutation_provider,V)->is_map(V) orelse lists:member(V,[native,erlamsa,hybrid]);
valid_field(coverage, V) -> lists:member(V, [automatic, manual]);
valid_field(coverage_backend, V) -> lists:member(V, [ets, ets_member, bitmap, otp_native_public, none]);
%% Bound allocation before starting a campaign (8 MiB payload at the limit).
valid_field(coverage_bitmap_bits, V) -> is_integer(V) andalso V > 0 andalso
    V =< (1 bsl 26) andalso V rem 64 =:= 0;
valid_field(coverage_feedback, V) -> lists:member(V, [presence, hit_count]);
valid_field(coverage_validation, V) -> lists:member(V, [per_execution, prepared]);
valid_field(coverage_policy, V) -> lists:member(V, [diagnostic, strict]);
valid_field(monitoring, V) -> is_boolean(V);
valid_field(performance_profile, V) -> is_boolean(V);
valid_field(runtime_oracles,V) -> is_map(V);
valid_field(execution,V) -> is_map(V);
valid_field(gleam_layer,V) -> V=:=false orelse is_map(V);
valid_field(crash_policy,V) -> is_map(V);
valid_field(artifacts, V) -> is_list(V) andalso lists:all(fun is_map/1, V);
valid_field(corpus_dir, V) -> valid_field(crash_dir, V);
valid_field(corpus_build_policy, V) -> lists:member(V, [reject, recalibrate]);
valid_field(crash_dir, V) when is_binary(V) -> byte_size(V) > 0 andalso binary:match(V, <<0>>) =:= nomatch;
valid_field(crash_dir, V) -> is_list(V) andalso V =/= [] andalso
    lists:all(fun(C) -> is_integer(C) andalso C > 0 andalso C =< 16#10ffff end, V);
valid_field(selection_seed, undefined) -> true;
valid_field(K, {A,B,C}) when K =:= random_seed; K =:= selection_seed ->
    lists:all(fun(N) -> is_integer(N) andalso N >= 0 end, [A,B,C]);
valid_field(_, _) -> false.
prepare_coverage(#{coverage := manual, coverage_backend := bitmap}) ->
    {error, bitmap_requires_automatic_presence};
prepare_coverage(#{coverage_backend := bitmap, coverage_feedback := hit_count}) ->
    {error, bitmap_requires_automatic_presence};
prepare_coverage(#{coverage := manual, coverage_backend := otp_native_public}) ->
    {error, native_public_requires_automatic_presence};
prepare_coverage(#{coverage_backend := otp_native_public, coverage_feedback := hit_count}) ->
    {error, native_public_requires_automatic_presence};
prepare_coverage(#{coverage_backend := none, coverage := automatic,
                   coverage_feedback := presence} = C) ->
    %% Experimental engine ceiling: selected targets are pinned, but no
    %% coverage artifact, snapshot or novelty state is created.
    check_target(C#{manifests => []});
prepare_coverage(#{coverage_backend := none}) ->
    {error, none_requires_automatic_presence};
prepare_coverage(#{coverage := manual} = C) -> check_target(C#{manifests => []});
prepare_coverage(#{coverage := automatic, coverage_backend := otp_native_public} = C) ->
    case efz_cov_native_public:preflight(maps:get(artifacts,C,[])) of
        {ok,Ms} -> check_target(C#{manifests=>Ms});
        Error -> Error
    end;
prepare_coverage(#{coverage := automatic} = C) ->
    case efz_instrument:preflight(maps:get(artifacts, C, [])) of
        {ok, Ms} -> case maps:get(coverage_backend, C) of
            bitmap -> case efz_coverage:check_capacity(Ms, maps:get(coverage_bitmap_bits, C)) of
                ok -> check_target(C#{manifests => Ms});
                Error -> Error
            end;
            _ -> check_target(C#{manifests => Ms})
        end;
        Error -> Error
    end;
prepare_coverage(_) -> {error, unsupported_coverage_mode}.
check_target(#{target := M, mutator := Mu} = C) ->
    case execution(C) of
      ok -> case target_callback(M,maps:get(mode,maps:get(execution,C))) of
        ok -> case callback(mutator, Mu, mutate, 2) of
            ok -> pin_target(C);
            Error -> Error
        end;
        Error -> Error
      end;
      Error -> Error
    end.

execution(#{execution:=#{mode:=isolated}=E}) when map_size(E)=:=1 -> ok;
execution(#{execution:=#{mode:=persistent_vm,state_policy:=accumulate}=E,
            coverage:=automatic,coverage_backend:=Backend}=C)
  when Backend=:=ets;Backend=:=ets_member ->
    Allowed=[mode,state_policy,target_init,max_journal_bytes,max_result_bytes,durability,
        max_iterations_per_epoch,max_epoch_ms,max_vm_memory_bytes,max_processes,
        max_ets_tables,max_ports,max_driver_mailbox],
    Unknown=maps:keys(E)--Allowed,
    MaxBytes=maps:get(max_journal_bytes,E,16777216),
    MaxSteps=maps:get(max_iterations_per_epoch,E,100000),
    MaxResult=maps:get(max_result_bytes,E,1048576),
    Durability=maps:get(durability,E,buffered),
    case {Unknown,is_integer(MaxBytes) andalso MaxBytes>=4096 andalso MaxBytes=<67108864,
          (MaxSteps=:=infinity orelse
              is_integer(MaxSteps) andalso MaxSteps>0 andalso MaxSteps=<1000000),
          is_integer(MaxResult) andalso MaxResult>=1024 andalso MaxResult=<8388608,
          lists:member(Durability,[buffered,fsynced]),
          valid_init(maps:get(target_init,E,#{}),0),
          valid_session_limits(E),
          maps:get(coverage_feedback,C)} of
        {[],true,true,true,true,true,true,Feedback} when Feedback=:=presence;Feedback=:=hit_count ->
            case {os:type(),os:find_executable("setsid"),os:find_executable("erl")} of
                {{unix,linux},Setsid,Erl} when is_list(Setsid),is_list(Erl)->ok;
                _->{error,persistent_target_runtime_unavailable}
            end;
        _ -> {error,invalid_persistent_execution}
    end;
execution(#{execution:=#{mode:=persistent_vm}}) ->
    {error,unsupported_persistent_execution_context};
execution(_) -> {error,invalid_execution_configuration}.

valid_session_limits(E) ->
    lists:all(fun({Key,Min,Max})->
        case maps:get(Key,E,infinity) of
            infinity->true;
            V->is_integer(V) andalso V>=Min andalso V=<Max
        end
    end,[{max_epoch_ms,1,3600000},{max_vm_memory_bytes,1048576,1099511627776},
         {max_processes,1,1000000},{max_ets_tables,1,1000000},
         {max_ports,0,1000000},{max_driver_mailbox,0,1000000}]).

valid_init(_,D) when D>4 -> false;
valid_init(V,_) when is_integer(V) -> V>=-9223372036854775808 andalso
    V=<9223372036854775807;
valid_init(V,_) when is_binary(V) -> byte_size(V)=<4096;
valid_init(V,_) when is_atom(V) -> true;
valid_init(V,D) when is_list(V) ->
    try length(V)=<256 andalso lists:all(fun(X)->valid_init(X,D+1) end,V)
    catch _:_ -> false end;
valid_init(V,D) when is_map(V) ->
    map_size(V)=<32 andalso lists:all(fun({K,X})->
        (is_atom(K) orelse is_binary(K) andalso byte_size(K)=<64) andalso
        valid_init(X,D+1) end,maps:to_list(V));
valid_init(_,_) -> false.

target_callback(M,isolated) -> callback(target,M,run,1);
target_callback(M,persistent_vm) ->
    case callback(target,M,run,1) of
        ok -> ok;
        _ -> case {callback(target,M,init_session,1),callback(target,M,handle_input,2),
                   callback(target,M,finish_session,1)} of
            {ok,ok,ok}->ok;
            _->{error,{missing_persistent_target_callbacks,M}}
        end
    end.

pin_target(#{target:=M,manifests:=Ms}=C) ->
    case efz_cov_integrity:selected(Ms) of
        {ok,Selected} -> case efz_cov_integrity:pin(M,Selected) of
            {ok,Pins} -> case efz_gleam_adapter:prepare(maps:get(gleam_layer,C),C#{execution_identities=>Pins}) of
                {ok,WithLayer}->prepare_corpus(WithLayer); Error->Error end;
            Error -> Error
        end;
        Error -> Error
    end.

prepare_corpus(#{corpus_dir := Dir0} = C) ->
    Dir = filename:absname(Dir0), Identity = efz_corpus_store:identity(C),
    Policy = maps:get(corpus_build_policy, C, reject),
    case efz_corpus_store:restore(Dir, Identity, Policy, maps:get(max_input_bytes,C)) of
        {ok, Rows, Diagnostics} ->
            %% Keep initial insertion order, then append saved contents in hash
            %% order. Integer IDs are assigned afresh by the corpus owner.
            Seeds = unique_inputs(maps:get(seeds, C) ++ [maps:get(input, R) || R <- Rows]),
            case Seeds of
                [] -> {error, {empty_persistent_corpus,Dir}};
                _ -> {ok, C#{seeds => Seeds, corpus_store => #{dir => Dir, identity => Identity,
                    max_input_bytes => maps:get(max_input_bytes,C),
                    build_policy => Policy, restored => Rows, restored_inputs => length(Rows),
                    diagnostics => Diagnostics}}}
            end;
        {error, Why} -> {error, {corpus_restore, Why}}
    end;
prepare_corpus(C) -> {ok, C}.
unique_inputs(Inputs) ->
    {_, Rev} = lists:foldl(fun(B, {Seen, Acc}) ->
        H = crypto:hash(sha256,B),
        case maps:is_key(H,Seen) of true->{Seen,Acc}; false->{Seen#{H=>true},[B|Acc]} end
    end, {#{},[]}, Inputs),
    lists:reverse(Rev).
callback(Kind, M, F, A) ->
    case code:ensure_loaded(M) of
        {module, M} -> case erlang:function_exported(M, F, A) of
            true -> ok;
            false -> {error, {missing_callback, Kind, M, F, A}}
        end;
        {error, Why} -> {error, {module_unavailable, Kind, M, Why}}
    end.
