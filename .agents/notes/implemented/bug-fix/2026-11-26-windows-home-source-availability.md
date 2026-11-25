# Agent Note: 首页区分已启用源不可用与未启用

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)13；接续[声明不可用搜索验收](2026-11-26-windows-declared-source-unavailable.md)。

## Problem

v54 实际首页中，源已启用但 manifest 声明 working=false，过滤后页面仍提示用户启用或导入。原截图、树与 declared-source-actual-v59/result.json 整体失败保留。另一个真实页面回归确认，普通刷新读到不可用状态时，旧请求错误仍挡住新的提示。

## Decision

沿用原源列表读取结果，分别提示已启用首页源暂不可用、已启用源不提供首页内容，以及没有启用源。隐藏源、聚合父源与声明型配置仍不计入首页内容源。成功读到没有首页可用源时清除旧请求错误；列表本身读取失败仍显示请求失败。配置变更清除旧提示，现有代次检查拒收迟到列表。

## Verification

- 原首页状态用例在修复前失败，修复后26项Windows回归通过，证据 home-declared-state-red-v60 与 home-declared-state-green-v60。
- 新增普通刷新路径：目录503失败后声明不可用，以及不可用状态下列表读取失败再恢复。原实现保留旧错误导致业务RED，修正后连同首页缓存、切源、配置失效和空态共27项Windows回归通过，证据 home-declared-stale-error-red-v61 与 home-declared-state-green-v61。
- 已启用不可用、恢复空结果、没有首页能力和禁用四种转换均使用真实HomePage；不可用时不发首页请求，也不展示原始诊断正文。
- v55实际Windows三次启动确认不可用、恢复后正常空结果、启用但没有首页能力三种提示；只有恢复后的源发出一次首页请求。前两次原读树与截图、第三次退出前已取得的启动树与截图逐项核对，没有因中途清除持续目标重新启动相同场景。
- 三次原Ask/Quit自然exit0、Job连续零成员至少8秒，七业务表、三个JS与源开关不变。842源码、67运行成员和ZIP逐SHA一致；外置 home-declared-actual-v61/result.json 通过。原v59业务false与一次证据读取误用GBK的前置失败保留，后者未发GUI动作。
- 当前与HEAD静态分析均4条既有info，笔记门禁39条既有格式问题无新增。完整13的取消/迟到覆盖和18其余继续。

## Alternatives considered

直接使用过滤后的源数量无法区分未启用和上游不可用。把原始诊断展示在首页会混入接口正文，因此仅使用结构化状态提供简短说明。

## Consequences

首页提示与当前源状态一致，失败后的有效状态刷新可正常显示。源开关和首页参与规则沿用原实现。
