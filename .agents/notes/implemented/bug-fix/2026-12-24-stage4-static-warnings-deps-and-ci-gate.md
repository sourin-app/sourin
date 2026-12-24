# Agent Note: Stage 4 Static Warnings, Implicit Dependency and Release CI Gate Hardening

Status: implemented

Related: [../architecture/2026-12-24-stage3-security-hardening-proxy-plugins-and-crossplatform.md](../architecture/2026-12-24-stage3-security-hardening-proxy-plugins-and-crossplatform.md)

## Problem

Deep audit items P2-7 and P2-8 identified three remaining engineering hygiene gaps:
1. Five low-noise Rust compiler warnings in `rust/sourin_core` (`AtomicU64::fetch_update` deprecation in `commands_provider.rs` and `state.rs`, unused `from_import` parameter in `csp/provider.rs`, unnecessary `mut` in `tvbox_aggregate.rs` test, and non-snake-case `cidMode` in `plugins/mod.rs` test).
2. Dart static issues in production code: transitive-only `cross_file` import (`depend_on_referenced_packages`), external protected `ChangeNotifier.notifyListeners()` call in `lib/core/app_tray.dart`, unused `_bigJsonChars` field and string concatenation infos in `lib/core/ffi.dart`.
3. Release CI gate bypass: `.github/workflows/build.yml` allowed `inputs.skip_legacy_tests` to skip Rust and Flutter test suites even when `inputs.release_tag != ''` was set for a release build.

## Decision

1. Clean up all 5 targeted Rust compiler warnings in `commands_provider.rs`, `state.rs`, `csp/provider.rs`, `tvbox_aggregate.rs`, and `plugins/mod.rs` (`fetch_update` -> `try_update`, `_from_import`, immutable `cfg`, `cid_mode`).
2. Explicitly declare `cross_file: ^0.3.5+5` in `pubspec.yaml` (matching the locked version in `pubspec.lock` with zero new downloads), add a private `_CloseActionNotifier` subclass in `lib/core/app_tray.dart` exposing `notify()`, and remove unused `_bigJsonChars` plus string concatenation info in `lib/core/ffi.dart`.
3. Harden `.github/workflows/build.yml` test step conditions so `inputs.release_tag != ''` always forces Rust and Flutter test suites to execute even if `inputs.skip_legacy_tests` is checked.

## Alternatives considered

- **Deleting all 47 legacy `lib/t*_probe.dart` files in the same pass**: Rejected because legacy verification scripts under `tools/` and `test/` still import several probe entrypoints; removing them without migrating those test harnesses would cause unnecessary regressions.
- **Suppressing warnings with `#[allow(...)]` or `// ignore:` comments**: Rejected because each of the targeted Rust/Dart issues has a clean, minimal root fix without altering runtime semantics.

## Consequences

- `cargo check --offline --lib --tests` compiles with 0 errors and eliminates all 5 targeted lib/unit-test warnings (leaving only upstream `rquickjs::async_with` deprecation notices).
- `flutter analyze --no-pub lib/core/app_tray.dart lib/core/ffi.dart` reports 0 issues, and `cross_file` is now an explicit direct dependency.
- Release workflow runs (`inputs.release_tag != ''`) can no longer accidentally publish binaries with Rust or Flutter test suites skipped.
- Legacy `lib/t*_probe.dart` files remain intact for existing test harnesses and can be retired separately when those harnesses are archived.
