# Agent Note: Windows consecutive danmaku tabs and no-animation preference

Status: implemented

Relations: extends [item 16 coverage](2026-11-27-windows-danmaku-coverage-audit.md)
and the [Windows plan](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md).

## Problem

本篇历史笔记的背景与问题见下文各节。

## Decision

Use the existing isolated profile and credential namespace with Windows v79.
No product source, animation duration, host input or desktop selection changed.

- v119 completes four rounds of Display / Sources / Advanced, twelve original
  tab actions. Every action reads and qualifies a fresh tree, then observes the
  selected tab and its content. Intervals are 0.522–0.801 seconds. The 24 sampled
  frames contain visible content; after the sequence starts there are no new
  fixture requests. Paused position remains 63 seconds.
- v122 repeats the twelve actions with the app's `pageTransition=none`
  preference. The 24 sampled images have exactly three content states and
  three indicator states; repeated samples of each tab are pixel-identical.
  The contact sheet was visually inspected. Every original tab action and its
  selected content passes; no new fixture request occurs. Paused position
  remains 66 seconds before and after closing the dialog. Intervals are
  0.771–1.627 seconds, including accessibility observation work.

Both complete runs have thirteen successful action/read steps, original
Ask/Quit exit 0, no forced cleanup and at least eight seconds of empty Job
observations. Seven database tables and original preference/disabled-provider
bytes are restored; JS hashes are unchanged. The 845 product inputs and 67
runtime/ZIP members still match v79. Both fixture servers exit naturally.

These samples do not prove every rendered frame. Neither sequence interrupts
an unfinished 180 ms animation, and the app preference does not test the
Windows system reduced-motion setting. Those scopes remain unaccepted.

## Retained failures and bounded tool changes

- v118 stops before the tab sequence because SetValue on an unactivated editor
  returns E_FAIL. Original Ask/Quit and restoration pass. Existing draft-save
  acceptance was not repeated.
- v120 completes the tab observations, but lease replacement returns Windows
  error 1175 before normal exit. Forced cleanup makes the full run false. Its
  images and original failure remain; profile restoration is verified.
- Lease v10 retries only errors 32/1175 for at most 150 ms, checking unchanged
  old/candidate JSON before retry. Other errors, changed files, stale leases
  and STOPPED states still fail. Nine controls include an actual reader that
  does not share DELETE. The original v120 occupying process is unknown.
- v121 performs eleven successful tab actions before the helper's eight-second
  overall sequence budget ends. It remains false despite 24 nonblank frames.
  Original Ask/Quit exit 0 and restoration pass. The successor gives the whole
  sequence twelve seconds; each target/content check and the outer fifteen-
  second helper deadline remain bounded. Existing qualification controls pass.
- In v122 the transport briefly reports a pending final read. An early finish
  attempt rejects the missing receipt before queuing a command. The same read
  subsequently passes; only then is finish queued. No UI action is repeated.

Evidence root:
`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`.
Results: `danmaku-rapid-tabs-actual-v119/result.json`,
`danmaku-reduced-tabs-actual-v120/result.json`,
`danmaku-reduced-tabs-actual-v121/result.json`,
`danmaku-reduced-tabs-actual-v122/result.json`, `lease-retry-v121/result.json`
and `rapid-tabs-helper-v122/result.json`. Action trees, native logs and
screenshots remain in the correspondingly named `smoke-runs` directories.

## Alternatives considered

- Counting partial observations as full acceptance would conceal failed exit
  or unfinished action sequences, so the original false results are retained.
- Changing product animation duration to accommodate the helper would alter
  the behavior under test. Only the observation tool's bounded budget changed.

## Consequences

Consecutive tab selection and the app's no-animation preference are accepted
within the stated scope. Animation interruption and in-flight search/binding
across line/configuration changes still need actual coverage. Full item 16,
the remaining plan items and ordinary real-profile startup remain open.
