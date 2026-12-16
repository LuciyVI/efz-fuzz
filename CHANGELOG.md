# Changelog

This file tracks user-visible changes to EFZ. Entries under Unreleased describe
changes on the main branch that have not yet been assigned to a release.

## Unreleased

### Added

- Track coverage of Erlang function clauses and branch outcomes. Presence is
  the default feedback mode. Hit-count feedback and the native OTP coverage
  backend are experimental.
- Run finite or [continuous campaigns](docs/continuous.md) with an optional
  stop condition for stalled coverage. The timer starts after calibration
  and is disabled by default. When it expires, EFZ reports
  `{stopped,no_new_coverage}` and the CLI exits successfully.
- Inspect campaign progress in the [terminal dashboard](docs/tui.md) or
  through the [local Python SDK](packages/pyefz/README.md). Optional
  [feature stability checks](docs/feature-stability.md) compare repeated
  observations during a campaign.
- Group failures by normalized signature while tracking individual occurrences
  and distinct input hashes. By default, EFZ retains up to three distinct
  representative inputs per signature across restarts.
- [Verify a replay](docs/replay.md) against the saved input hash, harness
  identity, target builds and expected signature. A recipe can also reconstruct
  the input bytes without executing the target.
- Add optional integrations for the [Gleam semantic layer](docs/gleam-layer/connecting-erlang-libraries.md)
  and the [local Erlamsa provider](docs/erlamsa-integration.md).
- Add an opt-in [external supervisor for Linux](docs/p1-01-external-supervisor.md)
  that can restart a worker VM and restore the durable corpus.

### Fixed

- Preserve the failure phase, operation, exception class, sanitized reason and
  up to four stack frames in disposable provider diagnostics. The existing
  error result is unchanged.
- Release abandoned waiters when a campaign ends.
- Preserve local provider outcomes and hand off pending requests when an
  Erlamsa worker is recycled.

### Compatibility

- EFZ requires Erlang/OTP 27 or later. The verified baseline is OTP 27.0.
  The default build requires neither Gleam nor Erlamsa.
- [Shared-VM execution](docs/execution-isolation.md) supports synchronous
  binary harnesses with controlled descendants. Confirmed process cleanup
  does not guarantee that all VM or external state has been restored.
