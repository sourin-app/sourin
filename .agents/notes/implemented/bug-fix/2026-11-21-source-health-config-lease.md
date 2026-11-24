# Agent Note: Source health belongs to the configuration a request leased

Status: implemented

Applies to request diagnostics for persisted TVBox video-on-demand sources.
This records the source change, not native or full product acceptance.

## Problem

The existing [source-card diagnostics](../feature/2026-11-21-source-cards-modal-drafts.md)
invalidate on a successful manual mutation. Scheduled TVBox refresh can instead
replace a provider under the same ID without Dart receiving an acknowledgement.
A saved A failure can then appear on B after restart, even when no UI saw the
update. In the same process, an A request can stay in flight while a B request
already finishes before the next list reload. The current provider ID and the
order in which the UI hears about results say nothing about which object ran a
request. An unchanged refresh should not discard useful history.

## Decision

**One identity for hot publication and cold recovery.**
[TVBox construction](../../../../rust/sourin_core/src/tvbox.rs) builds a provider
and its tag from the same persisted input on import, manual and scheduled
updates, [startup restore](../../../../rust/sourin_core/src/state.rs), and
direct-source adoption. [The tag builder](../../../../rust/sourin_core/src/health_config.rs)
uses the existing `ring` SHA-256 over a fixed-order encoding: version, provider
ID, normalized API (which selects the implementation), ordered category IDs
and parent IDs, and the inputs used on that branch: CSP ext or HTTP parser
list. Provider and category display names, the user switch and update clocks
are excluded. The result is `tvbox-vod-v1:` plus 64 lowercase hex digits. It
describes config equivalence, not a refresh attempt or an Arc instance.

**Lease the actual provider.** [The registry](../../../../rust/sourin_core/src/registry.rs)
replaces the provider Arc and optional tag under one write lock, keeping the
user switch and position; an unmanaged replacement clears the old tag. Get,
route and search candidate selection clone Arc, tag and actual provider ID
under the same read lock. Home/catalog requests, detail, sources, episodes and
resolve carry the selected lease; a route fallback uses the provider it
actually finds. Search carries a separate lease with each worker and outcome,
not one tag for the whole search. There is no second ID lookup to label a
completed request, so a late A result is still A after B has replaced it.

**Keep the wire change opt-in.** [Native FFI](../../../../rust/sourin_core/src/ffi.rs)
adds `health_config_managed` and, for tagged rows, `health_config_tag` to
`list_providers` only with `with_health_config: true`. It still returns a
manifest array; each manifest and tag come from the same registry snapshot.
Tracked calls opt in with `with_health_lease: true` and get `_sourin_health: 1`
and `health_lease` (actual `provider_id` and `config_tag`, or null). The original
success value remains in `data`; failures keep `error`, `kind` and optional
`login_kind`. Search adds this metadata alongside its per-source hit/miss
fields; `done` is unchanged. Requests without the flags keep their original
shapes: non-opt-in single calls and search events use their original typed
serializers, including field order. Opt-in tracked single-call errors before
a provider is leased (invalid arguments or core not started) explicitly carry
`health_lease: null` and the original error fields. [Dart FFI](../../../../lib/core/ffi.dart)
decodes the tagged success and error forms without changing the public values
or error classification; raw legacy-core and debug replies still work. A
missing native reply or local timeout is not a lease. The added metadata has
no URL, header, or raw config input and stays out of displayed failure text.

**Record history separately from current status.** [The health store](../../../../lib/core/source_health.dart)
adds optional `configTag` to the existing `source-request-health.json` schema
and partitions by actual provider ID, tag, operation and resource. A and B
write to different records even before any list reply. Last success is merged
only in its partition; issue tickets prevent an older request from replacing
a newer accepted result in the same partition. Conflicting leases within a
tracked operation do not produce an attributed record. The merged history
remains capped at 2048 records; eviction does not take a live request ticket.

[The API](../../../../lib/core/sourin_api.dart) updates the current projection
from successful existing provider-list reads, ordered by issue ticket, not
completion. An older A list reply cannot roll back an accepted B projection.
A managed mutation acknowledgement marks only that provider stale without
erasing tagged history, so a B result arriving before the ack is retained.
A list issued before that acknowledgement cannot clear its stale marker.
[Source cards](../../../../lib/ui/settings/source_manager_page.dart) show only
the verified current tag for a managed row; a missing/invalid managed tag or
a stale projection shows no current diagnostics. Before authority is known,
only legacy untagged records are eligible; tagged disk records remain history
until matched. Unmanaged providers retain legacy invalidation, including the
[acknowledged JS mutations](../feature/2026-11-21-source-cards-modal-drafts.md).
Stream ticket cleanup covers synchronous binding failure as well as normal
termination; accepted observations can finish in the background without
making the business stream wait for snapshot I/O.

## Alternatives considered

- **Clear all diagnostics on refresh.** A single reset is easy to reason about
  and needs no new record key. It would erase unrelated and unchanged source
  history and can erase a B result already recorded before the reset. Without
  a request lease, the next late A response can still be counted against B.
- **Use the persisted `lastUpdateAt` clock as identity.** It already survives
  restart and is exposed by the scheduler, with no added registry metadata.
  But the [parent clock](2026-11-11-tvbox-parent-clock-and-scheduler.md) records
  attempts, including failures and unchanged refreshes. Seconds can also group
  different configurations. The clock cannot identify an in-flight Arc.
- **Bump a Dart epoch at the first list poll that observes B.** This keeps the
  change UI-side and can fence callbacks after a refresh the UI observes.
  Before that poll, A and B share an epoch, so a real B result can be discarded
  along with A. A restart before the poll loses the signal altogether. List
  issue order protects projection order only; it never labels requests.

## Consequences

An equivalent config keeps its diagnostics across refresh and restart. A
different config only shows its own observations once the existing list
reload verifies it. This adds small per-provider/per-reply metadata and
bounded historical partitions that share the record cap. An A-to-B-to-A
return can reuse retained A history by design; the tag is not an install
counter, and an unkeyed digest is not a secrecy guarantee. The fingerprint
input must track future changes to provider construction. There is no new
store, timer, global clear or cross-file transaction; a page left open can
wait until its next existing reload to reflect a scheduled change.

Verification recorded so far (log paths relative to the external batch evidence):

- Dart: `health-config-lease-v1/dart-lease-baseline-red.log` runs four behavioral
  failures on the compiling baseline: success-envelope decoding, hiding an
  untagged failure for verified B, issue ordering across A/B, and persistence of
  separate A/B partitions. `health-config-lease-v1/dart-lease-green-v2.log`
  records 28 passes (6 lease + 22 existing health cases) at the pre-concurrency
  snapshot. `health-config-lease-v1/dart-lease-green-v3.log` and its exit record
  then record 30 passes (8 lease + 22 health), exit zero, including list reply
  ordering/ack barriers and stream startup/terminal ticket cleanup. These are
  component runs, not native execution. The later
  `health-config-lease-v1/dart-lease-green-v5.log` records 32 passes (10 lease and
  22 health), exit zero, including blocked/failing snapshot-read isolation and
  conflicting lease rejection. After the resumed JS mutation extension,
  `resume-current/components.log` records 96 passes, exit zero, including
  10 lease and 29 health cases. The broader
  `resume-current/feedback-all-green-v1.log` reruns those 39 cases within
  118 passes, exit zero. The two suite counts overlap.
- Native: `health-config-lease-v1/native-lease-baseline-red-v3.log` selects one
  real scheduled-update/loopback case and exits 101 on cold A missing
  `health_config_managed`. The zero-test selector and fixture clock expiring
  the held request are not behavioral RED; a compile check is not a behavior
  run. `health-config-lease-v1/native-lease-green-v2.log` then records one
  top-level pass, zero failures and exit zero, exercising the scheduled update,
  cold recovery and interleaving along with legacy wire order and opt-in null
  leases for parameter and not-started errors.
- The resumed `resume-current/native-scheduled_tvbox_health_lease_ffi_regression.log`
  records one pass, zero failures, one ignored at the top level, exit zero.
  The ignored entry is the worker: the parent runs it in two fresh processes
  (seed and recover) and requires one executed, passing test from each.
  `resume-current/native-health_configtests.log` records three passes, zero
  failures and exit zero for the tag format, construction inputs and hot/cold
  rebuild/name stability. Exit status for the resumed native suites is recorded
  in `resume-current/native-regressions.json`.
- Same-package real-client acceptance remains pending. Dart component and
  native fixture greens do not verify the packaged UI and its native core
  together.
