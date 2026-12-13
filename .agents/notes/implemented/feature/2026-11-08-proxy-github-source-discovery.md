# Agent Note: Proxy-required GitHub discovery with manual source installation

Status: implemented

Applies: 2026-11-08, Rust discovery commands and Flutter source management.

Independent: Keyword audit of proposed/implemented/rejected notes found no GitHub discovery contract. Per-source plugin proxy routing concerns installed playback providers, while source-composer and aggregate editing concern explicit user imports. Those decisions remain unchanged; this feature has a distinct strict discovery transport and candidate state.

## Problem

Finding public configurations requires manual repository searches. Automatically registering every result would bypass user source choices. Ordinary provider probes can dispatch script implementations that do not use an injected HTTP client, so reusing that whole probe path would silently bypass a required proxy.

## Decision

Discovery requires an explicit HTTP/HTTPS/SOCKS5 proxy. Its client disables environment proxy bypass, upgrades SOCKS5 to remote DNS, and has no direct fallback. Search, trees, raw configuration reads, redirects, validation and revalidation all use it. Responses are capped at 2 MiB, redirects at three, and each request has connection/response deadlines. Public HTTP targets only; no downloaded script or plugin is executed.

GitHub token lookup is best-effort only while starting a scan. A missing, unreadable, or locally invalid optional token results in an anonymous scan through the same required global proxy; it never enables direct networking or attaches an Authorization header. Status remains explicit: when token lookup fails, it returns `tokenConfigured=false` with a sanitized `tokenError`. Saving still validates the token and GitHub identity before strict keyring persistence, and clearing still reports keyring failure; neither operation silently falls back.

Search interleaves three repository queries and inspects up to twelve repositories and 48 configuration files. Configuration sampling rotates across repositories; native and unsupported candidates have separate limits of 36 and twelve. Native APIs are normalized and deduplicated, then validated with concurrency four. Collection has a 55-second deadline, validation shares a 95-second total budget, and the whole scan has a 105-second guard below the FFI client's 120-second timeout. See the [coverage follow-up](../bug-fix/2026-11-08-github-discovery-coverage.md). Partial results survive the time budget; failed repository/config requests produce a visible warning instead of claiming a successful empty scan. Native JSON catalog candidates need valid category ids/names and at least one content id/title. Their API normalization is identical to the installed native provider. Script types are listed as unsupported until every underlying request can be proven to use the required proxy.

The first collection retains the three original eight-result searches. Later
collections request at most 32 results per search, not additional pages. Each
cohort keeps its first three priorities (including the midpoint in the broad
star-ranked query), then cycles one position through up to 29 remaining ranks
interleaved across eight-result strata. Duplicate, invalid and private entries
do not consume repository slots. Search response size can grow; each response
still has the 2 MiB limit. No new query, tree or configuration quota is added.
`repositoryRound` is absent at zero and advances on successful collection,
including collections with no scheduled rules. Failed collections do not advance
it. No repository history is needed. When the 48 root requests cannot cover
all ranked files (up to six per repository), only the last allocated slot of
each truncated repository rotates through the remaining choices. The first
scan and fully covered repositories keep their order. For stable inputs, rule
selection uses the combined repository and file period, alternating contiguous
windows with a one-position advance on repeated visits. This avoids a
fixed modulo lock without changing the persisted `xbpqRuleRound` count. Coverage
is bounded by the current window and upstream ordering, not all public results.

For the observed `xBPQ` spelling, only a complete rule can select the native
XBPQ adapter. Unscheduled rules remain deferred. A measured download failure
or incomplete rule updates the diagnostic while preserving any verified body.
Only a unique uninstalled placeholder with matching repository, configuration,
key, rule address and original ID can be retired after the native row is saved.
Discovery never enables it automatically.

Candidates, provenance, settings and thirty notices persist in github-discovery.json. Corrupt files fail without replacement. The latest 200 uninstalled candidates are retained; installed provenance is retained. Status derives installed state from the registry so deletion permits reinstall while preserving attribution. Automatic discovery is opt-in and checks once per day while the application runs; isolated test environments suppress autostart.

Manual enable revalidates, uses the existing TVBox builder, and persists a disabled gate before writing any source record. Source-list mutation holds its write lock and does not restore an old whole-list snapshot. Metadata and aggregate membership complete before the durable enabled gate changes. Failed intermediate writes leave the source disabled across restart. A persisted pending-install marker keeps retry available even after bootstrap has loaded the incomplete record; later discovery preserves this marker. Existing registered providers are never overwritten. The regular TVBox updater receives no GitHub subscription URL; discovery provenance is separate, preventing that updater from downloading the repository outside this proxy boundary.

The discovery page provides proxy settings, candidates, explicit enable and persistent messages. Settings, source management and unread homepage notices link to it. Enabled sources and aggregate children show GitHub origin. Validation covers catalog availability, not playback or future uptime. Normal playback follows the shared global routing policy, including its API/media scope, after the user enables the source.

For the 2026-12-12 native adapter set, the ranking catalog opts in to the
mandatory discovery proxy for its fixed endpoint. A successful category list
confirms browsing only: the adapter has no native search, detail or playback.
TVBox import, update and discovery also recognize the exact absolute HTTPS
`raw.githubusercontent.com/qist/tvbox/94e797a1daf727c51a8a61c91388dd52a29f0057/`
pair `lib/drpy2.min.js` (engine) and `js/drpy.js` (rule) for type 3. Both
addresses must match. Their public chart requests and response fields match
the native ranking adapter; this does not reproduce script IDs, page sizes
or personal lists. Neither script is fetched for recognition or run. The
original engine and rule remain part of the discovery ID on rescan, not an
active XBPQ rule or native configuration. A subscription search flag cannot
enable search on the browsing-only adapter.

The share catalog checks each configured mirror address before requesting it
through that same discovery policy. Both adapters limit the decoded response
body to 2 MiB during discovery, including responses without a declared length.
Normal browsing retains the previous response reader and size policy.
Local directory access still requires a
user selection in source management; a downloaded configuration cannot grant
filesystem access. Unsupported scripts are not executed. A previously stored
unsupported candidate must be scanned and validated again before enabling.

The discovery page labels the existing `unsupported` status as unavailable
for automatic validation. The row message distinguishes unsupported adapters,
manual setup and a required rescan. Counts and enablement use the original
status, independent of the label.

Remote XBPQ rules share twelve requests per scan, with four reserved for
indexed child configurations when present. The first scan interleaves
repositories, taking declared XBPQ rules before other eligible rule URLs.
Later scans rotate the last slot through the rest of that combined sequence.
A previously unknown API still requires a matching configuration in the
response; a spelling variant alone does not select an adapter.
Children use their own order before excluding URLs already
requested by the parent. Unused slots can still be backfilled. The optional
`xbpqRuleRound` counter defaults to zero and advances only on a completed
collection that scheduled rules. This covers stable selected configurations,
not every repository on GitHub.

Rule download and catalogue validation have separate limits. A successfully
hydrated rule can replace a redundant variant in a full per-configuration CSP
pool, but never the first member of another admitted adapter class. Across
configurations, the first representative of each class leads, then one per
distinct downloaded rule, then other variants. The 36 native slots still
reserve up to eight for CMS. A downloaded rule alone is not a successful
catalogue probe; leading classes may still exhaust the available slots.

For installed XBPQ records that predate rule addresses, check uniqueness
before filtering, mirror deduplication and admission limits. An unresolved
same-key rule cannot prove uniqueness, even if the API field is missing.
An inline entry with the old identifier cannot clear an installed rule URL.
An explicit saved URL remains stronger evidence than a matching rule body.

An XBPQ mirror keeps the existing candidate ID and its original provenance
together, even before installation. A failed rule download does not establish
mirror equivalence by URL alone. For older uninstalled rows that retained a
mirror ID but changed attribution, only a unique exact configuration URL, key,
API and explicit rule URL can link a new result to the saved row. The same
identity check applies before admission limits so an observed failure cannot
leave that row marked ready. No startup rewrite or new migration file is used.

An explicit rule that was not scheduled is `deferred`, not a failed check.
It cannot be enabled and has no check time. The status view recognizes old
budget-only failures without rewriting the file. A skipped check preserves
the last observed result for the same rule, but that result does not count
as a new success. Deferred rows fill unused configuration slots only. Actual
HTTP failures and timeouts remain failures. Diagnostics identify the failed
request or parsing stage without displaying rule bodies or URLs.

The SeedHub adapter also accepts an explicit bare HTTP(S) root in `ext`.
The reference adapter appends category and search paths to that root. A
literal file path is not a mirror. Preserve the existing `site` object forms,
mandatory proxy and public destination checks. Empty configuration still
requires a mirror. No default site is supplied.

An explicit `pan_html` subscription row uses the existing PanWebShare
adapter, with that row's HTTP(S) base as its only site. Import, refresh and
discovery share the conversion. The original API remains part of the discovery
ID so distinct sites with the same or missing key do not collapse into the
adapter name. For updates without a unique key, a shared adapter name does
not identify a site. Only an unambiguous configuration match can transfer
that site's state. A failed probe retained by manual import is not a validated
discovery candidate.

Drive badges use the adapter identity or a recognized share/file identifier,
never the display name. For installed GitHub sources, the saved provider ID
must resolve to a unique installed candidate. A multi-drive source gets a
generic badge until a selected line identifies a service. A badge does not
imply authorization, successful probing or playable media. These labels are
local Flutter presentation only; they do not influence validation or routing.

Some desktop configurations use type 3 for a plain MacCMS endpoint. Only
the recognized public VOD path and reproducible query templates without
extra script or rule fields enter ordinary CMS validation. The path alone
does not qualify a candidate: category and content responses must both pass.
Local demonstration URLs are not public sources.

For an unimplemented CSP adapter, a long bare Base64-like parameter is not
enough evidence of a relative rule file. Do not fetch it during import,
refresh or discovery, or spend a discovery slot on it. Explicit paths and
declared XBPQ rules retain their normal resolution. Preserve the candidate
ID computed by older clients. Hide an old synthetic rule URL only for a
matching unsupported, uninstalled row after verifying the configuration
directory and recomputed ID. Reading status does not rewrite the database.
This avoids a false request; it does not implement the unknown adapter.

## Alternatives considered

- Reuse all TVBox probes: script dispatch can ignore the strict client.
- Fall back to direct networking: contradicts the requested proxy requirement.
- Auto-enable successful results: overrides user source selection.
- Treat stored providerId as installed forever: removal makes a candidate impossible to reinstall.

## Consequences

Eight core tests pass with NO_PROXY=* and local HTTP proxy fixtures: request routing, no auto-install, revalidation/provenance/reinstall, unavailable-proxy zero-origin-requests, URL semantics, malformed data/redirect/response limits, interrupted install followed by retry on the newly bootstrapped state and newest-candidate retention. The UI test observes calls and only enables after a click; it also verifies reinstall and read notifications.

A separate real GitHub request through the configured local proxy completed in 7.69 seconds, found 24 script candidates and recorded two incomplete requests. All 24 were correctly unsupported; zero real sources were installed. This establishes external discovery transport for that run, not a usable remote native source or playback. Reconsider unsupported script handling only when its entire network path can honor this boundary.

A later external proxy run after the coverage follow-up read eleven repositories
and 39 configurations in 21.58 seconds. It retained 48 candidates: 23 native
catalogs passed, thirteen failed and twelve script types remained unsupported.
No candidate was installed; ten incomplete requests remained visible. Catalog
validation still does not establish playable media or future availability.

The scan-only keyring fallback is covered by a local proxy fixture that injects
a credential-read error, then observes three anonymous repository searches,
one tree, one configuration, and both catalog probes. It produced one ready
fixture candidate and observed zero Authorization headers. The focused Rust test
passes 1/1; restoring the former fail-fast scan read in an isolated mutation
copy makes the test fail before any fixture request. This verifies the injected
scan behavior and its regression guard, not a product GitHub scan or a live
public source.


## External application flow (v19, 2026-11-09)

The ordinary preview client scanned actual public GitHub through the required
global-proxy client: 12 repositories, 31 configs, 48 candidates and 24 validated
native catalogs. Seventeen incomplete requests produced the visible partial-result
warning. Five source configuration hashes were unchanged by scanning: no automatic
installation occurred. Script candidates remained unsupported and unexecuted.

The current Miuix candidate button manually enabled one validated source. Source
management rendered its GitHub repository attribution and enabled switch. The
switch disabled it; the row menu and confirmation then removed only that test
source. All 126 original provider ids and their enablement matched the pre-test
state (81 enabled). Home displayed two unread notices, its notification opened
the discovery page, and marking all read persisted zero unread. The removed
candidate again reported installed=false. Automatic discovery remained at its
original opt-out setting; scheduler behavior remains covered separately by local
proxy tests rather than pretending a daily external scan was observed.

`github-external-v19/result.json` and three existing-boundary captures under
`.probe/parallel-astra-1108` record this flow. It validates current mounted
callbacks and rendered/persisted outcomes, not OS pointer hit-testing. A socket
sample was taken after the scan and cannot prove packet routing; the strict
client construction and proxy contract tests define that routing boundary.
