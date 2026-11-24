# Agent Note: Source cards retain identity and independent editor drafts

Status: implemented

Applies: 2026-11-21 client feedback 14/15, with the request-status slot from item 05.
This records source changes and scoped regression evidence, not packaged UI acceptance.

## Problem

The flat source manager shows one wide card per row. Its configuration action
pushes another settings page even though the user needs an in-place editor.
The JS editor uses one text controller for two input modes and locks an existing
URL installation to URL mode. Switching fields therefore cannot retain two drafts.
Enabling existing-file URL saves without an expected-ID commit guard could install
a different source before a post-write identity check notices the mismatch.

## Decision

Use the existing source-card column calculation inside the manager's lazy list.
Only the visible rows of cards are built; the status/filter ordering, retained
search controller, PageStorage key and exact provider IDs continue to own the list.
Cards have natural height, wrapping actions and a bounded two-line name with its
full tooltip rather than fixed-height error clipping. Global sorting stays on its
existing explicit-save page and never uses the filtered card positions.

The existing settings-owned provider card is hosted by showAppDialog and the
shared AppDialogShell. Proxy, login, source editing, HTTP configuration and
subscription-update callbacks remain their current implementations. The card's
configuration action no longer creates a second SettingsSubPage. Retired
declarative source import/editing does not return.

Each JS editor mode owns a distinct TextEditingController, retaining its text and
selection while the other mode is shown. Initial source and installation-link
reads finish together before interaction. Source URL metadata, not an API endpoint,
selects the initial mode. Automatic recognition of a newly entered URL does not
lock subsequent manual mode changes. Submit returns only the active mode's text.
Existing-file URL saves supply expectedId and expectedFile to installPlugin, whose
core owner validates both before committing; existing-file source saves retain
savePluginSource's ID check and pass the provider ID only for successful health
generation invalidation, not as an additional native-command argument. A returned different ID is not repaired by deleting a newly installed
source after the write.

The address form and JS editor share one Miuix discard confirmation. Continuing
editing retains the same controllers; discarding returns cancellation without any
persistence. Pending address submission freezes input and dismissal, retains the
same draft after failure, and uses only its original explicit save path.

Source cards listen to SourceHealthStore rather than initiating a health scan.
They show the actual failed operation, its timestamp and safe failure summary;
request details remain in a Miuix Modal. A failure does not change the user's
enabled preference, and a different resource succeeding does not clear another
resource's failure. No URL or raw exception is added to this presentation.

Successful HTTP installation/reconfiguration invalidates the acknowledged provider's
request-health generation. TVBox imports invalidate only imported IDs; updates
invalidate only actually added, changed and deleted IDs when the core acknowledges
a local update. The update-row model preserves the core's actual local id rather
than deriving an identity from the remote site key or name; check-only rows may
have no local id. Failed probes, not-applied additions, report-only removals and
unrelated providers retain their history. For untagged providers, invalidation
fences late replies from the replaced configuration.

The [Dart API](../../../../lib/core/sourin_api.dart) also invalidates the edited
JS provider after `updatePluginFromSource` reports `updated: true`,
`rollbackPlugin` reports `rolledBack: true`, or `pluginConfigSet` returns a
positive written-field count. Failure replies, unchanged update replies and
zero writes leave Dart health unchanged. These JS entries retain the legacy
acknowledgement path; they do not acquire a TVBox configuration tag.

The health store keeps its existing nonblocking snapshot load and per-resource
last-success merge. It trims the combined live/persisted map to the existing 2048
record limit after loading as well as after a current outcome; the delayed file
read cannot bypass the bound or make persisted history evict a newer live result.
Retention pruning only removes diagnostic records, never in-flight request tickets.
A request owns its ticket until track's finally block; evicting its previous
history must not suppress the real retry result when it arrives.

Relations: this extends [Miuix source management](2026-11-08-miuix-source-discovery-and-search-controls.md)
and [address submission semantics](../bug-fix/2026-11-16-source-address-submission-semantics.md).
[JS mutation ownership](../bug-fix/2026-11-15-js-mutation-ownership.md) keeps commit,
metadata and reload ownership; the expected-ID extension is coordinated with its
core owner. [Declarative UI retirement](../simplification/2026-11-09-declarative-source-ui-retirement.md)
continues to constrain available editors. The older source-composer and aggregate
editing decisions concern separate data/selection contracts and are not absorbed.
The proposed source-override architecture remains a proposal, not a new save path.

## Alternatives considered

- Eager Wrap/grid or fixed row heights simplify alignment, but construct all
  providers or clip long failures. Lazy rows reuse the existing responsive widths
  while leaving the source order, filters and individual actions intact.
- Reuse one controller and swap its text on every mode change needs a second
  hidden store for text, selection and composition. Two existing controllers make
  the independent drafts explicit without another persistence model or dependency.
- Keep URL editors locked avoids the old overwrite hazard but does not meet the
  requested reversible drafts. A post-install ID comparison is too late to prevent
  an unintended source. The expected-ID condition belongs inside the core commit.
- Rebuild login/proxy/subscription settings as new forms could reduce nested card
  decoration but creates duplicate state and write paths. The shared Modal keeps
  the supported existing controls and their own error/save contracts.

- Clearing every provider's diagnostic history after an edit is simple and prevents
  stale status, but erases unrelated failures and skipped TVBox results; only the
  successful core acknowledgement supplies invalidation identities.
- Awaiting snapshot IO before the real request avoids a merge race, but lets advisory
  history delay actual content. Trimming the merged map preserves nonblocking IO
  and the existing bound at the cost of one bounded sort after a snapshot load.

## Consequences

There is one extra confirmation when a user dismisses a changed draft. A grid
resize may regroup visible cards but never persists or rewrites their order.
Last-request records are scoped observations, not a whole-source verdict.
No plugin data, stored provider preferences or subscription selection is migrated.
No new package is introduced and the repaired player seek path is untouched.

The new widget suites exercise draft round trips, selection, active-only results,
cancel/reopen, Escape, pending save/failure, wide/narrow natural-height cards,
lazy construction, real settings-to-Modal entry, safe request status and the
expected-ID argument. They use fake FFI and no personal data directory.
Reverting the controller split, restoring the existing-URL lock, reverting the
Modal entry or forcing the grid to one column should each make its corresponding
behavioral assertion fail. These RED runs must be executed in an isolated source
baseline/mutation tree, not by overwriting concurrent production edits.

Verification at this writing: targeted Dart formatting/parser and patch whitespace
checks exit zero; the actual Notes tree/format/archive gates also exit zero.
The first root Flutter invocation stopped before these suites loaded at a shared
Miuix const-assert compilation error. After that prerequisite was repaired, the
root's v2 execution ran these twelve cases: seven passed and five failed. Wide and
narrow card geometry, lazy switch identity and the real Settings-to-Modal entry
passed. The failing cases exposed incorrect test transport envelopes for plugin
sources, a null-aware test callback that prevented opening the editor, and a
FakeAsync wait at the health-record test. The v3 tests use the real sources
response envelope, open the dialog before optional notification, and drive the
health operations through tester.runAsync with an explicitly reset cache directory.
Their original text/selection, discard, privacy and request-ownership assertions
remain. The root's complete v5 line snapshot records all twelve cases passing:
the draft suite advances from +22/-2 to +28/-2, and the card suite advances from
+28/-2 to +34/-2 without a new failure. The actual settings URL write asserts both
expectedId and expectedFile; source writes pass providerId only for diagnostic
generation ownership. This is component evidence only. That execution retained
window and detail failures outside these suites; it was not an all-green result.
The earlier fixture failures are not baseline/mutation behavior RED.
Isolated reverse-copy RED and native keyboard/remote/screenshots remain
separate lead-owned acceptance work.
The expected-ID/file Rust commit guard and SourceHealthStore are separately owned
and verified by the lead.

The companion test module [expected plugin identities](../../../../rust/sourin_core/src/feedback_expected_plugin_tests.rs)
uses the existing AppState/axum/EntryOnly fixture pattern to read back wrong-ID,
invalid-ID, selected custom files, same-primary origin preferences, ambiguous IDs,
explicit duplicate-file selection, directories and actual symlinks. A ninth case
reads the intermediate result of optional(None) retaining mirrors and the final
result of optional(Some(&[])) clearing them. Every data
parent is newly owned, the artifact root is explicit, and the HTTP server must
join gracefully before business assertions. A missing symlink capability is a
fixture failure, never a skipped or passing business case. These tests do not
read a real profile or a plugin's private data. The initial handoff only parsed
the module; the resumed `resume-current/native-expected_plugin.log` later
records nine passes, zero failures, exit zero.

## Continued verification

Log paths in this section are relative to the external batch evidence.

The resumed root run executes all fourteen feedback suites plus the quick-panel
suite serially against an isolated data directory: 103 passed, including the
window light/dark, detail, home-loading, cache registration late-result and
actual popover/progress paths. This is the pre-health-extension snapshot, not
a native product acceptance result.

Six additional health regressions exercise the real Dart API entry points and
atomic snapshot store. Before the repair, four fail on the combined-map count
of 2049 and retained pre-edit HTTP/imported/updated TVBox status; failed HTTP
and no-op/failed TVBox controls remain green. After the scoped repair all 21
health cases pass. The first attempted repair fails compilation because the
existing remote-site presentation model drops the native local id; the model
now preserves that actual response field. The failed compile and original
RED logs are retained rather than counted as behavioral evidence.

An independent read-only review identifies a retention/request-ownership defect:
pruning the oldest record also removes the ticket for its already-running retry.
A real 2048-record snapshot regression hangs that retry, admits a newer resource,
and then completes the retry; before the fix the completed result is missing,
so the new case fails. Pruning now removes records only, leaving ticket cleanup
with track's finally block. The complete health suite then passes 22 cases.

The separate automatic-TVBox-update gap is addressed by the
[request configuration lease](../bug-fix/2026-11-21-source-health-config-lease.md).
For managed TVBox VOD rows, the native request lease partitions history and the
existing provider-list reload selects the current configuration. A late result
from the old configuration stays historical; a new result received before list
reload or manual acknowledgement is retained. The 22-case pass above predates
this seam; the companion note records its separate native and Dart regressions.

The seven JS mutation cases exercise the actual Dart API with the debug FFI
transport. Three success cases hold a detail request across the mutation and
check immediate invalidation, a fresh success, rejection of the late old error,
and retention of another provider's history. Three failure controls preserve the
old record and let its still-valid request finish; the remaining control covers
an unchanged update and zero config writes. `resume-current/health-js-red.log`
records four passes and three failures on retained old records, exit 1.
After the acknowledgement fix, `resume-current/components.log` records 96
passes, exit zero, including all 29 health cases (the seven JS cases and the
earlier 22), 10 lease cases, and 12 source card/draft cases. The broader
`resume-current/feedback-all-green-v1.log` includes the same cases in 118 passes,
exit zero. These are separate component runs, not additive counts.

The native declared-config writer used to validate and write one field at a time.
`resume-current/config-batch-red.log` shows that a later invalid value rejected
the edit after changing the first field: two controls pass, one fails, exit 101.
[`config_write_many`](../../../../rust/sourin_core/src/plugins/mod.rs) now
validates the entire declared subset before writing. It ignores unknown keys
and returns zero without touching disk when none are accepted. For a nonempty
batch it holds the shared `host.store` lock while merging typed values into
the complete store map and replacing the file once. The three cases in
`resume-current/native-config_batch.log` pass, exit zero: late validation
failure leaves the original bytes intact, unknown-only input makes no disk
write, and a valid batch preserves unrelated store and configuration keys.

The shared `store_write_atomic` helper used to delete the destination before
renaming its temporary file. `resume-current/store-atomic-red.log` observes
the resulting lost destination when a real Windows handle allows writing the
temporary file but denies its rename: two controls pass, one fails, exit 101.
The helper now writes the temporary file beside the target and calls
`std::fs::rename` directly over the existing file, without deleting it first.
`resume-current/native-store_atomic.log` records three Windows cases passed,
exit zero: denied rename with the temporary file held, denied replacement
with the destination held, and successful existing-file replacement. Both
failure cases retain the original destination bytes. These fixtures cover
a single file replacement, not power-loss durability or packaged-client
behavior. Same-package real-client acceptance remains pending.

Reconsider the local layout if measured scrolling regresses, or the draft guard
if the shared Modal changes its back/barrier/keyboard dismissal contract.

