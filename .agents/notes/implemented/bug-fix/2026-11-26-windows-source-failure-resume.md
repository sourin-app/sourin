# Agent Note: Windows 播放源失败后换回保留续播位置

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)第 09 项；接续[播放地址候选保留进度](2026-11-25-windows-candidate-position.md)，本次覆盖详情栏重新请求目录的 PlaySource 入口。

## Problem

v40 实际 Windows 从原“播放源”按钮选择 B，重新请求 B 目录，列表按第 3、2、1 集显示且继续第 2 集；A 暂停 152 秒后 B 继续到 221 秒。选择 C 后解析失败，错误正确归属 C 第 2 集。再选择 B 时，目录和画面正确恢复，但播放从零开始，最终暂停 94 秒并覆盖 B 的旧进度。原失败、六张截图、请求序列、原生日志和含 WAL 的只读 SQLite backup 保留。

`applySession` 暂时将实际位置清零，待恢复的 221 秒仍保存在 `_pendingSeek`。详情栏只收到实际位置，没有收到待恢复位置；C 解析失败后切回 B，详情栏因此提交零续播目标。

## Decision

会话进度观察新增独立的可选待恢复位置，与实际播放位置分开。播放器发布该值，完成当前续播后发布清空；详情栏只接受当前作品和有效代次的观察。选择另一播放源时优先延续当前待恢复目标，普通选集继续沿用原来的从头播放语义。

## Verification

实际 v40 原进程完成 15 个业务步骤、Ask/Quit 自然 exit0、148 次 Job 零成员连续 8.004 秒。A→B 目录重载、重排同集续播和 C 解析错误归属通过；C→B 续播单独 false，不用工具成功代替业务通过。840 产品源码、67 运行包成员与 ZIP 核对通过，无宿主输入或个人资料写入。

外置证据位于 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`：

- `play-source-actual-red-v40-v2/result.json`：实际失败与有限通过汇总。
- `play-source-actual-red-v40/`：首次审计漏算初始 A 目录请求的失败保留，后继仅核对原数据，没有重跑页面。
- `source-failure-resume-red-v41/`：测试夹具误用非 const 构造的编译失败保留，不计为业务 RED。
- `source-failure-resume-red-v41-r2/`：真实 MediaPage、PlayerPage 与 DetailPage 的原控件回归，C 失败后返回 B 的待恢复位置实际为 null，预期 221 秒，业务 RED。
- `source-failure-resume-green-v41/`：同一回归通过，并核对主动选择另一集不沿用 221 秒。
- `source-failure-resume-adjacent-v41/`：详情线路同步、原生页面接线、地址候选及重复重试共 27 项 Windows 相邻回归通过。
- `source-failure-resume-ownership-v41/`：续播等待与旧事件归属 22 项 Windows 回归通过。

合计 50 项通过。组件控制外部响应与原生位置输入，不能代替新包实际解码。匹配新源码的 AOT/Windows 包和同一实际失败路线仍待后继，完整09与18继续开放。

v41 实际后继已完成：同一隔离资料、不重新播种，B 第2集暂停116秒，C原目录请求与解析失败后再按B原按钮，日志发送116秒续播，实际继续到166秒且SQLite保存166秒。B目录仍按第3、2、1集，错误页正确归属C第2集，恢复后无错误遮罩；没有C错误历史。六张截图已查看，600秒夹具由120秒视频循环，因此最终画面烧录46.667秒与绝对166.667秒一致。13业务步、自然exit0、147次Job连续零成员8.018秒，840源码/67包成员/ZIP及原插件SHA核对通过。

汇总保留在`play-source-actual-v41/result.json`，本修复的`sourceFailureRecoveryPositionAccepted=true`。整轮仍为false：初次重开默认选A/a2，拒绝已有B/b2进度，A从零播放并将152秒写成59秒；新问题接续[播放源历史入口](2026-11-26-windows-source-history-entry.md)。文件名`source-b-initial.png`实际显示A，原名保留且汇总明确说明，不把它当B通过。

针对性静态分析与修复前冻结源码均为31条既有诊断，新增0；笔记总门禁39条既有格式问题保持，新增0。两份对照结果保留，不称门禁全绿。

## Alternatives considered

- 把待恢复位置当成实际位置会混淆页面与历史事实，因此新增单独的观察字段。
- 详情页按旧历史无条件回退可能把不同集的位置带过去，因此只在原显式换源请求中使用当前会话的待恢复目标，普通选集继续清空。

## Consequences

修复已解析失败的新线路再次换线时丢失待恢复位置的问题。后继仍须核对真实画面、播放器时间和最终历史，原 v40 失败不改写；不重复已通过的 JS 编辑与排序验收。
