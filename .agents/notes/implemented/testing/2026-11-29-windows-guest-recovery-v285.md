# Agent Note: Windows guest recovery after v107 interruption

Status: implemented

## Problem

历史状态说明：recovery audit passed; product acceptance continues.

Related: [hardware fallback resume](../bug-fix/2026-11-29-windows-hwdec-probe-resume.md), [Windows plan](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md).

The original TCG guest was restored after the two WHPX environment failures. Its existing test account was already logged in. The original SourinGuestResume application was opened from its task CD through Explorer; no host input, personal profile access, security change or clock/license change was made.

The successor `guest-resumed-v7` receipt reports no product process, the original isolated namespace/profile, and system client-area animations On. System Event 1074, record 1093, confirms that the v281 interruption was initiated by `wlms.exe` because the evaluation license expired. Record 1224 separately records the later `winlogon.exe` power-off request. Neither is evidence that the original product completed its normal exit.

The relay dispatches each command once. Command 161 had already been delivered before shutdown, never returned a receipt, and is not automatically replayed by a new agent. `logs-v161-interruption-v285.json` preserves it as failed/interrupted. The successor queue explicitly recognizes this record only after validating the new agent's identity and the shutdown evidence; all other unfinished-command guards remain.

Command 162 is a new read-only data audit, compared with pre-run command 154. SQLite integrity is OK; all seven business-table counts are unchanged. Only progress and history row digests changed. No files are missing or newly added. Six existing files differ: SQLite WAL/SHM and four playback/home/request cache metadata files. This is integrity and continuity evidence, not a full byte restoration claim. Command 163 reads the retained original app log after restart; it cannot establish the old process's exit code.

The complete v107 archive was verified and deployed again without replacing the prior runtime. The old guest agent cannot reselect newly added existing directories, so the new guest-only directory uses deployment alias `v1071`; this is not a new product build. Archive SHA256 remains `5997CA59D6820DDD14DDD3DD6562821145C6D4F51CAA7DE97D2714B8046E8529`, and command 164 verifies all 67 files. The recovery CD contains no credentials. Command 165 changes only the guest's non-persistent resolution to 1440 x 900. Subsequent UI acceptance uses launch command 166 with passive keyboard diagnostics.

Evidence root: `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/windows-full-session-isolation-v1/guest-v1`.

Key records: `recovery-audit-v285.json`, `logs-v161-interruption-v285.json`, `restage-v285.json`, receipt IDs 162–166, and `guest-v285-*` screenshots. Original v281 and WHPX failures remain unchanged. Items 02, 07 and 13–18 remain open.

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
