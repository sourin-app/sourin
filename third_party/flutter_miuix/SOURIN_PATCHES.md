# Sourin patch to flutter_miuix 1.3.0

This directory contains the actual upstream Miuix Dart implementation and all
seven shaders, imported from the pub.dev 1.3.0 source release. The upstream
LICENSE, copyright / SPDX headers, README acknowledgements and package name /
version are retained. Six explicit patches change upstream code: the glass shader, its Dart loader, text-field focus/naming, slider thumb geometry, snackbar leading content and pressable feedback allocation.

`UPSTREAM_FILES.json` records every included and excluded release file, its raw
byte size and SHA-256, and the verified release archive hash. The 136 retained
files include the complete lib, shaders, test and upstream root documentation.
Only the 22 example files are omitted; the runtime pubspec and library do not
reference the example font, image or source. No SDK or pub-cache files are used
at build time for this package once the app resolves its local path dependency.

The shader patch is `patches/0001-impeller-material-loop.patch`. It retains the
original material block under SKIA_GRAPHICS_BACKEND and uses the validated
single-call-site loop on the other backend. Uniform order (53 float slots), the
sampler and wide-sampling loop are unchanged. All other shader bytes and all Dart bytes except the loader, text field, slider, snackbar and pressable
match the upstream inventory. `SOURIN_PATCH.json` binds the original, compare2
candidate, downstream annotation, final shader, patch and manifest hashes.

The final shader equals the frozen compatible-loop candidate plus the explicit
two-line Sourin modification notice. The candidate has CRLF endings while the
upstream shader has mixed endings; the patch records those byte differences.
Preserve bytes at checkout (the root repository owns its .gitattributes rules).

From the repository root, verify without writing or running a toolchain:

```powershell
python tools/verify_miuix_vendor.py
python tools/verify_miuix_vendor.py --archive PATH/TO/flutter_miuix-1.3.0.tar.gz
```

The optional archive must have SHA-256
`79557980f191131888dd6b164d460d03a70e9cae1cbce9799046942ef4719513`.
The verifier checks all retained bytes, detects missing/extra files, reverses
and reapplies all six patches exactly, reconstructs the original shader, and
checks the frozen candidate after removing only the modification notice. The
second pinned patch is independently reversed and replayed against the exact
original loader from that same upstream manifest. With
`--archive`, it also checks all 158 release entries against the source archive.
It performs no downloads and writes no files. Reconstructing from that archive
consists of copying only the included paths and applying all six patches;
`git apply --directory=PATH/TO/NEW/PACKAGE patches/0001-impeller-material-loop.patch`
can be used from a directory containing the patch, with a fresh upstream copy. Apply `patches/0002-demand-glass-background-programs.patch`
the same way after the shader patch.

Parent-reported compare2 used task-local material assets: 24/24 cases had zero
pixel differences and the repetition / alpha positive controls passed. This
does not establish production-package rendering, Skia runtime acceptance or a
cold-start speedup. A fresh production build and runtime checks remain required.

For upgrades, obtain and verify the new explicit upstream release, rebuild the
inventory, rebase all six patches, review loader/uniform changes and repeat
backend, pixel and startup validation. If upstream adopts the fix, remove this
patch and update the dependency source. To revert this revision, reverse all six
pinned patches and update the patch metadata / dependency binding together.

## Background program demand loading

`patches/0002-demand-glass-background-programs.patch` changes only
`lib/src/theme/miuix/components/miuix_glass.dart`. A surface without a backdrop
cannot sample the `glass` or `blend` program, so it loads mask/stroke/shadow/rim.
A surface gaining a backdrop requests the full set while retaining already
loaded contours; the same State repaints after completion. Requests for the same
program share a Future, including failed attempts. Stale completions cannot
mark a changed or disposed State ready. Public `load()` and `isLoaded` retain
the full-set contract. Partial load failures keep per-program fallback and a
recorded error. Shader bytes, uniforms, style, sampling and draw paths are intact.

The app regression mounts the actual widget, verifies the background programs
are absent initially, adds a real image to the same State, verifies sampled
pixels and full loading, removes the background and verifies the original
pixels. Startup and native surface rendering must also be measured; the byte
verifier is not a performance or visual acceptance test.

## Text-field focus semantics and optional editor name

`patches/0003-text-field-focus-semantics.patch` is one complete upstream-to-final
patch for `lib/src/theme/miuix/components/miuix_textfield.dart`. It retains the
2026-11-16 exclusion of only the outer padded focus gesture from semantics.
Pointer taps still use the original enabled/disabled gate and focus callback;
the actual inner TextField keeps its editable role, value, focus and actions.

The 2026-11-22 revision adds only an optional `semanticLabel` constructor/field
and a naming wrapper immediately around that actual editor. With no name the
original subtree is returned unchanged. A name is merged through
`Semantics(label: label, child: field)`; controllers, onChanged, enabled/readOnly,
native editing actions, visual label, colors/layout and all shaders remain
unchanged. The patch includes both the original pointer-only focus change and
this naming delta, so it replays directly from the original 1.3.0 file.

All identities below hash exact raw bytes, including CRLF. No normalized digest
is substituted for a source or patch pin:

- Upstream: 13441 bytes, `fdff76549dbb0120fa150080f1a7dee46121613a5e728c8c5cd831c95d02491a`.
- Focus-only predecessor: 13776 bytes, `f81b2a374555537e667b680b976e4bd9ec640025720c6009608cacb942baa008`;
  its 877-byte patch: `ac4bdf3f1a1702df6d52ab9d3dc06f18535e3668d19e4f3a03afc25a563ee9f3`.
- Final named editor + placeholder visibility fix: 14921 bytes, `368d2872da567902133c3ccf833db81502123f9b3348d71d34ecc7b1a8569dff`.
- Complete 4518-byte patch: `a482cb771df665b11ce2492107d81571664ce612a0f30f6fcb16c948b76eaa77`.

`SOURIN_PATCH.json` binds revision `sourin-text-field-semantics-v3`. Its
`textFieldSemanticsPatch.focusOnlyPredecessor.patchUtf8` preserves the entire
previous patch with escaped original LF header / CRLF body bytes; UTF-8 encoding
that string reconstructs its fixed raw 877-byte hash. The verifier independently
reverses/replays the final patch against the original inventory and also
replays/reverses that pinned predecessor. This keeps both prior and current
source lineage reproducible without adding another vendor file or trusting a
hash inferred from whatever source happens to be present.

Apply the complete third patch after the other two when rebuilding a fresh
upstream package; reverse the complete third patch to restore exact upstream.
Use the existing read-only verifier commands above. Source-byte replay is not
widget-test, native edit/save, production-package or shutdown acceptance; those
checks remain separate and must be performed by root for the changed source.

## Slider thumb geometry and existing formatting

`patches/0004-slider-thumb-geometry.patch` registers the already changed
`lib/src/theme/miuix/components/miuix_slider.dart`. The original is the
authenticated 1.3.0 inventory entry; root extracted matching raw bytes from the
existing tracked base. This registration changes no working slider behavior.
The complete one-file patch includes existing formatting plus optional
horizontal thumbRadius/painter hit-knob and clipping changes. Original axis
inset/value mapping, vertical/range defaults and gesture ownership remain.

- Original: 55653 bytes, `b19f2f30cc96c480f88234ca21090b3b5223c874b0605fac2da54aaa44723d13`.
- Current: 56687 bytes, `81b08351465e50c0e462d02d4449afaa78a802e8f7d1b841f91aac4dbff9a676`.
- Patch: 22039 bytes, `3b04408997c8905f6c398bf3552c7c4f2934ea998c608c4c70209fd308fdf827`.

## Snackbar leading content and existing formatting

`patches/0005-snackbar-toast-layout.patch` registers the already changed
`lib/src/theme/miuix/components/miuix_snackbar.dart` from its authenticated
22382-byte upstream entry. It includes the existing optional leading content
slot/directional padding and formatting, retaining the real Snackbar message,
action/dismiss callbacks, queue and timing. No working source is rewritten.

- Original: 22382 bytes, `dacdfc14e5344d11e9e5422fdbe93c4346de8c8efbd1a556707b693dc04821ef`.
- Current: 22572 bytes, `51820eea97187cb049145f43ae18b5a52eac268175c5ff1dad59f5c883a14327`.
- Patch: 3197 bytes, `35f19caae9e7254db8edbfee1430b39bb2ee11ddeee01acb7bb039ce9951b7da`.

Both metadata bindings pin revision, original/current/patch raw SHA-256 and
sizes. The verifier checks each fixed binding and payload, reverses to exact
UPSTREAM_FILES.json hash/size, then replays to exact current bytes. Other files
retain their original inventory checks; the text-field current and focus-only
predecessor double replay is unchanged. Apply 0004 and 0005 after the first
three patches when reconstructing upstream; reverse all six to restore the
six authenticated originals. No upstream file or inventory entry is replaced.

Updating the inventory to current source would be shorter, but would erase the
authenticated upstream identity. Explicit reversible patches retain that
identity and reconstructible working behavior, at the cost of two more pinned
payloads and round-trip checks. Root performs the real verifier and runtime
checks; data-only patch replay does not imply those checks passed.

Preserve raw CRLF in existing text-field source and patch body where pinned by
vendor -text/-eol. Do not replace it with a normalized LF digest or rewrite
source endings. Root may explicitly use git diff --check with cr-at-eol to
permit only genuine CR line endings while retaining checks for actual trailing
spaces; this does not mean the default diff check passed.

## Pressable optional-feedback allocation provenance

`patches/0006-pressable-allocation.patch` registers the existing 2026-11-19
lazy sink/tilt controller change in `lib/src/theme/miuix/foundation/miuix_pressable.dart`.
The authenticated original comes from the exact pinned 1.3.0 release archive,
not Git HEAD, which may already contain downstream changes. Its original hash
and size remain in UPSTREAM_FILES.json. No working source behavior is changed.

- Original: 13353 bytes, `273fc0997f9aa6baaaee45a645c3d7e55b8452cd0f7f7b3ec71cdac9b7c901b1`.
- Current: 13500 bytes, `9809f24b9b1971403241951ac29452509a406483439ed63f5cfee7d931108bd5`.
- Complete patch: 1795 bytes, `c998c31d30cc9e2335cbe91b6b3da180b49e6cd774b8558041e1f5640d28c2f4`.

The overlay controller remains immediate. Optional controllers are created
on first use, retained for subsequent modes, and disposed only if allocated.
The complete two-hunk patch preserves original event, keyboard, focus, semantic
and animation contracts. Metadata and verifier pin original/current/patch
hashes and sizes and require both exact reverse and forward byte reconstruction.

Updating the inventory from HEAD would be convenient but would erase archive
provenance. The complete patch retains the authenticated original and existing
behavior, at the cost of another pinned payload and round-trip check. Apply
0006 after the first five patches when rebuilding an authenticated upstream
copy; reverse all six patches to recover the six original entries.

Root must retain the full archive gate: pass `--archive` with the authenticated
`flutter_miuix-1.3.0.tar.gz` and verify all 158 included/excluded release entries.
The immutable archive SHA is `79557980f191131888dd6b164d460d03a70e9cae1cbce9799046942ef4719513`.
No SDK/cache/HEAD fallback or unpinned source acceptance is introduced. Data-only
patch replay is not an executed archive gate, a widget test or runtime acceptance.
