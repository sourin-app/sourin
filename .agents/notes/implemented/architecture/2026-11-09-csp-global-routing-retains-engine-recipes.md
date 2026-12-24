# Agent Note: CSP clients retain engine behavior under global proxy routing

Status: implemented

The shared global settings panel follows
[configuration feedback ownership](../bug-fix/2026-11-11-global-proxy-feedback-ownership.md).

Applies: 2026-11-09, the shared CSP HTTP context and engines explicitly migrated to it.

Related: [fresh selected-source media verification](../testing/2026-11-17-current-source-media-decoder-verification.md)
adds bounded actual core-forwarded media evidence while retaining these recipes.

The [XBPQ request dialect decision](../bug-fix/2026-12-12-xbpq-request-dialects.md)
interprets configured content methods and bodies before this same transport;
it preserves the engine recipe and proxy failure boundary.

## Problem

Several installed CSP engines create their own clients with direct routing. A single global proxy setting cannot govern their requests unless that policy reaches the engine's actual request helper. Replacing every client with a generic one would also change engine-specific timeouts, redirects, cookies, headers and authentication state.

## Decision

`CspHttpContext` retains an engine-owned `ClientBuilder` recipe and receives the application's `ProxyStore` plus provider identity through the CSP construction paths. It caches a client by store identity, policy revision and provider id. Clearing an in-memory per-provider route increments the same policy revision as setting a route, so external engine caches cannot keep using the removed proxy. The durable global clear already delegates to the normal setter. A routing change rebuilds only the client; the original site instance, its session fields, mirror choice, counters and caches remain alive. Helpers obtain the current client before issuing a request. Build and policy errors return an error, without substituting an unconfigured client or retrying directly.

The default environment-proxy suppression remains in engine recipes. The application policy is then deliberately applied to that builder. This distinguishes an explicit global proxy from ambient environment settings. The [earlier fallback-client rule](../testing/2026-10-28-no-proxy-gate-can-be-bypassed-by-fallback-client.md) remains relevant, but the presence of `.no_proxy()` is no longer sufficient to prove application routing. The [provider identity wiring](../bug-fix/2026-10-17-plugin-http-ignored-per-source-proxy.md) remains useful even though user configuration is now global rather than separate per-source forms.

Native playback also preserves the core-selected route. Setting mpv's own
`http-proxy` to an empty string omits the FFmpeg option and still permits its
environment fallback. The shared native transport preparation explicitly writes
`stream-lavf-o=http_proxy=` before opening media and checks the nonempty option
readback, because the current media_kit setter discards libmpv's error code.
Unconfirmed configuration prevents opening the stream with a neutral error.
The main player, both live open paths and the independent marker preview await
this step and reject obsolete completion after the await. Existing demuxer
options and protocol allowlists stay intact. Application All-scope routing remains
owned by the core's local forwarding URLs; suppressing a second native environment
proxy does not disable that configured route. Non-native backends use their own
transport. An isolated test with the deployed DLL observes a false environment
proxy on the old settings, then origin manifest/segment requests and changing
software-rendered frames after the explicit empty AVOption. This establishes the
native routing boundary, not remote source availability or full-title playback.

Clearing an embedded live selection advances the same transport generation
used by both open paths and clears suppressed/pending starts. A native-policy
await that belongs to a cleared selection therefore cannot reopen the old
stream or publish its late failure after the widget has already stopped it.
The widget regression delays the real native property boundary, updates the
mounted stream to null, then releases the readback and observes actual
Player.open/play/stop/dispose calls. The same boundary covers initial/retry and
stream-switch opens, hidden return, disposal and a newer selection that remains
allowed to open. Native creation alone is replaced in that test; cancellation
and generation handling use the mounted production widget. This does not
establish real network playback or native UI acceptance.

The main player also gives every candidate start its own generation, because
quality selections within one episode retain the resolve and session generations.
A superseded precheck, native preparation, open completion or failure cannot
reopen an earlier candidate or replace the newer candidate's error state. The
mounted-page regression delays the existing HTTP precheck without network I/O,
selects the newer candidate through the rendered quality callback, then observes
the Media passed to the final open boundary in the existing probe mode. Ordered
selection remains a positive control. This covers candidate identity and
cancellation, not native decoding or real network playback.

The native hardware-decoder observer also invalidates its generation on page
disposal. It checks page ownership after each property await and before another
read, retry or diagnostic log, because checking only at the loop entrance lets
a ready result cross disposal into the final read and an empty result schedule
another retry against the disposed player. The same mounted-page fixture holds
the property read across real unmount and observes the next requested property;
a mounted ready result remains a positive control. This is observer lifecycle
coverage and does not establish hardware decoding.

Native startup configuration also retains its captured Player and checks page
ownership at entry and after every awaited configuration stage. Cache-directory
creation, native property writes and directory-size enumeration can outlive
page disposal; their late completion must not proceed into another property
write. Cache, zoom and Android subtitle-font helpers enforce
the same ownership condition when called independently. An already submitted
native operation may finish, but its result cannot continue the closed startup
chain. Zoom's original native-error diagnostic remains unconditional: lifecycle
cancellation must prevent the call, rather than hide a failed native attempt.
Active configuration values and error handling retain their contracts.
The mounted regression pauses the actual cache-directory listing, completes
real native disposal, then releases the filesystem stream. The old code reaches
the native disposed precondition and emits the zoom failure diagnostic. Its
mounted positive control reads the actual native zoom value after applying the
stored 125 percent setting. The first fixture's directory-factory recursion is
an instrumentation failure; the corrected parent-zone delegation establishes
the qualified lifecycle baseline. These tests use no native property seam and
do not establish rendered video or sustained source playback.

Migration is per engine, with local request observations. A wrapper's hook does not cover independent downstream cloud/share clients. Explicitly unavailable engines do not become playable by migrating their client. Counts and execution results belong to the implementation plan; this note does not claim every historical engine is covered.

The two anonymous playback adapters retain their engine-specific protocol as well as routing. The protobuf adapter signs the exact selected line and opaque episode value with the same SHA-256 request bytes as the public web client, using existing cryptographic dependencies without an additional runtime. It decodes the actual protobuf media field, preserves signed URL query bytes and keeps platform, login and membership rejections as failures without reflecting private payloads. The encrypted episode adapter holds one anonymous identity per engine instance, supplies the public client headers, decrypts the episode envelope, verifies the returned pid and permission, and signs that selected pid/scid before decrypting the returned media and headers. It neither switches episodes nor rotates identity in response to denial or limits. Both use their existing CspHttpContext. Registration, catalog retrieval, media resolution and real decoder frames remain separate acceptance stages.

Selected-episode parser routing (2026-11-10) retains the complete declared recipe in a versioned episode identifier: content and line identity, selected payload, index/nid, parser list and line UA. Legacy composite identifiers remain readable. The app-form adapter now resolves its declared parser through CspHttpContext with the protocol timestamp/signature; parser-returned UA overrides the line UA. Requests keep the configured route, stop on explicit access rejection, and use bounded sequential fallback across declared parsers only. No preliminary media GET or duration-based preview classification is added.

The encrypted-episode adapter similarly preserves content identity and the exact selected pid. Historical raw pids require an adapter-owned opt-in: CspSite defaults to rejecting that shortcut, and CspProvider consults it only when the caller explicitly supplied a nonempty episode_id. Ordinary content-id requests still perform detail lookup. This avoids a class-specific bridge branch and requires no history rewrite. Loopback regressions exercise real detail, selection, provider dispatch and parser requests; adapter-only play tests had missed the selected pid being reinterpreted as a content id. These contracts do not establish complete native-title playback, which remains a separate acceptance check.

The encrypted-episode adapter also applies its reference client's media-address normalization after decryption and before returning candidates. Recognized media values in that protocol's domain family use its canonical HTTPS origin; m3u8 identifiers receive the required suffix, and supported relative paths or bare identifiers resolve within that origin. Original query spelling, repeated keys, literal plus signs and existing escapes survive unchanged. This source-specific step preserves media headers, episode identity, permission checks and configured transport; it does not change global image or demuxer policy. Unsupported nonmedia routes remain unchanged, while invalid schemes and credential-bearing URLs remain errors. Candidate-envelope regressions observe returned addresses, including unrelated-host controls. They do not establish sustained native playback.

The [anonymous precheck command](../feature/2026-10-31-tvbox-pan-check-precheck.md) captures an immutable transport for each operation, including its separate Baidu recipe. Its result and cooldown namespaces include the store, originating provider and policy revision. This differs from the long-lived engine adapter because one check batch must not change route between protocol hops. Share listing uses that operation's drive/Baidu/Xunlei clients for pagination and nested folders. Selected-file playback scopes the same immutable checker around the provider resolve future, so inner share helpers, transfer, download and video fallback inherit the captured clients. The scope is Tokio task-local (not OS thread-local); no background task is introduced. Listing during that resolve also reuses the existing operation rather than recapturing a changed policy. Unbound compatibility callers retain the original direct client recipes; failure to build an application-bound operation fails before network traffic.

The FFI cleanup dispatcher captures the current application proxy and scopes all drive cleanup in the same future. It deliberately does not move this path through `with_state_async`, which would switch the execution thread and lose existing thread-scoped credential/endpoint fixtures. Cleanup still uses the original owner/account/endpoint ledger; routing does not broaden deletion rights. A failed delete keeps its ledger entry for a later routed retry. This boundary concerns cloud API routing; media proxy scope is still controlled separately by the global proxy setting.

PanWebShare checks unsuccessful HTTP status before collecting the body. Rejected endpoints may send truncated chunked bodies; collecting those first hides the received status behind a body decode error. Successful responses still use the original decompression behavior, and mirror attempts retain the existing request/total budgets and sticky selection. A failed refresh preserves cached content.

PanWebShare validates each successful response through the existing home, category, search or detail parser before accepting that mirror. An HTTP-200 error page therefore continues to the next configured address, and only parsed content earns sticky priority. Covers retain the final response URL of that successful attempt. Existing parser criteria are unchanged, including a valid homepage with categories but no initial items. All-invalid responses preserve per-mirror reasons under the same request/total budgets; no direct-route fallback or invented address is introduced. Local HTTP regressions cover all four entrypoints, redirected backup cover bases, repeated priority, all-invalid responses and the valid-empty-home control. A built-DLL FFI check additionally exercises import, catalog, search, detail and the proxied cover decoder without cloud-account operations.

The shared subscription downloader also keeps its proxy when trying user-configured backup addresses. Its GET requests carry no account authorization. An HTTP 401/403 response describes that endpoint's failure and therefore permits the next declared address, rather than terminating the whole subscription. Validation still stops a JS update on a different plugin id. Existing time/size limits, response validation and successful-address persistence remain in force; [TVBox subscription lineage](../bug-fix/2026-11-01-tvbox-subscription-lineage-adopt.md) remains a separate identity concern.

## Alternatives considered

- Use one default client for every engine: changes redirect/cookie and request behavior that some engines rely on.
- Reconstruct the whole site on policy changes: loses session identity, signed-request counters and mirror preference.
- Retry directly when the proxy fails: contradicts the chosen routing policy and makes failures misleading.
- Treat source-shape checks as full coverage: misses separate helpers, runtime/restoration construction and downstream clients.

## Consequences

Tests observe actual local proxy/origin requests, preserved headers and content, policy hot changes, construction paths and zero direct requests when the configured proxy fails. Compression and truncated-body fixtures distinguish HTTP rejection from successful-body decoding. They establish routing and lifecycle behavior, not remote availability, third-party playback or cloud-account flows.

Local protocol regressions observe selected-episode requests, response envelopes, stable anonymous identity and early permission rejection. An HTTPS proxy CONNECT request cannot establish origin-request headers: the HTTP-only local test origin observes the real GET through the same private resolver chain. The optional network decoding test resolves through production Rust and immediately invokes a bounded installed decoder. It explicitly suppresses ambient proxy variables for that direct diagnostic, independent of application proxy settings. Optional private URL/header output uses a new file under the repository probe directory and is never printed. A resolved URL or readable playlist does not count as playback success; failed or timed-out decoding remains incomplete acceptance, and tool decoding does not establish native player acceptance.

The note audit found the routing/fallback decisions and subscription lineage partially overlapping and retained them. Source-composer, source-override, intro-marker and URL-diagnostic notes concern separate paths. No existing decision is wholly absorbed or archived. Reconsider the per-engine adapter only if all engines can express their distinct builder and state requirements through a shared typed transport contract.

[Homepage failure feedback](../bug-fix/2026-11-09-home-cache-and-section-failure-feedback.md) separately keeps request failures distinct from successful empty catalogs and retains already loaded cards. A readable failure card does not establish that an upstream endpoint has recovered.


The [AppDrama public protocol](../feature/2026-11-11-app-drama-public-protocol.md)
replaces that class's fixed unsupported implementation while preserving this
routing/configuration contract. Real-service playback remains separately verified.
