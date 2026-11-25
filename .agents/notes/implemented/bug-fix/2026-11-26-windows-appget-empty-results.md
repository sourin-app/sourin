# Agent Note: Windows AppGet 正常空分类与零结果

Status: implemented

日期：2026-11-26

## Problem

[Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)要求动态分类和正常空结果。AppGet 的 `cats_of`、`items_of` 把显式 `type_list:[]`、`recommend_list:[]`、`search_list:[]` 都当作解析失败，因此成功清空分类无法替换旧目录，正常空列表和零搜索结果也被误报错误。

## Decision

仅明确提供数组且数组本来为空时返回成功空结果。缺字段、错误类型、非空但没有可解析条目继续失败；既有非视频分类过滤规则、无可播放剧集、无播放地址、非成功 code、坏密文和空密文均保留原错误。未改 Dart、FFI 契约或引擎，新的 Windows 核心可与逐源核对后的 v55 AOT 配套。

## Verification

外置证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `appget-empty-red-v67`：三个真实生产 Provider 通过本机 HTTP 接收 AES 加密响应，分类清空、空列表、零搜索全部复现原错误。
- `appget-empty-green-v67`：AppGet 回归22次执行通过，包含16个不同场景；原文件已有重复测试属性，未把重复执行算成不同覆盖。1个真实公网用例未运行，不计通过。覆盖加密、代理策略、导入恢复、成功空结果及错误结构。
- `appget-categories-adjacent-v67`：通用动态分类桥的3项相邻回归通过，覆盖新目录替换、失败传播及恢复、首页当前分类。
- `appget-empty-preflight-failure-v67.json`：旧运行器将其他工作区的测试进程误算为本项目活动测试，前置失败保留；沿现有新版运行器按 Sourin 归属判断，没有操作其他进程。

## Alternatives considered

- 只在页面隐藏错误：无法让核心返回当前空目录，也不能纠正搜索健康状态，因此修正在 AppGet 的响应解析边界。
- 所有解析为空都返回成功：会掩盖缺字段或协议变化，仍保留非空异常数据的错误。

## Consequences

成功空分类能清除旧目录，正常零结果不再产生源失败。原始失败证据保留。新的 Windows 核心与实际页面后继继续，08、13及完整18项尚未因此关闭。仅 Windows，不 push/发布，不派子代理，测试使用隔离资料和独立凭据命名空间。

v56 实际后继：21业务步确认两个当前分类→新ID和名称的一个分类→成功空分类；空后错误没有假称旧缓存，原重试恢复正常空列表。原搜索按钮的空成功→HTTP503→空成功与磁盘健康一致。原Ask/Quit自然exit0，150次Job零成员持续8.023秒，七表、三个JS、开关保持，842源码/67成员/ZIP一致。汇总 `appget-empty-actual-v67/result.json` 整体仍为false：AppGet格式错误只显示通用“本次请求未完成”，没有准确解析原因。该真实截图和原错误保留，后继修复错误类型。
