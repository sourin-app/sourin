# Windows external-video binding ownership

Status: implemented; matching package and actual Windows successor pending

Related: continues [completed-search session ownership](2026-11-26-windows-danmaku-completed-search-session.md)
and [unbind cache and empty frame](2026-11-27-windows-danmaku-unbind-cache.md).

## Problem and change

After in-place playback replacement, external-video import, selected page and
automatic binding lookup still used the original widget's work key. Import
also persisted inside its async core helper before the player could reject a
stale response. A late older import could overwrite a newer choice; metadata
and manual refresh could survive removal or a session change.

These paths now use the current provider/work, episode and request serial.
The core helper checks the owner's validity before writing preferences.
Session changes clear external metadata; detached controls reject actions;
closing/back/Esc cancels pending work. The loading state remains active through
feed aggregation so closing during that final await also cancels its output.
External-panel removal shares the route unbind path, preserving other feeds.

## Evidence

Evidence root:
`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`.

- `bili-ownership-red-v100` preserves a test compilation mistake (a void probe
  was treated as a boolean), not a product result.
- `bili-ownership-red-v100-r2` preserved seven valid business failures and an
  invalid removal fixture. The latter initially tried to remove a nonexistent
  binding; the corrected fixture starts with a real existing mapping.
- `bili-ownership-green-v100-r2` passed ten mounted-player cases: current work
  import/page, content/episode/remove/close during import, reverse replies,
  detached controls, current binding reload, late metadata and panel removal
  with an in-flight update while retaining the native feed.
- `bili-ownership-adjacent-v100` passed 146 cases but failed two stale source
  assertions: an undersized character slice and the old widget-key removal.
  The successor uses function boundaries and the shared unbind entry, with
  removal behavior covered by the mounted-player test.
- `bili-ownership-adjacent-v100-r2` passed all 148 scenarios. The separate
  `bili-retry-v100` case verifies a failed metadata request can be retried.
- `bili-close-aggregate-red-v100` reproduces one comment published after close
  during aggregation. The loading lifetime was corrected before final checks.
- `bili-ownership-final-v100` passed all 150 affected Windows scenarios,
  including twelve new binding ownership and retry/cancel cases.
- `bili-ownership-analyze-final-v100.json`: no errors or new diagnostics; the
  player's existing 29 diagnostics and one existing test info remain.

## Remaining acceptance

Build the matching Windows AOT/package, then exercise the normal external-video
entry in the owned desktop. Component
results do not close item 16 or the full 18-item plan. All earlier failed runs
remain preserved; no personal profile or host input is used.
