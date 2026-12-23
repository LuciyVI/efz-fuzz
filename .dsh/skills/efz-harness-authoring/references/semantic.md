# Доменные, term/API и stateful харнессы под EFZ

Этот файл дополняет `api.md` для случаев, когда обычного `run/1` и покрытия
недостаточно: API принимает ограниченные Erlang-термы, нужна независимая
модель/свойство или stateful-сценарий. Общий источник правды —
`docs/gleam-layer/connecting-erlang-libraries.md`,
`docs/gleam-layer/connector-generation.md` и
`docs/gleam-layer/adapter-contract.md`.

## Выбор интеграции

| Метод | Когда использовать |
| --- | --- |
| Generic term/API | Аргументы описуются ограниченными Erlang-термами |
| Domain/protocol | Нужен вайровый формат, модель или сразу независимое свойство |
| Stateful | Нужны setup/reset/cleanup и последовательность команд |

Обычный профиль (`coverage_backend => ets`/`bitmap`) работает без Gleam.
Semantic-режим (`gleam_layer => ...`, `adapter => ...`) требует сборки Gleam-профиля:

```sh
GLEAM_BIN=/path/to/gleam-1.10.0 ERL_FLAGS='+S 2:2' rebar3 as gleam compile
```

Примеры конфигураций: `examples/semantic_configs/*.term`.

## Generic term/API харнесс

```erlang
-module(example_library_target).
-export([run/1, options/0, semantic_contract/0]).

options() -> #{entrypoint => {lists, reverse, 1},
               arguments => [#{kind => list, item => #{kind => integer}}]}.
semantic_contract() -> (options())#{kind => term_api}.
run(Raw) -> efz_term_codec:execute(Raw, options()).
```

- `options/0` возвращает ровно `entrypoint` и `arguments` (проверяется адаптером).
- `run/1` декодирует канонический пакет кодека и вызывает
  `apply(Module, Function, Args)`. Неподдерживаемый пакет даёт
  `{efz_term_input_rejected, Reason}`.
- `semantic_contract/0` должен содержать `kind => term_api` (и при
  необходимости `input_limits => ...`).
- `input_limits/0` объявляет более широкий конверт кодека, например
  `#{bytes => 4096, depth => 8, nodes => 256, collection => 64,
  operations => 1}`; тогда `run/1` вызывает
  `efz_term_codec:execute(Raw, (options())#{limits => input_limits()})`.
  Лимиты кампании не могут превышать объявленные — иначе
  `term_api_input_limits_mismatch`.
- Не создавай атомы из входа: перечисления задаются в `arguments` как
  фиксированные `values => [existing_atom, ...]`.

### Схема аргументов (kind)

| kind | Поля |
| --- | --- |
| `integer` | `min`/`max`, по умолчанию ±1000000 |
| `float` | конечный float, `min`/`max` |
| `boolean` | true/false |
| `binary` | `min_length`/`max_length` (по умолчанию 0..32) |
| `charlist` | список целых codepoint (без суррогатов), `min_length`/`max_length` |
| `atom` | обязательный список `values => [..]` |
| `list` | `item => Spec`, `min_length`/`max_length` |
| `tuple` | `items => [Spec, ...]` |
| `map` | `key => Spec`, `value => Spec`, дубли ключей отвергаются |
| `term` | вложенные скаляры/списки/кортежи/мапы, атомы только из `atoms => [...]` |
| `resource` | `values => [handle_name, ...]`, представлен `{'$efz_resource', Handle}` |

Лимиты по умолчанию: `bytes 4096`, `depth 8`, `nodes 128`, `collection 32`,
`operations 1`; preflight: ≤1 MiB, depth 16, nodes 4096, collection 256.
Поддерживаемые аритности — 0..`min(collection, 255)`.

## Генерация каркаса из BEAM

```sh
ERL_FLAGS='+S 2:2' rebar3 compile
ERL_FLAGS='+S 2:2' escript scripts/semantic_scaffold.escript inspect \
  _build/default/lib/my_lib/ebin/my_lib.beam

escript scripts/semantic_scaffold.escript spec \
  _build/my_connector efz_my_target \
  _build/default/lib/my_lib/ebin/my_lib.beam function_name 2

escript scripts/semantic_scaffold.escript generic OUTDIR HARNESS_MODULE OPTIONS.term
escript scripts/semantic_scaffold.escript domain OUTDIR HARNESS_MODULE
```

- `inspect` читает экспорты, `-spec` и локальные `-type` из BEAM с `+debug_info`,
  не загружая библиотеку и не запуская `on_load`.
- `spec` / `from-beam` пишут `harness.erl`, `campaign.term`, seed,
  `options.term`, `spec-report.term`. Имя харнесса не должно совпадать с
  именем библиотеки. Существующие файлы не перезаписываются.
- `generic ... OPTIONS.term` — руками заданный контракт; отвергает
  `resource` (`resource_harness_required`).
- Генератор выбирает seed из первых 32 детерминированных индексов; если ни
  один не помещается в конверт, генерация завершается ошибкой и ничего не
  пишет.
- Сгенерированный харнесс работает и с `gleam_layer => false`, и с
  `observation_only`, и с `guided`: это настройка кампании, не отдельный код.
- Не переноси вывод из `-spec` в оракул: генерируемый неверный вывод не
  заменяется `term()`; отказ `unsupported` — повод написать ручную схему и
  харнесс, а не ослаблять контракт.

## Собственный plugin (domain)

Если нужен собственный протокол/модель, интерфейс адаптера:

```erlang
descriptor() -> #{
    id => ..., api => ..., model => ..., observer => ..., recipe => ...,
    operation => ..., capabilities => [...], operations => [...],
    model_modules => [...], properties => [...]
}.
prepare( ..., ...) -> {ok, Context} | {error, Reason}.
generate(Index, Context) -> {ok, Raw} | {skip, Reason} | {error, Reason}.
mutate(Raw, Operation, #{choice := Choice}, Context) ->
    {ok, Raw, RecipeData} | {skip, Reason} | {error, Reason}.
observe(Raw, PrimaryOutcome, Context) ->
    {ok, LocalFeatureIds} | {skip, Reason} | {error, Reason}.
oracle(Raw, PrimaryOutcome, Context) ->
    {pass, Property} | {fail, Property} | {inconclusive, Reason} | {error, Reason}.
shrink(Raw, Context) -> {ok, Candidates} | {skip, Reason} | {error, Reason}.
```

- Обязательны `descriptor/0` и холодный `prepare/3`; подготовленный контекст
  неизменяем.
- Операционные callback-и обязательны только для объявленных возможностей.
- `generate`/`mutate` детерминированы; `choice` 0..65535 приходит из RNG EFZ
  и записывается в рецепт. Свой RNG/процесс/реестр создавать нельзя.
- `Reason` в skip/inconclusive — атом; `Property` — точно `{Id, Version}` из
  дескриптора.
- Фичи — не более 64 локальных ID 0..255; диспетчер добавляет
  `{AdapterId, ObserverVersion, LocalId}`.
- Генератор-only плагин допустим без observer/oracle (`feedback => disabled`,
  `structured_fraction => 0`). Observer-only — `model_modules => []`,
  `operations => []`, `properties => []`, `oracle => disabled`.
- Определи код-зависимости в `code_dependencies(Context) -> #{semantic =>
  [module()], target => [module()]}`; дескриптор уже привязан к самому
  адаптеру и его model-модулям.

## Свойство и оракул

- Generic-оракул выключен, пока не задан
  `adapter_options => #{property => #{callback => {Module, Function}}}` и
  `oracle => inline`. Callback получает `(DecodedArgs, PrimaryOutcome)` и
  возвращает `true | false | inconclusive`; ID свойства —
  `{generic_custom_property, 1}`, идентичность callback-модуля записывается
  отдельно.
- `observation_only` сообщает фичи, не управляя корпусом/планировщиком;
  `guided` допускает семантическую новизну в корпус и выбор родителей.
- `structured_fraction => 0` не тянет RNG и decode; включённые observer/oracle
  продолжают работать. `gleam_layer => false` отключает весь диспатч.
- `skip`, unchanged и limit-mutation уходят в обычный байтовый fallback.
  Исключение/невалидный результат слоя — инфраструктурная ошибка адаптера, а
  не находка в библиотеке.
- Ожидаемый отказ парсера не становится находкой без нарушения явно
  заданного свойства.

## Конфигурация кампании (фрагмент)

```erlang
#{timeout => 1000, artifacts => [], coverage_backend => none,
  mutation_mode => staged,
  mutation => #{seed => {17,23,41}, stages => [havoc]},
  random_seed => {17,23,41}, selection_seed => {29,31,37},
  max_input_bytes => 4096, max_iterations => 100, target => my_target,
  seeds => [<<...>>],
  gleam_layer =>
      #{adapter => efz_term_api_adapter,
        adapter_options =>
            #{entrypoint => {lists, reverse, 1},
              arguments => [#{item => #{kind => integer}, kind => list}]},
        structured_fraction => 10, feedback => guided, oracle => disabled,
        oracle_budget => 64,
        limits =>
            #{nodes => 128, depth => 8, bytes => 4096, collection => 32,
              operations => 1}}}.
```

Запуск:

```sh
ERL_FLAGS='+S 2:2' escript scripts/fuzz.escript \
  --config examples/semantic_configs/lists_reverse.term \
  --code-path _build/gleam/lib/efz/ebin --out /tmp/reverse-run
```

`--config` читает ровно одну доверенную карту через `file:consult`. Кодовые
пути добавляются до consult/preflight. Явные CLI-флаги перекрывают конфиг;
`--out` всё равно обязателен. В конфиг нельзя класть исполняемые замыкания,
PID ресурсов и секреты.

## Помощь по конкретным адаптерам

- QS (`efz_qs_adapter`): харнесс обязан экспортировать
  `semantic_contract() -> #{kind => query_string, outcome => accepted_pairs}`.
  Поля `fields`/`component` — в `adapter_options`, не в общих лимитах.
- XML-RPC (`efz_xmlrpc_adapter`): харнесс экспортирует `semantic_contract/0`;
  модель v1 проверяет printable ASCII methodCall, int/boolean/string и
  вложенные array/struct. Нужны подготовленный pinned-зависимость и
  code-path `_build/xmlrpc-example/dependency-ebin` + `harness-ebin`.
- Stateful: `examples/stateful/efz_stateful_target.erl` + `stateful.term`;
  `semantic_contract/0` объявляет
  `resource_lifetime => execution`, `resource_handles => [counter]`,
  `execution_modules => [efz_stateful_counter]`.

## Проверки

```sh
ERL_FLAGS='+S 2:2' rebar3 eunit --module=efz_term_api_tests
ERL_FLAGS='+S 2:2' rebar3 eunit --module=efz_semantic_api_tests
ERL_FLAGS='+S 2:2' rebar3 eunit --module=efz_connector_tests
ERL_FLAGS='+S 2:2' rebar3 eunit --module=efz_gleam_contract_tests
ERL_FLAGS='+S 2:2' rebar3 eunit --module=efz_semantic_replay_cli_tests
```

## Replay и минимизация semantic-находки

```sh
ERL_FLAGS='+S 2:2' escript scripts/gleam_replay.escript \
  --config trusted-campaign.term --finding /path/to/finding-prefix \
  --budget 64 --out /tmp/new-replay-result \
  --code-path _build/gleam/lib/efz/ebin --code-path /path/to/harness/ebin
```

- Нужен доверенный конфиг с `target`, `artifacts`, `coverage_backend`,
  `gleam_layer`, `timeout` и опционально `max_input_bytes`.
- Проверяется полная идентичность адаптера/модели/свойства/цели и
  код-путей; несовместимость отвергается до исполнения.
- Находка не выбирает исполняемый код: читаются только `.input` и `.semantic`.
- Выходной каталог не должен существовать, включая symlink.
- `not_reproduced` и `inconclusive` выходят с кодом 1 до минимизации и без
  вывода.
- Бюджет 1..10000 включает первую реплейку и всех исполнителей минимизатора;
  при пропуске финальной проверки это явно записывается
  (`{skipped, budget}` / `{skipped, deadline}`).
- `bitmap` пока не поддерживается этим replay-API (отвергается до запуска);
  поддерживаются `ets`, `ets_member`, `otp_native_public`, `none`.
