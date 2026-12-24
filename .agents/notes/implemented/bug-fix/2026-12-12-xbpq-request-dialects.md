# Agent Note: XBPQ content requests preserve configured request dialects

Status: implemented

Date: 2026-12-12. Applies to XBPQ content requests in the continuation of
`76766f5c706be5515aad45f04ca1d156f5aa1150`.

## Problem

The XBPQ adapter sends category and detail requests as GET and refuses search
templates containing `;post;`. Public rule syntax expresses form and JSON-object
POST requests through the same templates. Treating that syntax as a URL or
refusing it prevents the request from reaching the configured endpoint. Replacing
parameters before separating the method and body also lets search text change
request boundaries or receive a second round of encoding.

The category template can also contain a `;;` separator followed by rule
options. These options do not belong in an HTTP URL, and stripping them without
retaining their effect can falsely present an unsupported rule as working.

## Decision

Category, search and detail use one content-request parser. It separates the URL,
method and body before substituting parameters. Ordinary templates use GET;
`;post;` templates use form fields or a JSON-object body, including an empty form
POST. Form fields split at their first `=`, retain the remaining value, and use
the final value for repeated keys. The existing reqwest encoders encode form and
JSON values once. JSON placeholders preserve string escaping and allow numeric
page values. Remote rule files continue to use GET.

For a declared XBPQ adapter, a compact `分类url:...,分类:...` value is inline
configuration, not a file relative to the subscription. Split delimiters
before decoding keys and category data. Do not form-decode literal `+` or
decode escapes in the URL a second time. These two fields do not identify
an unknown adapter as XBPQ.

Category names and IDs can also be two parallel `&`-separated columns
(`分类`/`分类值` or `class_name`/`class_value`). A missing, empty or `*`
value column uses names as IDs. Reject unequal lengths or empty elements
instead of shifting later IDs. Legacy `name$id#...` entries keep their own
grammar, including literal ampersands inside IDs.

Category pagination accepts one non-negative start (`起始页`, `qishiye`
or `firstpage`). Compute the physical page with checked arithmetic, validate
the response against it, and return the logical page. A trailing bracketed
absolute URL, optionally prefixed by `firstPage=`, applies to logical page
one only. Validate both templates and require the same static public HTTP(S)
origin before either request. Search paging is independent. Neither syntax
fills missing selectors in a partially specified extraction rule.

Category-only rules can use the default HTML catalogue when image and text
links within the same list item agree on both title and same-origin target.
Resolve relative links against the final response URL. An isolated banner,
an unrelated attribute such as `data-title`, or an incomplete set of explicit
selectors is not sufficient. This fallback supplies no search rules.

For the same category-only configuration, detail can pair a tab with its
episode list when the numeric work ID matches every linked episode. A distinct
`xbpq-page:` episode ID lets the provider preserve an explicit selection.
Both page requests require the category origin, retain proxy routing and
reject redirects. Existing explicit selectors and legacy direct IDs keep
their behavior.

The player accepts one static declaration block whose `vid`, `vfrom` and
`vpart` match the selected page. Only a public HTTP(S) `now` value with a
media path ending in `.m3u8` or `.mp4` is eligible. `next` cannot stand in
for the current episode. Duplicate declarations, dynamic expressions and
conflicting assignments fail closed. No JavaScript is executed. This covers
one observed HTML dialect and does not establish that the CDN will play.

Requests retain URL validation, the engine recipe, configured proxy routing,
failure without direct fallback, HTTP status handling, bounded responses and
UTF-8 validation. Search rejects credential-bearing URLs, non-HTTP schemes,
host placeholders, fragments, unresolved placeholders and unsupported URL
instructions before sending a request.

An explicit root-relative GET search can use `主页url` when it is a public
HTTP(S) origin matching the static category origin. Only a single leading
slash, mode `1` or no mode, and explicit row/title/link selectors qualify.
The resolver retains the original template until substitution, so path and
query placeholders use the existing single-pass URL encoding. Requests use
the same non-redirecting, proxy-aware page client as same-origin detail.
No category path, rule-file origin, default HTML selector, JSON search,
secondary cut or relative playback rule is inferred.

Explicit catalogue rules can return root-relative detail IDs from both
catalogue and search. Preserve the extracted ID for identity and resolve it
only when requesting detail. Without a non-empty `链接前缀` or a link suffix,
the same validated homepage root can supply the origin for a single-slash
path. Use a non-redirecting GET with the current proxy, not a request
template. Reject malformed escapes, dot segments, method instructions and
ambiguous origins before issuing a request. Absolute addresses and existing
explicit prefixes retain their original behavior. Resolving the detail URL
does not invent playback selectors when `播放链接` is absent.

For HTML with `搜索后缀` present, the adapter accepts only explicit mode `1`, a
non-suggest/non-ajax search URL, and an HTML row selector with a tag boundary.
The right delimiter can be the next literal opening tag. For this form, the
left delimiter may stop inside a quoted attribute. Only common markup and
simple quoted attributes qualify. These delimiters remain plain text for
the existing extractor. They do not introduce a DOM or script engine.
It keeps the field out of the request URL, extracted HTML link, and returned
detail ID. HTML remains the only request path: an empty HTML result is an
error and does not invent a JSON/suggest retry. `搜索链接前缀` and
`搜索链接后缀` remain separate fields and are not interpreted by this branch.

Explicit same-origin GET templates for `/ajax/suggest` and `/index.php/ajax/suggest`
can use the default JSON `list` fields `id`, `name`, `pic` and `remark`.
Require mode `0` or an omitted mode, one `wd={wd}` parameter, and a root-relative
`搜索后缀` before the ID. Only an explicit `搜索链接后缀` supplies the extension.
Catalogue paths retain their own suffix. Reject mixed selectors, unsupported
headers, ambiguous keyword parameters and unsupported options before sending.
An empty list is valid. A nonempty list without any usable ID/title pair fails.
The shared suggest parser applies its limit after validating IDs and resolves
relative pictures against the search response URL for XBPQ.

HTML search with explicit mode `1` can reuse the catalogue's array, link,
title, subtitle and picture selectors together when all five search selectors
are absent. Require a configured category, an HTML row boundary and valid
title and link selectors. A partial search selector set, `||` overrides,
category options or JSON-specific fields disable this fallback. An empty
`搜索后缀` does not introduce a JSON ID prefix. See the public
[XBPQ search field notes](https://github.com/hjdhnx/hipy-server/blob/db3ab2db4bacf0a8c65f3d6b1bc4c3c968a03f2f/app/t4/files/xbpq_libs/XBPQ详细说明.json#L151-L156).

An AJAX endpoint can return a fragment of HTML. For catalogue reuse allow
the marker in a same-origin GET path ending in `.html` with a search term
in the query. Keep suggest separate. Require actual markup before reusing
catalogue selectors; JSON and JSONP wrappers are not HTML. The original
public sample returned one fragment whose title and detail path both
matched the first catalogue item. The outer `searchable` switch still wins.

`搜索请求头` accepts one explicit `User-Agent$VALUE`, including `MOBILE_UA`.
The override applies to HTML and suggest requests only. The ordinary UA is
used for catalogue, detail and playback. Reject bare values, other headers,
chained entries and control characters before advertising search. In the
Video-interface reference, `searchContent` sets the search stage at `001e`,
`j` selects `F` at `0066`, and `F` reads the search header at `0023`.

Category templates split `;;` into an HTTP template and the raw options for
that configuration. Neither the shared adapter nor the HTTP request stores
mutable rule options. Mixing `;;` with `;post;` in one category template is
rejected because the reference does not establish a precedence. Search and
detail still use the ordinary GET/POST template parser, without inheriting a
category URL or body.

An explicit User-Agent takes priority. The default is desktop, or mobile when
the rule has `a`. The reference has no separate bare `m` extraction switch.
Accept `m`, `ma` and `am` for catalogue and search, retaining the usual
User-Agent precedence. These options do not establish a playable media URL.

Accept exactly `k`, `ak` and `ka` for ordinary HTML catalogue or non-quick
search requests. Check each stage against its own explicit array, link and
title selectors. A subtitle alone cannot supply a missing title. The array
can start within a class attribute when the right delimiter is a literal
closing tag such as `</a>`. The existing opening-tag boundaries also qualify.
Search requires mode `1` or an omitted mode and retains the existing template
checks. Keep all matching rows, including rows after recommendation text,
and leave titles unchanged. Never add a fallback selector or retry an empty
result. Root-relative search uses the search checks independently of the
catalogue selectors. Root-relative detail still requires a valid catalogue.
Both start with the same non-redirecting client and same-origin checks.

For an explicit root-relative detail or episode page only, a permanent HTTPS
move can be confirmed by a second GET of the configured first category. Both
responses must independently return one 301 or 308 Location to the same public
HTTPS origin and preserve their respective paths, without queries, fragments
or nonstandard ports. Only the built-in desktop/mobile User-Agent is forwarded.
The destination is fetched once without further redirects. No redirect target
is cached or persisted. Episode IDs retain the configured origin and the final
page supplies the media Referer. Default extraction and root-relative search
do not opt into this behavior.

When the existing direct extractor returns no links, explicit tab and playlist
selectors can identify parallel groups of root-relative episode pages. Require
unique labels, one distinct route sid per group, unique nid per line and a
matching work ID throughout. Preserve display order even if the sid values are
out of order. Unsupported transformations, mixed groups and incomplete rows
fail without guessing a line. Only a declared static player URL transformation
or an absent one can select this mode. Never execute page scripts.

The [MacCMS route](https://github.com/magicblack/maccms10/blob/f29bb61e052af248241871a06f30d4d751708a00/application/route.php#L261-L270)
and [player assignment](https://github.com/magicblack/maccms10/blob/f29bb61e052af248241871a06f30d4d751708a00/application/common/controller/All.php#L889-L959)
bind the current top-level `url` to `id`, `sid` and `nid`. Require all three
to match the episode path, `flag` to be `play` and both `points` and `trysee`
to be zero. Decode the declared encoding once using the corresponding
[mac_escape format](https://github.com/magicblack/maccms10/blob/f29bb61e052af248241871a06f30d4d751708a00/application/common.php#L1880-L1893).
Reject conflicting declarations and never substitute `url_next` or a nested URL.

Default extraction, incomplete selectors, JSON mode and mixed options such
as `akm0` remain unsupported with `k`. Reject unsupported rules before content
requests. Reject JSON and JSONP object or array responses before extraction.
The discovery mapper
retains just the exact catalogue limitation message for XBPQ; arbitrary option
text and upstream errors never become part of that message.

Playback propagates rule loading errors. The `m0` option disables a particular
MacPlayer branch in the reference. The Rust adapter cannot yet establish an
equivalent branch, so it returns an explicit playback limitation for rules with
`m0`, even if a URL looks like a media file. This is an implementation limit,
not a claim that the protocol excludes direct streams. Rules without `m0`
retain the existing candidate contract without an extra network request or a
suffix allowlist. A returned URL is not evidence of a decoded frame.

The request syntax follows the public `sB` implementation in
[`hjdhnx/hipy-server@db3ab2db4bacf0a8c65f3d6b1bc4c3c968a03f2f`](https://github.com/hjdhnx/hipy-server/blob/db3ab2db4bacf0a8c65f3d6b1bc4c3c968a03f2f/app/t4/files/xbpq_libs/xBPQ.java#L1446-L1474).
Its `Ry` method also distinguishes explicit, desktop and mobile User-Agents.
The separate fixed reference for rule options is the XBPQ implementation in
[`jialaolian66/Video-interface@edf6d26a63ec855470e16badfa3327435e865c37`](https://github.com/jialaolian66/Video-interface/tree/edf6d26a63ec855470e16badfa3327435e865c37),
DEX SHA-256 `1cb87a4c92e69c505dd4c1897a299cc161ddc78fddad5e511c2bd26e28a71824`,
methods `init`, `G`, `v`, `e` and `playerContent`. Its `searchContent` branches
at instruction offset `00ea` between ordinary HTML and suggest handling;
`0760` tests for empty HTML results and `08a0` reads `搜索后缀` in the later
JSON-ID path. HTML uses the separately named search-link prefix and suffix.
In `v`, offsets `020b` through `020f` clear the search term and quick flag for
ordinary categories. A non-empty array at `0669` skips the default selectors.
The HTML title filter at `0aa8` requires `k`, quick search and a non-empty
term. With `k`, `1008` skips the title annotation. The separate explicit
HTML branch in `searchContent` tests the option at `052f`, `0900` and `0c5f`.
The fallback in `e` at `002e` through `007c` is outside this implementation.
Static branch evidence is not proof of complete XBPQ extraction or playback parity.

The historical 400XBPQ DEX in the same fixed Video-interface revision
(SHA-256 `a82f5c1844ec929e83f00091863ce33f4255c54692b8412dde1ec3721471ccd2`)
prepends `主页url` to a non-HTTP search address in `searchContent` at offsets
`00a8` through `00c2`. The [public Java implementation](https://github.com/hjdhnx/hipy-server/blob/db3ab2db4bacf0a8c65f3d6b1bc4c3c968a03f2f/app/t4/files/xbpq_libs/xBPQ.java#L1530-L1538)
does the same. In that same 400XBPQ DEX, `detailContent` offsets `0038` through
`0065` prepend `主页url` to the third ID component unless it starts with
`http` or `magnet`. Offsets `08ea` through `0914` and `0951` through `0971`
of the catalogue extractor test the resolved prefix and suffix lengths;
an empty string means no affix. Non-empty unimplemented aliases are not
treated as missing. The root-only and same-origin checks deliberately accept
a narrower subset than that concatenation.

The note audit retains the partially overlapping
[CSP routing recipe decision](../architecture/2026-11-09-csp-global-routing-retains-engine-recipes.md):
that decision owns transport and client policy; this decision owns template
interpretation before the same transport. No existing note is wholly absorbed.
The proposed Windows/CSP handoff still owns end-to-end acceptance. The existing
GitHub discovery, direct episode identity and selected-line notes concern
independent collection, dispatch and selection behavior; their decisions remain
in force.

## Alternatives considered

- Implement POST only for one search configuration: leaves category and detail
  templates inconsistent and adds a site-specific exception.
- Substitute parameters before parsing: lets input become method/body syntax
  and makes correct escaping depend on the input text.
- Rebuild a client for POST: bypasses the existing engine and proxy policy.
- Use only the URL or its suffix to infer `m0` compatibility: neither establishes
  which playback branch the reference would use, and suffix-only checks reject
  valid opaque signed streams.

## Consequences

Loopback HTTP tests observe the actual method, URL, Content-Type and body for
category, search and detail, including special characters, JSON strings,
numeric pages, empty POST, duplicate form keys and values containing `=`. They
also cover refusal before sending, HTTP errors, bounded UTF-8 handling, remote
rule GET and configured proxy failure without fallback. Option tests cover
stage-specific refusal, per-rule User-Agent selection, catalogue URLs without
option suffixes, mixed syntax, `m0` scope and rule loading errors.

HTML search tests preserve POST boundaries and both absolute and relative
extracted IDs when a JSON-only suffix is configured. They verify the subsequent
absolute detail request, no requests for blank keywords or excess pages, no
JSON retry for empty HTML, and refusal before HTTP for missing or non-string
modes, unsupported branches, invalid selectors and separate search-link affixes.
Rules without the JSON-only suffix retain their previous mode behavior.

Root-relative tests inspect the GET target and body through a loopback proxy,
change the configured proxy, preserve a 502, and stop on the first 307.
They reject missing selectors, ambiguous search directives, host substitutions,
non-root homepages, non-public targets and mismatched origins before HTTP.
Detail tests pass the same relative ID through catalogue and search, check the
exact GET after a proxy change and extract one configured episode. They also
cover rejected paths, HTTP errors, no redirect, and absolute and prefixed IDs.

These tests establish request behavior only. A newly built candidate still requires anonymous GitHub
discovery, enablement, independent reopen, catalogue, search, detail, actual
playback and audio checks on an ordinary desktop. Existing candidates and build
success do not satisfy that acceptance.

Revisit the parser when a fixed public reference and actual request receipt
establish another request dialect, while preserving the same routing and input
boundaries.
