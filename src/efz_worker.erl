-module(efz_worker).
-behaviour(gen_server).
-export([start_link/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

start_link(C) -> gen_server:start_link(?MODULE, C, []).
init(C) ->
    Builds = maps:from_list([{maps:get(module, M), maps:get(build_id, M)} || M <- maps:get(manifests, C)]),
    Schema = case maps:get(coverage_backend, C) of
        bitmap -> {ok, PreparedSchema} = efz_coverage:prepare_schema(
            maps:get(manifests, C), maps:get(coverage_bitmap_bits, C)), PreparedSchema;
        otp_native_public -> efz_coverage:prepare_native(maps:get(manifests,C));
        _ -> undefined
    end,
    C1 = case Schema of undefined -> C; _ -> C#{coverage_schema => Schema} end,
    ReuseMap = case Schema of
        undefined -> undefined;
        #{kind:=otp_native_line} -> undefined;
        _ -> efz_coverage:allocate_execution(Schema)
    end,
    Feedback = case Schema of
        undefined -> case maps:get(coverage_backend,C) of
            none -> efz_feedback:new(Builds,none);
            _ -> efz_feedback:new(Builds, maps:get(coverage_feedback, C))
        end;
        #{kind:=otp_native_line} -> efz_feedback:new(Builds,presence,Schema);
        _ -> efz_feedback:new(Builds, presence, Schema)
    end,
    ProfileFeedback=case maps:get(performance_profile,C) of
        true -> Feedback#{performance_profile=>true}; false -> Feedback
    end,
    case maps:find(random_seed, C) of {ok, Seed} -> _ = rand:seed(exsplus, Seed), ok; error -> ok end,
    ExecutorOptions = case maps:get(coverage_backend,C1) of
        otp_native_public -> reference;
        none -> reference;
        _ -> case maps:get(coverage_validation, C1) of
        per_execution -> reference;
        prepared ->
            {ok, Plan} = efz_cov_manifest:prepare(maps:get(coverage, C1), maps:get(manifests, C1)),
            (maps:with([runtime_oracles, coverage, coverage_backend, coverage_feedback,
                        performance_profile,
                        coverage_schema, max_input_bytes, execution_identities], C1))#{coverage_plan => Plan}
        end
    end,
    MutationState = case maps:get(mutation_mode,C) of
        random->undefined; staged->efz_mutation_plan:new(maps:get(mutation,C))
    end,
    Replay=maps:get(benchmark_replay_inputs,C,undefined),
    Feature0=efz_stability:new(maps:get(runtime_oracles,C1),
                {maps:get(coverage,C1),maps:get(coverage_backend,C1)}),
    Feature=case maps:get(mode,maps:get(execution,C1)) of
        persistent_vm->
            Seq=maps:get(sequence,maps:get(stability,maps:get(runtime_oracles,C1))),
            case maps:get(policy,Seq) of
                off->Feature0#{scope=>audited_sequence_steps,status=>disabled,
                    collection_status=>disabled};
                _->Feature0#{scope=>audited_sequence_steps,collection_status=>pending}
            end;
        isolated->Feature0
    end,
    Initial=C1#{monitor_index=>efz_monitor:prepare(C1),
            feature_stability=>Feature,
            history_seen=>#{},history_sensitivity=>#{comparisons=>0,changed=>0,
                samples=>[],tracked_inputs=>0},
            target_timing=>#{count=>0,roundtrip_total_us=>0,child_total_us=>0,
                roundtrip_samples=>[],child_samples=>[]},
            pending_seeds => case Replay of undefined -> efz_corpus:all(); _ -> [] end,
            replay_remaining=>Replay,
            feedback => ProfileFeedback,
            bitmap_reuse_map=>ReuseMap,bitmap_map_arms=>0,
            verification_used=>0,runtime_store=>efz_runtime_store:new(),runtime_checks=>[],runtime_checks_dropped=>0,
            iteration => 0, decisions => [], crash_groups => #{}, crash_order => [],
            executor_options => ExecutorOptions,
            phase => case Replay of undefined -> calibration; _ -> replay end,
            mutation_state=>MutationState,
            mutation_trace=>[],trace_count=>0,coverage_seen=>efz_coverage:new_global(),coverage_empty=>0,coverage_broken=>0,coverage_unstarted=>0,
            profile=>#{},input_size_buckets=>#{},input_bytes_total=>0,input_count=>0,
            calibration_started_at => erlang:monotonic_time(microsecond),
            coverage_idle=>efz_coverage_idle:new(maps:get(stop_after_no_new_coverage_seconds,C1))},
    case provider_init(Initial) of
        {ok,Ready} ->
            case preflight_enabled(Ready) of
                true ->
                    ok=efz_external_worker:ready(),
                    self() ! iterate,
                    {ok,Ready#{preflight_pending=>true}};
                false ->
                    case target_session_init(Ready) of
                        {ok,WithTarget}->
                            ok=efz_external_worker:ready(),
                            self() ! iterate,
                            {ok,WithTarget};
                        {error,Why}->{stop,{target_session_startup,Why}}
                    end
            end;
        {error,Reason} -> {stop,{mutation_provider_startup,Reason}}
    end.

preflight_enabled(#{execution:=#{mode:=persistent_vm},runtime_oracles:=P}) ->
    St=maps:get(stability,P),Seq=maps:get(sequence,St),
    maps:get(enabled,P) andalso maps:get(enabled,St) andalso
        maps:get(policy,Seq)=:=preflight_and_deferred;
preflight_enabled(_) -> false.

preflight_inputs(#{replay_remaining:=Inputs}) when is_list(Inputs) -> Inputs;
preflight_inputs(S) -> [maps:get(input,E)||E<-maps:get(pending_seeds,S,[])].

run_preflight(S) ->
    Coordinator=maps:get(coordinator,S),Worker=self(),
    Progress=fun(FS,Stats)->
        Coordinator!{feature_stability_progress,Worker,efz_stability:public(FS)},
        Coordinator!{target_audit_progress,Worker,Stats#{phase=>preflight}}
    end,
    case efz_sequence_audit:run_inputs(preflight_inputs(S),S,
            maps:get(feature_stability,S),maps:get(calibration_started_at,S),Progress) of
        {ok,FS,Stats}->S#{feature_stability=>FS,
            preflight_audit=>Stats#{phase=>preflight},target_audit=>Stats#{phase=>preflight},
            verification_used=>maps:get(calls,Stats)};
        {error,Why,FS,Stats}->S#{feature_stability=>FS,
            preflight_audit=>Stats#{phase=>preflight,error=>Why},
            target_audit=>Stats#{phase=>preflight,error=>Why}}
    end.

target_session_init(S=#{execution:=#{mode:=isolated}}) -> {ok,S};
target_session_init(S=#{execution:=#{mode:=persistent_vm}=E}) ->
    Normal=E#{max_iterations_per_epoch=>maps:get(max_iterations_per_epoch,E,100000)},
    case efz_sequence_journal:open(S#{execution=>Normal}) of
        {ok,Journal} ->
            case efz_target_session:open(S#{execution=>Normal}) of
                {ok,Session} ->
                    Info=efz_target_session:info(Session),
                    {ok,S#{execution=>Normal,target_session=>Session,
                        target_session_info=>Info,target_journal=>Journal}};
                {error,Why} ->
                    _=efz_sequence_journal:close(Journal,startup_failed),
                    {error,Why}
            end;
        {error,Why}->{error,Why}
    end.

handle_info(iterate, #{campaign_finished:=true}=S) -> {noreply,S};
handle_info(iterate, #{pending_mutation:=_}=S) -> {noreply,S};
handle_info(iterate,#{preflight_pending:=true}=S) ->
    Audited=run_preflight(S),
    case maps:get(status,maps:get(preflight_audit,Audited)) of
        stopped->finish(stopped_by_user,Audited#{preflight_pending=>false});
        partial->finish({infrastructure_failure,preflight_audit_failed},
            Audited#{preflight_pending=>false});
        _->case target_session_init(Audited#{preflight_pending=>false}) of
            {ok,WithTarget}->self()!iterate,{noreply,WithTarget};
            {error,Why}->infrastructure({target_session_startup,Why},Audited)
        end
    end;
handle_info(iterate,#{execution:=#{mode:=persistent_vm,max_iterations_per_epoch:=Max},
    target_journal:=#{step:=Step}}=S) when is_integer(Max),Step>=Max -> finish(epoch_limit,S);
handle_info(iterate, #{phase:=replay,replay_remaining:=[Input|Rest],iteration:=N}=S) ->
    execute(Input,#{id=>1},mutation,begin_iteration(S#{replay_remaining=>Rest,
                                                       iteration=>N+1}));
handle_info(iterate, #{phase:=replay,replay_remaining:=[]}=S) -> finish(completed,S);
handle_info(iterate, #{pending_seeds := [E | Rest]} = S) ->
    execute(maps:get(input, E), E, calibration, begin_iteration(S#{pending_seeds => Rest}));
handle_info(iterate, #{pending_seeds := [], phase := calibration} = S) ->
    case diagnostic(S) of
        #{status:=no_probes_observed}=D ->
            logger:warning("EFZ automatic coverage: calibration emitted no probes; mutation will continue. ~tp",[D]);
        _ -> ok
    end,
    self() ! iterate,
    {noreply, S#{phase => mutation, mutation_started_at => erlang:monotonic_time(microsecond),
        coverage_idle=>efz_coverage_idle:start(maps:get(coverage_idle,S),
            erlang:monotonic_time(millisecond))}};
handle_info(iterate, #{iteration := N, max_iterations := N} = S) -> finish(completed, S);
handle_info(iterate, #{phase:=mutation,coverage_idle:=disabled}=S) -> mutate_iteration(S);
handle_info(iterate, #{phase:=mutation}=S) ->
    case efz_coverage_idle:expired(maps:get(coverage_idle,S),erlang:monotonic_time(millisecond)) of
        true->finish({stopped,no_new_coverage},S);
        false->mutate_iteration(S)
    end;
handle_info({efz_mutation_reply,Ref,Result,RuntimeMeta},
        #{pending_mutation:=#{ref:=Ref}=Pending}=S)->
    provider_reply(Result,RuntimeMeta,Pending,S);
handle_info({efz_mutation_reply,_,_,_},S)->{noreply,S};
handle_info({efz_mutation_session_event,SessionRef,Runtime},
        #{provider_session:=#{ref:=SessionRef}}=S)->
    {noreply,provider_session_event(Runtime,S)};
handle_info({'DOWN',Monitor,process,Session,Why},
        #{provider_session:=#{monitor:=Monitor,pid:=Session}}=S)->
    case maps:is_key(pending_mutation,S) of
        true->{noreply,S};
        false->infrastructure({mutation_provider,{session_down,Why}},provider_worker_error(S))
    end;
handle_info({'DOWN',Monitor,process,Guardian,Why},
        #{pending_mutation:=#{monitor:=Monitor,guardian:=Guardian}=Pending}=S)->
    Cleared=provider_latency(mutation_elapsed(Pending),clear_pending_mutation(S)),
    Failed=provider_worker_error(Cleared),
    infrastructure({mutation_provider,{request_down,Why}},Failed);
handle_info(_, S) -> {noreply, S}.

mutate_iteration(#{mutation_mode:=staged}=S) -> staged_iteration(begin_iteration(S));
mutate_iteration(#{mutator := Mu, iteration := N} = S) ->
    S0=begin_iteration(S),Profile=maps:get(performance_profile,S0),
    {E,SelectUs}=efz_perf_profile:measure(Profile,fun efz_corpus:select/0),
    S1=efz_perf_profile:add_state(S0,corpus_select,SelectUs),
    {Mutation,MutationUs}=efz_perf_profile:measure(Profile,fun() ->
        try {ok,Mu:mutate(maps:get(input, E), #{iteration => N + 1, max_input_bytes => maps:get(max_input_bytes,S)})}
         catch Class:Reason->{error,{mutator,Class,Reason}} end
        end),
    S2=efz_perf_profile:add_state(S1,mutation,MutationUs),
    case Mutation of
        {ok,Input} when is_binary(Input)->execute(Input, E, mutation, S2#{iteration => N + 1});
        Bad->infrastructure(Bad,S2)
    end.

staged_iteration(S=#{mutation_state:=Plan}) ->
    Profile=maps:get(performance_profile,S),
    {Choice,MutationUs}=efz_perf_profile:measure(Profile,fun() ->
        try case maps:get(max_iterations,S) of
            infinity->efz_mutation_plan:next_continuous(Plan,efz_corpus:mutation_entries());
            _->efz_mutation_plan:next(Plan,efz_corpus:mutation_entries()) end
        catch Class:Reason->{error,{mutation_engine,Class,Reason},Plan} end
    end),
    S0=efz_perf_profile:add_state(S,mutation,MutationUs),
    staged_choice(Choice,S0).
staged_choice(Choice,S=#{iteration:=N})->
    case Choice of
        {candidate,Input,P,Next}->
            S0=provider_sync(S#{mutation_state=>Next}),
            Recipe=efz_recipe:make(P,Input,maps:get(mutation,S0),maps:get(builds,maps:get(feedback,S0))),
            S1=trace(Recipe,S0#{current_recipe=>Recipe,iteration=>N+1}),
            execute(Input,#{id=>maps:get(parent,P)},mutation,S1);
        {provider_request,Input,Request,P,Continuation,Next}->
            start_provider(Input,Request,P,Continuation,provider_sync(S#{mutation_state=>Next}));
        {skip,_,Next}->
            self()!iterate,
            S0=provider_sync(S#{mutation_state=>Next}),
            case maps:is_key(provider_stats,S0) of
                true->notify_context(undefined,S0),{noreply,maps:remove(failure_context,S0)};
                false->{noreply,S0}
            end;
        {done,idle_budget_exhausted,Next}->finish({mutation_stopped,idle_budget_exhausted},provider_sync(S#{mutation_state=>Next}));
        {done,Why,Next}->finish({mutation_exhausted,Why},provider_sync(S#{mutation_state=>Next}));
        {error,Why,Next}->infrastructure(Why,provider_sync(S#{mutation_state=>Next}))
    end.

provider_init(S)->
    case provider_configuration(S) of
        native->{ok,S};
        P when is_map(P)->
            Stats=#{latency_us=>[],latency_total_us=>0,
                latency_samples_dropped=>0,core_us=>[],core_total_us=>0,
                core_samples_dropped=>0,discoveries=>#{native=>0,erlamsa=>0},
                retained=>#{native=>0,erlamsa=>0},phase_us=>#{},
                byte_totals=>#{},
                phase_samples_dropped=>#{},session=>#{state=>disabled,
                    vm_starts=>0,restarts=>0,completed_requests=>0,
                    startup_samples=>[],request_samples=>[],recycle_samples=>[],
                    recycle_startup_samples=>[],recycle_cleanup_samples=>[]}},
            Prepared=provider_sync(S#{provider_stats=>Stats}),
            case maps:get(transport,P,disposable) of
                persistent ->
                    case efz_mutation_session:open(self(),P) of
                        {ok,Pid,SessionRef,Runtime} ->
                            Monitor=erlang:monitor(process,Pid),
                            Session=#{pid=>Pid,ref=>SessionRef,monitor=>Monitor},
                            {ok,provider_session_event(Runtime#{type=>startup},
                                Prepared#{provider_session=>Session})};
                        {error,Reason} -> {error,Reason}
                    end;
                disposable -> {ok,provider_session_event(#{type=>disabled},Prepared)}
            end
    end.
provider_configuration(S)->maps:get(provider,maps:get(mutation,S,#{}),native).
provider_sync(#{mutation_state:=#{provider_counts:=Counts},provider_stats:=Stats}=S)->
    S#{provider_stats=>maps:merge(Stats,Counts)};
provider_sync(S)->S.

provider_session_event(#{type:=Type}=Runtime,#{provider_stats:=Stats}=S)->
    Session0=maps:get(session,Stats,#{}),
    Session=case Type of
        startup->Session0#{state=>ready,
            vm_starts=>maps:get(vm_starts,Runtime,maps:get(vm_starts,Session0,0)),
            restarts=>maps:get(restarts,Runtime,maps:get(restarts,Session0,0)),
            startup_samples=>bounded_metric(maps:get(worker_startup_us,Runtime,0),
                                            maps:get(startup_samples,Session0,[]),128)};
        recycle->Session0#{state=>ready,
            vm_starts=>maps:get(vm_starts,Runtime,maps:get(vm_starts,Session0,0)),
            restarts=>maps:get(restarts,Runtime,maps:get(restarts,Session0,0)),
            startup_samples=>bounded_metric(maps:get(worker_startup_us,Runtime,0),
                                            maps:get(startup_samples,Session0,[]),128),
            recycle_startup_samples=>bounded_metric(maps:get(worker_startup_us,Runtime,0),
                                            maps:get(recycle_startup_samples,Session0,[]),128),
            recycle_cleanup_samples=>bounded_metric(maps:get(recycle_cleanup_us,Runtime,0),
                                            maps:get(recycle_cleanup_samples,Session0,[]),128)};
        down->Session0#{state=>down,
            cleanup_confirmed=>maps:get(cleanup_confirmed,Runtime,false)};
        _->Session0
    end,
    S#{provider_stats=>Stats#{session=>Session}};
provider_session_event(_,S)->S.

bounded_metric(Value,Values,Maximum) when is_integer(Value),Value>=0,length(Values)<Maximum->
    [Value|Values];
bounded_metric(_,Values,_)->Values.
start_provider(Input,Request,P,Continuation,S)->
    Context=#{phase=>mutation_provider,input=>Input,input_hash=>crypto:hash(sha256,Input),
        parent=>maps:get(parent,P),provider=>maps:get(provider,P),request=>Request},
    Prepared=S#{failure_context=>Context},notify_context(Context,Prepared),
    Started=erlang:monotonic_time(microsecond),
    Provider=provider_configuration(S),
    case maps:get(transport,Provider,disposable) of
        persistent -> start_persistent_provider(Input,Request,Continuation,Provider,Prepared,Started);
        _ -> start_disposable_provider(Input,Request,Continuation,Provider,Prepared,Started)
    end.

start_disposable_provider(Input,Request,Continuation,Provider,Prepared,Started)->
    StartedRequest=try efz_mutation_request:start(self(),Input,Request,Provider)
        catch Class:Why->{error,{Class,Why}} end,
    case StartedRequest of
        {ok,Guardian,Ref} when is_pid(Guardian),is_reference(Ref)->
            Monitor=monitor(process,Guardian),
            {noreply,Prepared#{pending_mutation=>#{guardian=>Guardian,ref=>Ref,
                monitor=>Monitor,continuation=>Continuation,started_at=>Started,
                transport=>disposable}}};
        Bad->infrastructure({mutation_provider,{request_start,Bad}},provider_worker_error(
            provider_latency(max(0,erlang:monotonic_time(microsecond)-Started),Prepared)))
    end.

start_persistent_provider(Input,Request,Continuation,_Provider,Prepared,Started)->
    case maps:get(provider_session,Prepared,undefined) of
        #{pid:=SessionPid,ref:=SessionRef} ->
            Timeout=maps:get(timeout,provider_configuration(Prepared),1000),
            StartedRequest=try efz_mutation_session:submit(SessionPid,SessionRef,
                self(),Input,Request,Timeout)
                catch Class:Why->{error,{Class,Why}} end,
            case StartedRequest of
                {ok,Ref} when is_reference(Ref)->
                    Monitor=monitor(process,SessionPid),
                    {noreply,Prepared#{pending_mutation=>#{guardian=>SessionPid,
                        session_ref=>SessionRef,ref=>Ref,monitor=>Monitor,
                        continuation=>Continuation,started_at=>Started,
                        transport=>persistent}}};
                Bad->infrastructure({mutation_provider,{request_start,Bad}},
                    provider_worker_error(provider_latency(max(0,
                        erlang:monotonic_time(microsecond)-Started),Prepared)))
            end;
        _ -> infrastructure({mutation_provider,missing_persistent_session},
                provider_worker_error(Prepared))
    end.
clear_pending_mutation(#{pending_mutation:=#{monitor:=Monitor}}=S)->
    demonitor(Monitor,[flush]),maps:remove(pending_mutation,S).
provider_reply(Result,RuntimeMeta,Pending,S)->
    Cleared=clear_pending_mutation(S),
    Elapsed=mutation_elapsed(Pending),
    Context=(maps:get(failure_context,Cleared))#{provider_result=>Result,provider_runtime=>RuntimeMeta},
    WithContext=Cleared#{failure_context=>Context},notify_context(Context,WithContext),
    S0=provider_timing_latency(RuntimeMeta,provider_core_latency(RuntimeMeta,
        provider_latency(Elapsed,efz_perf_profile:add_state(WithContext,mutation,Elapsed)))),
    S00=provider_request_session_stats(RuntimeMeta,S0),
    Plan=maps:get(mutation_state,S00),
    Choice=try efz_mutation_plan:complete_provider(Result,RuntimeMeta,
            maps:get(continuation,Pending),Plan)
        catch Class:Why->{error,{mutation_provider,{completion,Class,Why}},provider_failed_plan(Plan)} end,
    case maps:get(provider_stopping,S00,false) of
        true->provider_stopped(Choice,S00);
        false->case Result of
            cancelled->infrastructure({mutation_provider,unexpected_cancellation},provider_worker_error(S00));
            _->staged_choice(Choice,S00)
        end
    end.
mutation_elapsed(Pending)->max(0,erlang:monotonic_time(microsecond)-maps:get(started_at,Pending)).
provider_stopped(Choice,S)->
    Next=element(tuple_size(Choice),Choice),
    S0=provider_sync(S#{mutation_state=>Next}),
    case Choice of
        {error,Why,_}->infrastructure(Why,S0);
        _->case maps:find(provider_stop_error,S0) of
            {ok,Why}->infrastructure({mutation_provider,{cancel,Why}},provider_worker_error(S0));
            error->finish(stopped_by_user,S0)
        end
    end.
provider_latency(Elapsed,#{provider_stats:=Stats}=S)->
    Samples=maps:get(latency_us,Stats),
    New=Stats#{latency_total_us=>maps:get(latency_total_us,Stats)+Elapsed},
    case length(Samples)<1024 of
        true->S#{provider_stats=>New#{latency_us=>[Elapsed|Samples]}};
        false->S#{provider_stats=>New#{latency_samples_dropped=>maps:get(latency_samples_dropped,Stats)+1}}
    end.
%% Child-reported generation time excludes VM startup, transport and cleanup.
%% Keep independently bounded samples for generation and full request latency.
provider_core_latency(#{core_us:=CoreUs},#{provider_stats:=Stats}=S)
  when is_integer(CoreUs),CoreUs>=0,CoreUs<(1 bsl 63)->
    Samples=maps:get(core_us,Stats),
    Next=Stats#{core_total_us=>maps:get(core_total_us,Stats)+CoreUs},
    case length(Samples)<1024 of
        true->S#{provider_stats=>Next#{core_us=>[CoreUs|Samples]}};
        false->S#{provider_stats=>Next#{core_samples_dropped=>maps:get(core_samples_dropped,Stats)+1}}
    end;
provider_core_latency(_,S)->S.

provider_timing_latency(Runtime,#{provider_stats:=Stats}=S)->
    Keys=[request_total_us,worker_startup_us,handshake_prepare_us,
        handshake_identity_check_us,handshake_core_prepare_us,handshake_decode_us,
        identity_check_us,direct_core_mutation_us,
        request_validation_us,result_validation_us,request_decode_us,
        provider_encode_us,parent_encode_us,parent_send_us,parent_decode_us,
        cleanup_us],
    {Samples,Dropped}=lists:foldl(fun(Key,{Acc,Drop}) ->
        case maps:get(Key,Runtime,undefined) of
            Value when is_integer(Value),Value>=0 ->
                Values=maps:get(Key,Acc,[]),
                case length(Values)<1024 of
                    true->{Acc#{Key=>[Value|Values]},Drop};
                    false->{Acc,Drop#{Key=>maps:get(Key,Drop,0)+1}}
                end;
            _->{Acc,Drop}
        end
    end,{maps:get(phase_us,Stats,#{}),maps:get(phase_samples_dropped,Stats,#{})},Keys),
    ByteKeys=[input_bytes,output_bytes,request_frame_bytes,response_frame_bytes],
    ByteTotals=lists:foldl(fun(Key,Acc)->
        case maps:get(Key,Runtime,undefined) of
            Value when is_integer(Value),Value>=0->
                Acc#{Key=>maps:get(Key,Acc,0)+Value};
            _->Acc
        end
    end,maps:get(byte_totals,Stats,#{}),ByteKeys),
    Session0=maps:get(session,Stats,#{}),
    Session=maps:merge(Session0,maps:with([vm_starts,restarts,cleanup_confirmed],Runtime)),
    S#{provider_stats=>Stats#{phase_us=>Samples,byte_totals=>ByteTotals,
                              phase_samples_dropped=>Dropped,
                              session=>Session}}.

provider_request_session_stats(#{vm_start_number:=Starts,requests_per_vm:=PerVm}=Runtime,
        #{provider_stats:=Stats}=S)->
    Session0=maps:get(session,Stats,#{}),
    Samples=maps:get(request_samples,Session0,[]),
    Session=Session0#{state=>ready,vm_starts=>Starts,
        restarts=>max(0,Starts-1),completed_requests=>maps:get(completed_requests,Session0,0)+1,
        requests_this_vm=>PerVm,request_samples=>bounded_runtime(Runtime,Samples,1024)},
    S#{provider_stats=>Stats#{session=>Session}};
provider_request_session_stats(_,S)->S.

bounded_runtime(Value,Values,Maximum) when length(Values)<Maximum->[Value|Values];
bounded_runtime(_,Values,_)->Values.

provider_worker_error(#{mutation_state:=#{provider_counts:=Counts}=Plan}=S)->
    provider_sync(S#{mutation_state=>Plan#{provider_counts=>Counts#{errors=>maps:get(errors,Counts)+1}}}).
provider_failed_plan(#{provider_counts:=Counts}=Plan)->
    Plan#{provider_counts=>Counts#{errors=>maps:get(errors,Counts)+1}}.
infrastructure(Why,S)->notify_context(maps:get(failure_context,S,undefined),S),
    Primary=efz_stats:failure(Why),finish({infrastructure_failure,Primary},S).
trace(R,S=#{trace_count:=N,mutation:=C,mutation_trace:=Ts})->
    case N<maps:get(trace_limit,C) of true->S#{trace_count=>N+1,mutation_trace=>[R|Ts]};false->S end.

execute(Input, Parent, Phase, S) ->
    case efz_external_worker:quarantined(Input) of
        true->self()!iterate,{noreply,S};false->execute_allowed(Input,Parent,Phase,S)
    end.
execute_allowed(Input, Parent, Phase, S) ->
    Profile=maps:get(performance_profile,S),
    {Prepared,PrepUs}=efz_perf_profile:measure(Profile,fun() ->
    Context = #{input=>Input,input_hash=>crypto:hash(sha256,Input),parent=>maps:get(id,Parent),phase=>Phase},
    WithRecipe = case maps:find(current_recipe,S) of {ok,R}->Context#{recipe=>R};error->Context end,
    S1 = S#{failure_context=>WithRecipe},
    notify_context(WithRecipe,S1),
    {efz_input:check(Input,maps:get(max_input_bytes,S),Phase),S1}
    end),
    {Check,PreparedS}=Prepared,
    S2=efz_perf_profile:add_state(PreparedS,input_preparation,PrepUs),
    case Check of
        ok -> execute_checked(Input,Parent,Phase,S2);
        {error,Why} -> infrastructure(Why,S2)
    end.
executor_reference_options(S)->maps:with([runtime_oracles,coverage,coverage_backend,coverage_feedback,
    performance_profile,
    coverage_schema,max_input_bytes,execution_identities,manifests],S).
execute_checked(Input,Parent,Phase,S0) ->
    case target_dispatch(Input,Parent,Phase,S0) of
        {ok,Ready}->execute_checked_run(Input,Parent,Phase,Ready);
        {error,journal_limit}->finish(journal_limit,S0);
        {error,Why}->infrastructure({sequence_journal,Why},S0)
    end.
target_dispatch(_,_,_,S=#{execution:=#{mode:=isolated}}) -> {ok,S};
target_dispatch(Input,Parent,Phase,S=#{target_journal:=J}) ->
    case efz_sequence_journal:dispatch(J,Input,
            #{phase=>Phase,parent=>maps:get(id,Parent),
              recipe=>maps:get(current_recipe,S,undefined)}) of
        {ok,Next}->
            Sequence=#{epoch=>maps:get(epoch,J),step=>maps:get(step,Next),
                prefix_sha256=>maps:get(prefix,J),journal=>maps:get(path,J)},
            Context=maps:get(failure_context,S,#{}),
            {ok,S#{target_journal=>Next,sequence_context=>Sequence,
                failure_context=>Context#{sequence=>Sequence}}};
        Error->Error
    end.
execute_checked_run(Input, Parent, Phase, S0 = #{target := M, timeout := T, feedback := F}) ->
    Options0 = case maps:get(executor_options, S0) of reference -> executor_reference_options(S0); Prepared -> Prepared end,
    Options=case maps:get(bitmap_reuse_map,S0) of
        undefined -> Options0;
        Map -> Options0#{coverage_reuse_map=>Map,
            coverage_compact=>not maps:get(enabled,maps:get(runtime_oracles,S0))}
    end,
    Profile=maps:get(performance_profile,S0),
    {Result,ExecutorUs}=efz_perf_profile:measure(Profile,fun() ->
        run_target(M,Input,T,Options#{execution_origin=>Phase,
            execution_recipe=>maps:get(current_recipe,S0,undefined)},S0) end),
    SJournal=target_completed(Input,Result,S0),
    case maps:find(journal_error,SJournal) of
        {ok,Why}->infrastructure({sequence_journal,Why},SJournal);
        error->execute_observed(Input,Parent,Phase,Result,F,Profile,ExecutorUs,SJournal)
    end.
execute_observed(Input,Parent,Phase,Result,F,Profile,ExecutorUs,SJournal) ->
    SExec=efz_perf_profile:add_state(SJournal,executor,ExecutorUs),
    SProfile=case maps:find(performance_profile,Result) of
        {ok,Times} when Profile ->
            WithTimes=maps:fold(fun(K,V,Acc)->
                efz_perf_profile:add_state(Acc,K,V) end,SExec,Times),
            efz_perf_profile:add_state(WithTimes,executor_outer_us,
                max(0,ExecutorUs-maps:get(guardian_total_us,Times,0)));
        _ -> SExec
    end,
    SInput=case Profile of
        true -> SProfile#{profile_input_bucket=>input_bucket(byte_size(Input)),
                          profile_input_bytes=>byte_size(Input),
                          profile_target_us=>maps:get(target_us,maps:get(performance_profile,Result,#{}),0)};
        false -> SProfile
    end,
    runtime_stats(Result),
    Arms=maps:get(bitmap_map_arms,SInput)+case maps:get(bitmap_map_armed,Result,false) of true->1;false->0 end,
    S = observed(Result,SInput#{bitmap_map_arms=>Arms,
        failure_context=>(maps:get(failure_context,SJournal))#{result=>public_result(Result)}}),
    notify_context(maps:get(failure_context,S),S),
    Outcome=finish_iteration(execute_result(Input, Parent, Phase, Result, F, S)),
    case {maps:get(mode,maps:get(execution,S)),
          maps:get(runner_reusable,Result,true),Outcome} of
        {persistent_vm,false,{noreply,Next}} ->
            finish(target_epoch_terminated,Next#{epoch_end_outcome=>maps:get(outcome,Result),
                epoch_end_reason=>maps:get(epoch_limit_reason,Result,none)});
        _ -> Outcome
    end.
run_target(M,Input,T,Options,#{execution:=#{mode:=isolated}}) ->
    efz_executor:run(M,Input,T,Options);
run_target(_M,Input,T,Options,#{target_session:=Session}=S) ->
    efz_external_worker:execution(Input,T,Options,fun()->
        case efz_target_session:run(Session,Input,T) of
            {ok,R}->R;
            {error,Why}->#{execution_ref=>make_ref(),outcome=>{infrastructure,Why},
                coverage=>[],coverage_status=>{error,Why},
                coverage_observation=>efz_cov_integrity:observation([],{error,Why},[]),
                builds=>maps:get(builds,maps:get(feedback,S)),elapsed_us=>0,
                runner_reusable=>false,cleanup=>#{status=>epoch_retired}}
        end
    end).
target_completed(_,_,S=#{execution:=#{mode:=isolated}}) -> S;
target_completed(Input,R,S=#{target_journal:=J,sequence_context:=#{step:=Step}}) ->
    case efz_sequence_journal:completed(J,Step,R) of
        {ok,Next}->history_record(Input,R,target_timing_record(R,S#{target_journal=>Next,
            target_session_info=>maps:merge(maps:get(target_session_info,S,#{}),
                #{step=>Step,os_pid=>maps:get(os_pid,R,undefined),
                  driver=>maps:get(driver,R,undefined),
                  cleanup=>maps:get(cleanup,R,#{})})}));
        {error,Why}->S#{journal_error=>Why}
    end.

target_timing_record(R,S) ->
    T=maps:get(target_timing,S),N=maps:get(count,T),
    Roundtrip=maps:get(target_vm_elapsed_us,R,maps:get(elapsed_us,R,0)),
    Child=maps:get(elapsed_us,R,0),
    WithSample=case N<1024 of
        true->T#{roundtrip_samples=>[Roundtrip|maps:get(roundtrip_samples,T)],
            child_samples=>[Child|maps:get(child_samples,T)]};
        false->T end,
    S#{target_timing=>WithSample#{count=>N+1,
        roundtrip_total_us=>maps:get(roundtrip_total_us,T)+Roundtrip,
        child_total_us=>maps:get(child_total_us,T)+Child}}.

target_timing_public(T) ->
    RS=lists:sort(maps:get(roundtrip_samples,T)),
    CS=lists:sort(maps:get(child_samples,T)),
    (maps:without([roundtrip_samples,child_samples],T))#{
        sample_count=>length(RS),roundtrip_p50_us=>quantile(RS,50),
        roundtrip_p95_us=>quantile(RS,95),child_p50_us=>quantile(CS,50),
        child_p95_us=>quantile(CS,95)}.
quantile([],_) -> null;
quantile(Sorted,P) -> lists:nth(1+(length(Sorted)-1)*P div 100,Sorted).

history_record(Input,R,S) ->
    case efz_stability:usable(R) of
        false->S;
        true ->
            Hash=crypto:hash(sha256,Input),
            #{step:=Step,prefix_sha256:=Prefix}=maps:get(sequence_context,S),
            Outcome=efz_stability:outcome(maps:get(outcome,R)),
            Return=case maps:get(outcome,R) of
                {ok,V}->efz_stability:bounded_return(V);
                _->not_compared end,
            Current=#{step=>Step,prefix=>Prefix,
                coverage=>lists:usort(maps:get(coverage,R)),
                outcome=>Outcome,return=>Return},
            Seen=maps:get(history_seen,S),Summary=maps:get(history_sensitivity,S),
            case maps:find(Hash,Seen) of
                {ok,First=#{prefix:=Previous}} when Previous=/=Prefix ->
                    CoverChange=maps:get(coverage,First)=/=maps:get(coverage,Current),
                    OutcomeChange=maps:get(outcome,First)=/=Outcome,
                    ReturnChange=maps:get(return,First)=/=Return,
                    Changed=CoverChange orelse OutcomeChange orelse ReturnChange,
                    Examples=maps:get(samples,Summary),
                    Sample=#{input_sha256=>Hash,first_step=>maps:get(step,First),
                        current_step=>Step,first_prefix=>Previous,current_prefix=>Prefix,
                        coverage_changed=>CoverChange,outcome_changed=>OutcomeChange,
                        return_changed=>ReturnChange},
                    WithExamples=case Changed andalso length(Examples)<16 of
                        true->[Sample|Examples];false->Examples end,
                    S#{history_sensitivity=>Summary#{comparisons=>maps:get(comparisons,Summary)+1,
                        changed=>maps:get(changed,Summary)+case Changed of true->1;false->0 end,
                        samples=>WithExamples}};
                error when map_size(Seen)<128 ->
                    S#{history_seen=>Seen#{Hash=>Current},
                        history_sensitivity=>Summary#{tracked_inputs=>map_size(Seen)+1}};
                _->S
            end
    end.
execute_result(Input, Parent, Phase, Result, F, S) ->
    efz_stats:inc(case Phase of calibration -> calibrations; mutation -> executions end),
    Profile=maps:get(performance_profile,S),
    {Evaluation,FeedbackUs}=efz_perf_profile:measure(Profile,
        fun()->efz_feedback:evaluate(F, Result, Phase) end),
    S1=efz_perf_profile:add_state(S,feedback,FeedbackUs),
    case Evaluation of
        {error, Why} ->
            infrastructure(Why,diagnostic_failure_context(Result,S1));
        {ok, F1, Decision} ->
            SFeedback=case {Profile,maps:get(outcome,Result),maps:find(profile_last,F1)} of
                {true,{ok,_},{ok,Times}} -> maps:fold(fun(K,V,Acc)->
                    efz_perf_profile:add_state(Acc,K,V) end,S1,Times);
                _ -> S1
            end,
            Meta = Decision#{parent => maps:get(id, Parent), execution_ref => maps:get(execution_ref, Result),
                             input_id => crypto:hash(sha256, Input), builds => maps:get(builds, Result),
                             phase => Phase, origin => Phase, outcome => maps:get(outcome, Result),
                             execution_identities=>maps:get(execution_identities,SFeedback),
                             coverage_observation=>maps:get(coverage_observation,Result,#{})},
            MetaWithSequence=case maps:find(sequence_context,SFeedback) of
                {ok,Sequence}->Meta#{sequence=>Sequence};
                error->Meta
            end,
            WithMutation=case {Phase,maps:find(current_recipe,SFeedback)} of
                {mutation,{ok,Recipe}}->MetaWithSequence#{mutation=>Recipe};
                _->MetaWithSequence
            end,
            Idle=case {Phase,maps:get(coverage_idle,SFeedback)} of
                {mutation,disabled}->disabled;
                {calibration,Current}->Current;
                {mutation,Current}->efz_coverage_idle:observe(Current,
                    maps:get(new_probes,Decision,[]),
                    {erlang:monotonic_time(millisecond),maps:get(iteration,SFeedback)})
            end,
            semantic_result(Input,Result,WithMutation,F1,SFeedback#{coverage_idle=>Idle},Profile)
    end.

semantic_result(Input,Result,Meta,F1,S,Profile) ->
    case semantic_callbacks(Input,Result,Meta,S) of
        {error,Why,SFailed}->infrastructure(Why,SFailed);
        {ok,WithSemantic,SFeedback}->
            {RetentionData,CorpusUs}=efz_perf_profile:measure(Profile,
                fun()->case maps:get(phase,SFeedback) of
                    replay -> {WithSemantic,0};
                    _ -> retain_layer(Input,WithSemantic,Profile,SFeedback)
                end end),
            {Retention,StoreUs}=RetentionData,
            S2=efz_perf_profile:add_state(
                efz_perf_profile:add_state(SFeedback,corpus_decision,CorpusUs),
                corpus_store,StoreUs),
            case Retention of
                {error, Why} ->
                    FailureState=diagnostic_failure_context(Result,S2),
                    infrastructure(Why,FailureState#{failure_context=>
                        (maps:get(failure_context,FailureState))#{metadata=>WithSemantic}});
                Meta1 -> accepted(Input, Result, Meta1, F1, provider_admission(Meta1,S2))
            end
    end.

%% Off path creates no semantic state and performs no callback or random draw.
semantic_callbacks(_,_,Meta,#{gleam_layer:=false}=S)->{ok,Meta,S};
semantic_callbacks(Input,Result,Meta,S=#{gleam_layer:=P}) ->
    %% Persist real target failures first, independently of layer/admission.
    Public=public_result(Result),
    Outcome=maps:get(outcome,Public),
    TargetCounted=case Outcome of
        {timeout,_}->layer_count(target_timeouts,S);
        {crash,_,_,_}->layer_count(target_exceptions,S);
        {exit,_}->layer_count(target_exceptions,S);
        _->S end,
    Counted=lists:foldl(fun layer_count/2,TargetCounted,
        efz_qs_legacy:outcome_counters(P,Outcome)),
    case record_failure(Input,Public,Meta,Counted) of
        {error,Why,S1}->{error,Why,S1};
        {ok,S1}->semantic_observe(Input,Public,Meta,S1#{target_failure_recorded=>true},P)
    end.
semantic_observe(Input,Result,Meta,S,P) ->
    {Observation,Cost}=timed(fun()->case maps:get(feedback,P) of
        disabled->{ok,[]};
        _->efz_gleam_adapter:observe(Input,maps:get(outcome,Result),efz_gleam_adapter:limits(P))
    end end),
    S0=case maps:get(feedback,P) of disabled->S;_->layer_count(observer_calls,layer_time(observer_us,Cost,S)) end,
    case Observation of
        {ok,Fs}->semantic_oracle(Input,Result,case maps:get(feedback,P) of
            disabled->Meta;_->Meta#{semantic=>efz_semantic:metadata(Fs)} end,S0,P);
        {skip,Why}->semantic_oracle(Input,Result,Meta#{semantic_observation=>{skipped,Why}},layer_count(observer_skipped,S0),P);
        {error,Why}->{error,{semantic_layer_error,Why},layer_count(layer_errors,S0)}
    end.
semantic_oracle(_,_,Meta,S,#{oracle:=disabled})->{ok,Meta,S};
semantic_oracle(Input,Result,Meta,S,P) ->
    Used=maps:get(oracle_used,S,0),
    case Used>=maps:get(oracle_budget,P) of
        true->{ok,Meta#{oracle=>{inconclusive,budget}},layer_count(oracle_skipped,S)};
        false ->
            {Check,Cost}=timed(fun()->efz_gleam_adapter:oracle(Input,maps:get(outcome,Result),efz_gleam_adapter:limits(P)) end),
            S0=layer_count(oracle_checks,layer_time(oracle_us,Cost,S#{oracle_used=>Used+1})),
            case Check of
                {error,Why}->{error,{semantic_layer_error,Why},layer_count(layer_errors,S0)};
                {fail,{Property,PropertyVersion}} ->
                    FindingMeta0=Meta#{finding_kind=>oracle_failure,property=>{Property,PropertyVersion},
                        gleam_layer=>P,adapter_identity=>efz_gleam_adapter:identity(P),
                        target_original_outcome=>maps:get(outcome,Result)},
                    FindingMeta=case maps:get(legacy_qs,P,false) of
                        true->FindingMeta0#{layer_versions=>efz_gleam_adapter:versions()};false->FindingMeta0 end,
                    Finding=Result#{outcome=>{crash,oracle_failure,{Property,PropertyVersion},[]}},
                    case record_failure(Input,Finding,FindingMeta,S0) of
                        {ok,S1}->{ok,Meta#{oracle=>Check},layer_count(oracle_failures,S1)};
                        {error,Why,S1}->{error,Why,S1}
                    end;
                {pass,_}->{ok,Meta#{oracle=>Check},layer_count(oracle_passes,S0)};
                {inconclusive,_}->{ok,Meta#{oracle=>Check},layer_count(oracle_inconclusive,S0)}
            end
    end.
timed(F)->Start=erlang:monotonic_time(microsecond),R=F(),{R,erlang:monotonic_time(microsecond)-Start}.
layer_count(K,S)->Cs=maps:get(gleam_stats,S,#{}),S#{gleam_stats=>Cs#{K=>maps:get(K,Cs,0)+1}}.
layer_time(K,V,S)->Cs=maps:get(gleam_stats,S,#{}),S#{gleam_stats=>Cs#{K=>maps:get(K,Cs,0)+V}}.
retain_layer(Input,Meta,Profile,#{gleam_layer:=#{feedback:=guided}}) ->
    case {maps:get(outcome,Meta),maps:find(semantic,Meta)} of
        {{ok,_},{ok,_}} ->
            Keep=lists:member(maps:get(retention_reason,Meta),[new_coverage,new_probe,new_hit_count]),
            {Admission,StoreUs}=efz_perf_profile:measure(Profile,fun()->
                efz_corpus:admit_semantic(Input,Meta,efz_semantic:features(Meta),Keep) end),
            R=case Admission of
                {ok,Id,M}->efz_stats:inc(discoveries),M#{corpus_id=>Id};
                {existing,Id,M}->case maps:get(phase,Meta) of
                    calibration->M#{corpus_id=>Id};_->M#{corpus_id=>Id,retention_reason=>
                        case Keep of true->existing_input;false->equivalent_coverage end} end;
                {rejected,M}->M;
                {error,Why}->{error,Why}
            end,
            {R,StoreUs};
        _ -> retain(Input,Meta,Profile)
    end;
retain_layer(Input,Meta,Profile,_)->retain(Input,Meta,Profile).

begin_iteration(#{performance_profile:=true}=S) ->
    S#{profile_iteration_start=>erlang:monotonic_time(microsecond),
       profile_iteration_totals=>maps:map(fun(_,V)->maps:get(total_us,V) end,
                                          maps:get(profile,S))};
begin_iteration(S) -> S.
finish_iteration({noreply,#{performance_profile:=true,profile_iteration_start:=Start}=S}) ->
    Total=erlang:monotonic_time(microsecond)-Start,
    Profile=maps:get(profile,S),
    Before=maps:get(profile_iteration_totals,S),
    Accounted=lists:sum([maps:get(total_us,maps:get(K,Profile,#{total_us=>0}))-
                         maps:get(K,Before,0) ||
        K <- [corpus_select,mutation,input_preparation,executor,feedback,corpus_decision]]),
    S1=efz_perf_profile:add_state(S,iteration_total,Total),
    S2=efz_perf_profile:add_state(S1,worker_unaccounted,max(0,Total-Accounted)),
    Bucket=maps:get(profile_input_bucket,S2),
    Buckets=maps:get(input_size_buckets,S2),
    Old=maps:get(Bucket,Buckets,#{count=>0,total_iteration_us=>0,total_target_us=>0}),
    New=Old#{count=>maps:get(count,Old)+1,
             total_iteration_us=>maps:get(total_iteration_us,Old)+Total,
             total_target_us=>maps:get(total_target_us,Old)+maps:get(profile_target_us,S2)},
    {noreply,S2#{input_size_buckets=>Buckets#{Bucket=>New},
                 input_bytes_total=>maps:get(input_bytes_total,S2)+maps:get(profile_input_bytes,S2),
                 input_count=>maps:get(input_count,S2)+1}};
finish_iteration(Other) -> Other.

input_bucket(N) when N=<64 -> '0_64';
input_bucket(N) when N=<256 -> '65_256';
input_bucket(N) when N=<1024 -> '257_1024';
input_bucket(N) when N=<4096 -> '1025_4096';
input_bucket(_) -> 'over_4096'.
accepted(Input, Result, Meta1, F1, S0) ->
    S=efz_monitor:record(Input,Result,Meta1,S0),
    case maps:get(target_failure_recorded,S,false) of
        true->runtime_check(Input,Result,Meta1,S#{feedback=>F1});
        false->case record_failure(Input, public_result(Result), Meta1, S#{feedback => F1}) of
        {error,Why,S1} -> infrastructure(Why,S1);
        {ok,S1} -> runtime_check(Input,Result,Meta1,S1)
        end
    end.
runtime_check(_,_,Meta,S=#{execution:=#{mode:=persistent_vm}}) ->
    accepted_success(Meta,S);
runtime_check(Input,Result,Meta,S=#{runtime_oracles:=#{enabled:=true}=P}) ->
    St=maps:get(stability,P),Cats=efz_runtime:categories(Result),
    Reason=maps:get(retention_reason,Meta),
    Key=case maps:get(phase,Meta) of
        calibration->seed_runs;
        mutation->case Reason of
            target_failure->failure_runs;
            new_hit_count->interesting_runs;
            _->case Cats--[descendant_activity] of
                [_|_]->suspicious_runs;
                []->case maps:get(new_probes,Meta,[]) of []->none;_->interesting_runs end
            end
        end
    end,
    Requested=case maps:get(enabled,St) andalso Key=/=none of true->maps:get(Key,St);false->1 end,
    efz_stats:add(verification_requested,Requested-1),
    Left=max(0,maps:get(max_extra_executions,St)-maps:get(verification_used,S)),
    Begin=erlang:monotonic_time(microsecond),
    Track=maps:get(enabled,St) andalso Key=/=none,
    SStart=case Track of true->feature_observe(Input,Result,Requested,S);
        false->S end,
    Rows=[efz_stability:snapshot(public_result(Result),P)],
    case verify(Input,Meta,min(Requested-1,Left),Rows,SStart#{feature_tracking=>Track,
            feature_requested=>Requested}) of
        {Status,All,S1}->
            Summary=efz_stability:summarize(All,Requested),
            efz_stats:add(verification_skipped,maps:get(skipped,Summary)),
            Admissible=[R||R<-All,maps:get(completed,R)],
            RuntimeCats=lists:usort(lists:append([maps:get(categories,maps:get(runtime,R),[])||R<-Admissible])),
            Categories=lists:usort(RuntimeCats++maps:get(categories,Summary)),
            Reproductions=maps:from_list([{C,length([ok||R<-Admissible,lists:member(C,maps:get(categories,maps:get(runtime,R),[]))])}||C<-RuntimeCats]),
            Check=Summary#{input_hash=>crypto:hash(sha256,Input),origin=>maps:get(phase,Meta),reproductions=>Reproductions,
                diagnostic_us=>erlang:monotonic_time(microsecond)-Begin},
            Collection=case {Status,maps:get(valid,Summary),maps:get(attempted,Summary),Requested,Left} of
                {_,_,A,R,L} when A<R,L<R-1->budget_exhausted;
                {ok,V,_,R,_} when V>=R->complete;
                _->partial
            end,
            SDone=case Track of true->feature_complete(S1,Requested,Collection);false->S1 end,
            S2=remember_check(Check,maps:without([feature_tracking,feature_requested],SDone)),
            Stored=save_runtime(Categories,Input,Result,Meta,Check,S2),
            efz_stats:add(runtime_diagnostic_us,erlang:monotonic_time(microsecond)-Begin),
            case Stored of
                {ok,S3}->case Status of ok->accepted_success(Meta,S3);{error,Why}->infrastructure(Why,S3) end;
                {error,Why,S3}->case Status of
                    ok->infrastructure(Why,S3);
                    {error,Primary}->infrastructure(Primary,S3#{runtime_storage_error=>Why}) end
            end
    end;
runtime_check(_,_,Meta,S)->accepted_success(Meta,S).
feature_observe(Input,R,Requested,S) ->
    Backend=maps:get(coverage_backend,S),
    Schema=maps:get(coverage_schema,S,undefined),
    SchemaId=case Schema of #{fingerprint:=F}->F;
        _->crypto:hash(sha256,term_to_binary({Backend,maps:get(builds,R,#{})},[deterministic])) end,
    InputId=crypto:hash(sha256,Input),
    Context=maps:with([target,timeout,coverage,coverage_backend,coverage_feedback,
        coverage_validation,execution_identities],S),
    ResultBuilds=maps:get(builds,R,undefined),
    GroupId=crypto:hash(sha256,term_to_binary({InputId,Context,SchemaId,ResultBuilds},[deterministic])),
    ExpectedBuilds=maps:from_list([{maps:get(module,M),maps:get(build_id,M)}||
        M<-maps:get(manifests,S,[])]),
    Features=case {ResultBuilds=:=ExpectedBuilds,efz_stability:usable(R)} of
        {false,_}->{invalid,build_mismatch};
        {_,false}->{invalid,feature_invalid_reason(R)};
        {true,true}->feature_points(R,Backend,Schema,SchemaId,
            maps:get(max_features_per_group,maps:get(feature_stability,S)))
    end,
    Elapsed=max(0,(erlang:monotonic_time(microsecond)-maps:get(calibration_started_at,S)) div 1000),
    FS=efz_stability:observe(maps:get(feature_stability,S),GroupId,InputId,
        maps:get(execution_ref,R,make_ref()),Requested,Features,Elapsed),
    feature_publish(S#{feature_stability=>FS}).

feature_invalid_reason(R) ->
    case efz_stability:failure(R) of
        {error,{runner_not_reusable,_}}->runner_not_reusable;
        {error,{coverage_failure,_}}->coverage_failure;
        {error,_}->execution_failure;
        ok->invalid_coverage_window
    end.

feature_points(R,bitmap,Schema,Id,Max) ->
    try bitmap_points(R,Schema,Id,Max) catch _:_->{invalid,damaged_full_coverage} end;
feature_points(R,otp_native_public,Schema,Id,Max) ->
    try case maps:find(coverage_native,R) of
        {ok,Bits}->case efz_coverage:native_count(Bits)=<Max of
            true->contextual_points({ok,efz_coverage:native_decode(Schema,Bits)},otp_native_public,Id);
            false->{limit,feature_limit} end;
        error->{invalid,missing_full_coverage} end
    catch _:_->{invalid,damaged_full_coverage} end;
feature_points(_,none,_,_,_) -> {unsupported,unsupported_backend};
feature_points(R,Backend,_,Id,Max) ->
    case maps:find(coverage,R) of
        {ok,Points} when is_list(Points),length(Points)=<Max->contextual_points({ok,Points},Backend,Id);
        {ok,Points} when is_list(Points)->{limit,feature_limit};
        _->{invalid,missing_full_coverage} end.
bitmap_points(R,Schema,Id,Max) ->
    Decoded=case maps:find(coverage_sealed,R) of
        {ok,Sealed}->case efz_coverage:sealed_count(Sealed) of
            {ok,N} when N=<Max->case efz_coverage:diagnostic_snapshot(Sealed) of
                {ok,Bits}->efz_coverage:decode_new(Schema,Bits);
                Error->Error end;
            {ok,_}->{limit,feature_limit};
            Error->Error end;
        error->case maps:find(coverage,R) of
            {ok,Points} when is_list(Points),length(Points)=<Max->{ok,Points};
            {ok,Points} when is_list(Points)->{limit,feature_limit};
            _->case maps:find(coverage_bits,R) of
                {ok,{efz_bitmap_snapshot,1,_,Bytes}=Bits}->case bit_count(Bytes,Max,0) of
                    limit->{limit,feature_limit};
                    _->efz_coverage:decode_new(Schema,Bits) end;
                error->{error,missing_full_coverage} end end
    end,
    case Decoded of {limit,feature_limit}->Decoded;_->contextual_points(Decoded,bitmap,Id) end.
bit_count(<<>>,_,N)->N;
bit_count(_,Max,N) when N>Max->limit;
bit_count(<<Byte,Rest/binary>>,Max,N)->bit_count(Rest,Max,N+ones(Byte,0)).
ones(0,N)->N;
ones(Byte,N)->ones(Byte band (Byte-1),N+1).
contextual_points({ok,Points},Backend,Id) when is_list(Points) ->
    {ok,[{Backend,Id,Point}||Point<-Points]};
contextual_points(_,_,_) -> {invalid,damaged_full_coverage}.

feature_complete(S,Requested,Collection) ->
    FS=efz_stability:complete(maps:get(feature_stability,S),Requested,Collection),
    feature_publish(S#{feature_stability=>FS}).
feature_publish(#{monitoring:=true,coordinator:=Coordinator,feature_stability:=FS}=S) ->
    %% Bound this optional progress stream if the coordinator is overloaded.
    %% Its next regular snapshot or final report still carries the latest value.
    ok=case process_info(Coordinator,message_queue_len) of
        {message_queue_len,N} when N<64 ->
            Coordinator!{feature_stability_progress,self(),efz_stability:public(FS)},ok;
        _->ok
    end,S;
feature_publish(S)->S.
verify(_,_,0,Rows,S)->{ok,lists:reverse(Rows),S};
verify(Input,Meta,N,Rows,S=#{runtime_oracles:=P,target:=M,timeout:=T})->
    case verification_stop_requested() of
        true->{ok,lists:reverse(Rows),S};
        false->verify_next(Input,Meta,N,Rows,S,P,M,T)
    end.
verification_stop_requested() ->
    receive {'$gen_cast',request_stop}=Message->self()!Message,true
    after 0->false end.
verify_next(Input,Meta,N,Rows,S,P,M,T)->
    O=case maps:get(executor_options,S) of reference->executor_reference_options(S);Prepared->Prepared end,
    VContext=(maps:get(failure_context,S))#{phase=>verification,origin=>verification},
    notify_context(maps:remove(result,VContext),S),
    R=efz_executor:run(M,Input,T,O#{execution_origin=>verification,
        execution_recipe=>maps:get(mutation,Meta,undefined)}),
    efz_stats:inc(verification_executions),
    efz_stats:add(verification_elapsed_us,maps:get(elapsed_us,R,0)),
    runtime_stats(R),
    S1a=S#{verification_used=>maps:get(verification_used,S)+1,
        failure_context=>VContext#{result=>public_result(R)}},
    S1=case maps:get(feature_tracking,S,false) of
        true->feature_observe(Input,R,maps:get(feature_requested,S),S1a);
        false->S1a end,
    notify_context(maps:get(failure_context,S1),S1),
    Next=[efz_stability:snapshot(public_result(R),P)|Rows],
    case efz_stability:failure(R) of
        {error,Why}->efz_stats:inc(verification_failed),{ {error,Why},lists:reverse(Next),
            S1#{failure_context=>(maps:get(failure_context,S1))#{origin=>verification,result=>R}}};
        ok->
            efz_stats:inc(verification_completed),
            case efz_stability:usable(R) of true->efz_stats:inc(verification_valid);false->ok end,
            VMeta=Meta#{origin=>verification,phase=>verification,outcome=>maps:get(outcome,R),
                execution_ref=>maps:get(execution_ref,R),new_probes=>[],retention_reason=>target_failure},
            SavedDecision=maps:get(crash_decision,S1,false),
            case record_failure(Input,public_result(R),VMeta,S1) of
                {ok,S2}->verify(Input,Meta,N-1,Next,S2#{crash_decision=>SavedDecision});
                {error,Why,S2}->{{error,Why},lists:reverse(Next),S2}
            end
    end.
runtime_stats(#{runtime_observations:=R})->
    case maps:get(sampling_status,R) of
        sampled->efz_stats:inc(runtime_sampled_executions);
        not_sampled->efz_stats:inc(runtime_missed_executions);
        disabled->ok end,
    efz_stats:add(runtime_sampling_us,maps:get(sampling_us,R)),
    efz_stats:add(runtime_max_buffer_bytes,maps:get(diagnostic_buffer_bytes,R));
runtime_stats(_)->ok.
remember_check(Check,S)->
    %% Summaries are bounded independently from disk. Probe arrays may be large;
    %% enforce byte quota before retaining them in the report.
    Limit=maps:get(max_total_metadata_bytes,maps:get(storage,maps:get(runtime_oracles,S))),
    Size=erlang:external_size(Check),Used=maps:get(runtime_report_bytes,S,0),
    case length(maps:get(runtime_checks,S))<128 andalso Used+Size=<Limit of
        true->S#{runtime_checks=>[Check|maps:get(runtime_checks,S)],runtime_report_bytes=>Used+Size};
        false->S#{runtime_checks_dropped=>maps:get(runtime_checks_dropped,S)+1}
    end.
save_runtime([],_,_,_,_,S)->{ok,S};
save_runtime([Cat|Rest],Input,Result,Meta,Check,S)->
    P=maps:get(runtime_oracles,S),
    #{harness:=HI}=maps:get(execution_identities,Result),
    Harness=(maps:with([beam_md5,attributes_sha256,build_id],HI))#{module=>atom_to_binary(maps:get(module,HI),utf8)},
    Origin=case lists:member(Cat,efz_runtime:categories(Result)) orelse
        lists:member(Cat,maps:get(categories,Check)) of true->maps:get(phase,Meta);false->verification end,
    Scope=case Cat of vm_memory_growth_suspected->vm_global;_->target_owned end,
    Record=#{coverage_mode=>maps:get(coverage,S),category=>Cat,scope=>Scope,origin=>Origin,harness=>Harness,
        target_builds=>efz_recipe:build_ids(maps:get(builds,Result)),policy=>P,
        max_input_bytes=>maps:get(max_input_bytes,S),timeout=>maps:get(timeout,S),
        original_outcome=>efz_runtime_store:portable(efz_stability:outcome(maps:get(outcome,Result))),
        evidence=>efz_runtime_store:portable(Check),mutation=>maps:get(mutation,Meta,undefined)},
    Dir=filename:join(filename:dirname(maps:get(crash_dir,S)),"runtime-findings"),
    case efz_runtime_store:save(Dir,Input,Record,maps:get(storage,P),maps:get(runtime_store,S)) of
        {ok,Store}->save_runtime(Rest,Input,Result,Meta,Check,S#{runtime_store=>Store});
        {error,Why}->{error,Why,S}
    end.
accepted_success(Meta1,S1) ->
    %% Bound report memory: retain decisions that explain calibration,
    %% retention/failure; equivalent repetitions counted in statistics.
    S2 = case maps:get(retention_reason, Meta1) of
        equivalent_coverage -> efz_stats:inc(rejections), S1;
        target_failure -> case maps:get(crash_decision,S1,false) of
            false->S1;
            Identity->S1#{decisions=>[maps:merge(decision_metadata(Meta1),Identity)|maps:get(decisions,S1)]}
        end;
        _ -> S1#{decisions => [decision_metadata(Meta1) | maps:get(decisions, S1)]}
    end,
    S3=case maps:get(max_iterations,S2) of
        infinity->Ds=maps:get(decisions,S2),case length(Ds)>1024 of
            true->S2#{decisions=>lists:sublist(Ds,1024),decisions_dropped=>maps:get(decisions_dropped,S2,0)+1};
            false->S2 end;
        _->S2 end,
    notify_context(undefined,S3),
    self() ! iterate,
    {noreply, maps:without([current_recipe,failure_context,crash_decision,target_failure_recorded],S3)}.
provider_admission(#{phase:=mutation,retention_reason:=Reason,corpus_id:=_,
        mutation:=#{provider:=#{source:=Source}}},#{provider_stats:=Stats}=S)
  when Reason=:=new_coverage;Reason=:=new_probe;Reason=:=new_hit_count;Reason=:=new_semantic ->
    Discoveries=maps:get(discoveries,Stats),Retained=maps:get(retained,Stats),
    CoverageDiscoveries=case Reason of
        new_semantic->Discoveries;
        _->Discoveries#{Source=>maps:get(Source,Discoveries,0)+1}
    end,
    S#{provider_stats=>Stats#{discoveries=>CoverageDiscoveries,
        retained=>Retained#{Source=>maps:get(Source,Retained,0)+1}}};
provider_admission(_,S)->S.
notify_context(Context,S)->maps:get(coordinator,S)!{execution_context,self(),Context},ok.
decision_metadata(#{mutation:=Recipe}=Meta)->
    Meta#{mutation=>maps:with([stage,primary_id,config_id,output_hash],Recipe)};
decision_metadata(Meta)->Meta.
retain(Input, #{retention_reason := Reason} = Meta,Profile)
  when Reason=:=new_coverage; Reason=:=new_probe; Reason=:=new_hit_count ->
    {Add,StoreUs}=efz_perf_profile:measure(Profile,fun()->efz_corpus:add(Input,Meta) end),
    Result=case Add of
        {ok, Id} -> efz_stats:inc(discoveries),
                    case Reason of new_hit_count->efz_stats:inc(count_only_discoveries);_->ok end,
                    Meta#{corpus_id => Id};
        {existing, _} -> Meta#{retention_reason => existing_input};
        {error, Why} -> {error, Why}
    end,
    {Result,StoreUs};
retain(_, Meta,_) -> {Meta,0}.

record_failure(Input, #{outcome := Outcome} = Result, Meta, S) ->
    case Outcome of
        {ok, _} -> {ok,S};
        _ ->
            efz_stats:inc(case Outcome of {timeout, _} -> timeouts; _ -> crashes end),
            efz_stats:inc(crash_occurrences),
            Identity=efz_crash:identify(Input,Result,maps:get(crash_policy,S)),
            case efz_crash:save(Input,Result,Meta,(maps:with([crash_dir,max_input_bytes,crash_policy],S))#{crash_identity=>Identity}) of
                {ok,Crash} -> {ok,remember_crash(Crash,S)};
                {error,Why} ->
                    Crash0 = Identity#{input=>Input,result=>Result,
                              metadata=>Meta,storage=>{error,Why}},
                    Crash=case maps:find(saved_artifact,Why) of
                        {ok,Path}->Crash0#{path=>Path};error->Crash0 end,
                    Context = (maps:get(failure_context,S))#{metadata=>Meta,storage_error=>Why},
                    {error,Why,remember_crash(Crash,S#{failure_context=>Context})}
            end
    end.
remember_crash(Crash,S) ->
    Limit=maps:get(max_representatives,maps:get(crash_policy,S)),
    {New,Representative,Groups}=efz_crash:remember(Crash,maps:get(crash_groups,S),Limit),
    Order=maps:get(crash_order,S),
    case New of true->efz_stats:inc(unique_crashes);false->ok end,
    S#{crash_groups=>Groups,crash_order=>case New of true->[maps:get(group_id,Crash)|Order];false->Order end,
        crash_decision=>case Representative of
            true->maps:with([occurrence_id,input_hash,signature_id,group_id],Crash);false->false end}.
observed(#{coverage_status:=ok,coverage_observation:=#{classification:=unstarted_coverage_observation}},S) ->
    efz_stats:inc(coverage_unstarted_executions),S#{coverage_unstarted=>maps:get(coverage_unstarted,S)+1};
observed(#{coverage_status:=ok,coverage_count:=Count,coverage_modules:=Modules},S) ->
    Seen=sets:union(maps:get(coverage_seen,S),sets:from_list(Modules)),
    Empty=case Count of 0->1;_->0 end,
    efz_stats:inc(case Count of 0->coverage_empty_executions;_->coverage_observed_executions end),
    S#{coverage_seen=>Seen,coverage_empty=>maps:get(coverage_empty,S)+Empty};
observed(#{coverage_status:=ok,coverage:=Hits},S) ->
    Seen=efz_coverage:modules_seen(maps:get(coverage_seen,S),Hits),
    Empty=case Hits of []->1;_->0 end,
    efz_stats:inc(case Hits of []->coverage_empty_executions;_->coverage_observed_executions end),
    S#{coverage_seen=>Seen,coverage_empty=>maps:get(coverage_empty,S)+Empty};
observed(_,S) ->
    efz_stats:inc(coverage_broken_observations),S#{coverage_broken=>maps:get(coverage_broken,S)+1}.
diagnostic(S) ->
    Ms=maps:get(manifests,S),Seen=maps:get(coverage_seen,S),
    #{policy=>maps:get(coverage_policy,S),
      status=>case {maps:get(coverage_backend,S),maps:get(coverage,S)} of
          {none,_}->disabled;
          {_,manual}->manual;
          {_,automatic}->case efz_coverage:observed_modules(Seen) of []->no_probes_observed;_->observed end
      end,
      unused_artifacts=>efz_coverage:missing_modules(Seen,Ms),
      observed_modules=>efz_coverage:observed_modules(Seen),
      empty_executions=>maps:get(coverage_empty,S),broken_observations=>maps:get(coverage_broken,S),
      unstarted_executions=>maps:get(coverage_unstarted,S)}.
diagnostic_status({infrastructure_failure,_}=Status,_) -> Status;
diagnostic_status(Status,#{policy:=strict,status:=no_probes_observed}=D) ->
    Why=#{kind=>coverage_not_observed,diagnostic=>D,stop_reason=>Status},
    {infrastructure_failure,efz_stats:failure(Why)};
diagnostic_status(Status,_) -> Status.
close_provider_session(#{provider_session:=#{pid:=Pid,ref:=Ref,monitor:=Monitor}}=S)->
    Timeout=maps:get(cleanup_timeout,provider_configuration(S),3000),
    Result=try efz_mutation_session:close(Pid,Ref,Timeout)
        catch Class:Reason->{error,{Class,Reason}} end,
    erlang:demonitor(Monitor,[flush]),
    Stats0=maps:get(provider_stats,S),
    Session0=maps:get(session,Stats0,#{}),
    {Session,Error}=case Result of
        {ok,Final}->
            Merged=maps:merge(Session0,Final),
            Confirmed=maps:get(last_cleanup_confirmed,Merged,
                maps:get(cleanup_confirmed,Merged,false)),
            {Merged#{cleanup_confirmed=>Confirmed,state=>down},
             case Confirmed of true->none;false->{cleanup_unconfirmed,Final} end};
        {error,Why}->{Session0#{state=>down,cleanup_error=>efz_control_json:text(Why)},Why}
    end,
    {maps:remove(provider_session,S#{provider_stats=>Stats0#{session=>Session}}),Error};
close_provider_session(S)->{S,none}.

close_target_session(S,Reason) ->
    case maps:find(target_session,S) of
        {ok,Session} ->
            Info=try efz_target_session:info(Session) catch _:_ -> #{} end,
            _=efz_target_session:close(Session),
            J=efz_sequence_journal:close(maps:get(target_journal,S),Reason),
            FinalInfo=(maps:merge(maps:get(target_session_info,S,#{}),Info))#{status=>down},
            S#{target_journal=>J,target_session_info=>FinalInfo};
        error->S
    end.
maybe_sequence_audit(S,stopped_by_user) -> S;
maybe_sequence_audit(S=#{execution:=#{mode:=persistent_vm},target_journal:=J},_) ->
    P=maps:get(runtime_oracles,S),St=maps:get(stability,P),
    Seq=maps:get(sequence,St),
    case maps:get(enabled,P) andalso maps:get(enabled,St) andalso
         maps:get(policy,Seq)=/=off andalso maps:get(complete,J,false) of
        true ->
            Started=erlang:monotonic_time(microsecond),
            Coordinator=maps:get(coordinator,S),Worker=self(),
            Progress=fun(FS,AuditStats) ->
                Coordinator!{feature_stability_progress,Worker,efz_stability:public(FS)},
                Coordinator!{target_audit_progress,Worker,AuditStats#{phase=>audit}}
            end,
            case efz_sequence_audit:run(maps:get(path,J),S,
                    maps:get(feature_stability,S),maps:get(calibration_started_at,S),Progress) of
                {ok,FS,Stats}->
                    efz_stats:add(runtime_diagnostic_us,
                        erlang:monotonic_time(microsecond)-Started),
                    S#{feature_stability=>FS,target_audit=>Stats,
                        verification_used=>maps:get(verification_used,S,0)+maps:get(calls,Stats)};
                {error,Why,FS,Stats}->S#{feature_stability=>FS,
                    target_audit=>Stats#{error=>Why}};
                {error,Why,FS}->S#{feature_stability=>FS,
                    target_audit=>#{status=>partial,error=>Why}}
            end;
        false->S
    end;
maybe_sequence_audit(S,_) -> S.
finish(Status0, SIn) ->
    SClosed=close_target_session(SIn,Status0),
    SAudited=maybe_sequence_audit(SClosed,Status0),
    {S,ProviderCloseError}=close_provider_session(SAudited),
    StatusBeforeDiagnostic=case ProviderCloseError of
        none->Status0;
        Why->{infrastructure_failure,efz_stats:failure(
            {mutation_provider,{session_cleanup,Why}})}
    end,
    RequestedStatus=case maps:get(status,maps:get(target_audit,S,#{}),none) of
        stopped->stopped_by_user;
        _->StatusBeforeDiagnostic
    end,
    Diagnostic=diagnostic(S),Status=diagnostic_status(RequestedStatus,Diagnostic),
    End = erlang:monotonic_time(microsecond),
    MutationStart = maps:get(mutation_started_at, S, End),
    CalibrationStart = maps:get(calibration_started_at, S),
    Timing = #{calibration_started_at => CalibrationStart,
               calibration_us => MutationStart - CalibrationStart,
               mutation_us => End - MutationStart},
    FeatureReport=efz_stability:public(maps:get(feature_stability,S)),
    FinalFeature=case Status of
        stopped_by_user->FeatureReport#{collection_status=>stopped,
            revision=>maps:get(revision,FeatureReport)+1};
        _->FeatureReport
    end,
    Base0 = #{max_input_bytes=>maps:get(max_input_bytes,S), status => Status, timing => Timing, stats => efz_stats:get(), corpus => efz_corpus:all(),
               coverage_idle=>efz_coverage_idle:public(maps:get(coverage_idle,S),
                   erlang:monotonic_time(millisecond)),
               feature_stability=>FinalFeature,
               execution_identities=>maps:get(execution_identities,S),coverage_diagnostics=>Diagnostic,
               decisions => lists:reverse(maps:get(decisions, S)),
               crash_policy=>maps:get(crash_policy,S),
               crashes => [maps:get(Id,maps:get(crash_groups,S))||Id<-lists:reverse(maps:get(crash_order,S))],
               coverage => efz_coverage:global_snapshot(maps:get(global, maps:get(feedback, S)))},
    BaseWithTarget=case maps:find(target_journal,S) of
        {ok,J}->Base0#{target_report_schema_version=>1,
            target_execution=>maps:get(execution,S),
            target_session=>maps:get(target_session_info,S,#{}),
            sequence_journal=>efz_sequence_journal:public(J),
            epoch_end_outcome=>maps:get(epoch_end_outcome,S,undefined),
            epoch_end_reason=>maps:get(epoch_end_reason,S,undefined),
            history_sensitivity=>maps:get(history_sensitivity,S),
            target_timing=>target_timing_public(maps:get(target_timing,S)),
            preflight_audit=>maps:get(preflight_audit,S,#{status=>not_requested}),
            target_audit=>maps:get(target_audit,S,#{status=>not_measured})};
        error->case maps:get(mode,maps:get(execution,S)) of
            persistent_vm->Base0#{target_report_schema_version=>1,
                target_execution=>maps:get(execution,S),
                sequence_journal=>#{complete=>false,reason=>primary_epoch_not_started},
                preflight_audit=>maps:get(preflight_audit,S,#{status=>not_requested}),
                target_audit=>maps:get(target_audit,S,#{status=>not_measured})};
            isolated->Base0
        end
    end,
    Base1=case maps:get(max_iterations,S) of
        infinity->BaseWithTarget#{decisions_dropped=>maps:get(decisions_dropped,S,0)};
        _->BaseWithTarget end,
    ProfileReport=case maps:get(performance_profile,S) of
        true -> #{performance_profile=>efz_perf_profile:summary(maps:get(profile,S)),
                  input_size_buckets=>maps:get(input_size_buckets,S)};
        false -> #{}
    end,
    Feedback=maps:get(feedback,S),
    CoverageReport=case maps:get(coverage_feedback,S) of
        presence->#{coverage_feedback=>presence};
        hit_count->#{coverage_feedback=>hit_count,
            count_features=>efz_coverage:global_snapshot(maps:get(global_features,Feedback))}
    end,
    RuntimeReport=case maps:get(enabled,maps:get(runtime_oracles,S)) of
        false->#{};true->#{runtime_diagnostics=>#{policy=>maps:get(runtime_oracles,S),
            verification_executions=>maps:get(verification_used,S),checks=>lists:reverse(maps:get(runtime_checks,S)),
            checks_dropped=>maps:get(runtime_checks_dropped,S),findings=>efz_runtime_store:report(maps:get(runtime_store,S))}} end,
    BitmapReport=case maps:get(bitmap_reuse_map,S) of
        undefined -> #{};
        _ -> #{bitmap_storage=>#{execution_maps_allocated=>1,
                 execution_map_arms=>maps:get(bitmap_map_arms,S),
                 normal_reuses=>max(0,maps:get(bitmap_map_arms,S)-1)}}
    end,
    Base = maps:merge(maps:merge(maps:merge(maps:merge(maps:merge(Base1,CoverageReport),RuntimeReport),BitmapReport),ProfileReport),
                      maps:with([failure_context,runtime_storage_error],S)),
    WithCorpus=case maps:find(corpus_store,S) of
        error->Base;
        {ok,Store}->Base#{corpus_restore=>maps:with([dir,build_policy,restored_inputs,diagnostics],Store)}
    end,
    MutationReport=case maps:get(mutation_state,S) of
        undefined->WithCorpus;
        #{counts:=Counts}->WithCorpus#{mutation=>public_mutation(maps:get(mutation,S)),mutation_stats=>Counts,
            mutation_initial_corpus=>[efz_mutation:hash(B)||B<-maps:get(seeds,S)],
            mutation_trace=>lists:reverse(maps:get(mutation_trace,S))}
    end,
    Report0=case provider_configuration(S) of
        native->MutationReport;
        Provider->MutationReport#{provider=>public_provider(Provider),provider_stats=>maps:get(provider_stats,S)}
    end,
    Report=case maps:get(gleam_layer,S) of
        false->Report0;
        P->Plan=maps:get(mutation_state,S),Report0#{gleam_layer=>P,
            gleam_stats=>maps:get(gleam_stats,S,#{}),
            structured_stats=>case Plan of undefined->#{};_->maps:get(structured_counts,Plan,#{}) end,
            semantic_features=>case maps:get(feedback,P) of guided->efz_corpus:semantic_state();_->[] end,
            oracle_extra_executions=>0}
    end,
    case maps:get(monitoring,S) of
        true->maps:get(coordinator,S)!{monitor_sample,self(),efz_monitor:snapshot(S)},ok;
        false->ok end,
    maps:get(coordinator, S) ! {campaign_done, self(), Report},
    {noreply, S#{campaign_finished=>true}}.
public_provider(P)->maps:without([core_context,core_path,runtime_modules],P).
public_mutation(C)->case maps:find(provider,C) of
    {ok,P}->C#{provider=>public_provider(P)};error->C end.
handle_call(benchmark_snapshot, _, S) ->
    Global = maps:get(global, maps:get(feedback, S)),
    {reply, #{stats => efz_stats:get(),
              coverage_count => length(efz_coverage:global_snapshot(Global)),
              corpus_size => efz_corpus:size(),
              execution_map_arms => maps:get(bitmap_map_arms, S),
              execution_maps_allocated => case maps:get(bitmap_reuse_map, S) of
                  undefined -> 0; _ -> 1 end,
              performance_profile => case maps:get(performance_profile,S) of
                  true -> efz_perf_profile:summary(maps:get(profile,S));
                  false -> disabled end,
              input_size_buckets=>maps:get(input_size_buckets,S),
              input_bytes_total=>maps:get(input_bytes_total,S),
              input_count=>maps:get(input_count,S),
              completed => false}, S};
handle_call(benchmark_coverage, _, S) ->
    Global = maps:get(global, maps:get(feedback, S)),
    {reply, efz_coverage:global_snapshot(Global), S};
handle_call(_, _, S) -> {reply, ok, S}.
handle_cast(request_stop,#{campaign_finished:=true}=S)->{noreply,S};
handle_cast(request_stop,#{provider_stopping:=true}=S)->{noreply,S};
handle_cast(request_stop,#{pending_mutation:=#{guardian:=Guardian,ref:=Ref}}=S)->
    %% The guardian's reply confirms that the external request has been reaped.
    %% Keep servicing monitoring and stop calls while cancellation completes.
    Stopping=S#{provider_stopping=>true},
    Cancel=case maps:get(transport,maps:get(pending_mutation,S),disposable) of
        persistent->efz_mutation_session:cancel(Guardian,
            maps:get(session_ref,maps:get(pending_mutation,S)),Ref);
        _->efz_mutation_request:cancel(Guardian,Ref)
    end,
    case catch Cancel of
        ok->{noreply,Stopping};
        Error->{noreply,Stopping#{provider_stop_error=>Error}}
    end;
handle_cast(request_stop,S)->finish(stopped_by_user,S);
handle_cast(monitor_sample,S)->
    maps:get(coordinator,S)!{monitor_sample,self(),efz_monitor:snapshot(S)},
    {noreply,S};
handle_cast(_, S) -> {noreply, S}.
terminate(_, S) ->
    case maps:find(pending_mutation,S) of
        {ok,#{guardian:=Guardian,ref:=RequestRef}=Pending}->
            _=case maps:get(transport,Pending,disposable) of
                persistent->catch efz_mutation_session:cancel(Guardian,
                    maps:get(session_ref,Pending),RequestRef);
                _->catch efz_mutation_request:cancel(Guardian,RequestRef)
            end,ok;
        error->ok
    end,
    case maps:find(coverage_schema, S) of
        {ok, Schema} -> _ = catch efz_coverage:release_schema(Schema), ok;
        error -> ok
    end,
    case maps:find(provider_session,S) of
        {ok,#{pid:=Pid,ref:=SessionRef,monitor:=Monitor}}->
            _=catch efz_mutation_session:close(Pid,SessionRef,
                maps:get(cleanup_timeout,provider_configuration(S),3000)),
            erlang:demonitor(Monitor,[flush]),ok;
        error->ok
    end.
code_change(_, S, _) -> {ok, S}.

public_result(Result) -> maps:without([coverage_bits,coverage_sealed,bitmap_map_armed], Result).

%% Exact IDs are materialized only for exceptional failure evidence.
diagnostic_failure_context(#{coverage_sealed:=Sealed}=Result,S=#{coverage_schema:=Schema}) ->
    Public=public_result(Result),
    Evidence=case efz_coverage:diagnostic_snapshot(Sealed) of
        {ok,Bits} -> case efz_coverage:decode_new(Schema,Bits) of
            {ok,Ids} -> Public#{coverage=>Ids};
            _ -> Public
        end;
        _ -> Public
    end,
    S#{failure_context=>(maps:get(failure_context,S))#{result=>Evidence}};
diagnostic_failure_context(_,S) -> S.
