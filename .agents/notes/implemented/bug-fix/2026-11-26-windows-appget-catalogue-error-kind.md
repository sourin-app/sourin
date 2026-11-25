# Agent Note: Windows AppGet 分类错误类型

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)08/13；接续[AppGet 空结果](2026-11-26-windows-appget-empty-results.md)与[分类错误穿过核心接口](2026-11-25-windows-catalogue-error-kind-ffi.md)。

## Problem

v56实际窗口在AES解密成功但缺少 `type_list` 时，仅显示“本次请求未完成”，未说明解析失败。原截图、健康记录及整体false保留在外置 `appget-empty-actual-v67/result.json`。AppGet的中文错误文本没有匹配通用桥旧启发式规则，已知格式错误、HTTP503和连接失败都被归到Other。

## Decision

AppGet目录读取在产生错误的位置沿用CSP桥既有的 `parse:` / `network:` 标记：请求建立、传输与HTTP失败为网络；响应JSON、AES解密、配置与分类/列表结构错误为解析。保留原原因，不改变返回契约、不扩大全局文字猜测规则。成功空数组规则保持。

## Verification

外置根为 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `appget-error-kind-red-v68` 四项真实本机请求均在旧生产Provider失败：坏条目、JSON/密文、HTTP503、关闭端口被误归Other。
- `appget-error-kind-green-v68` AppGet20个不同场景通过；原重复属性共26次执行，不重复计覆盖。1个公网用例未运行。新增四场景通过首页、分类、列表、搜索Provider边界核对类型；公共桥3项相邻回归为 `appget-categories-adjacent-v68`。
- v56实际成功空目录、空列表和空搜索证据保留；不把本轮核心回归替代新包实际页面。

## Alternatives considered

只在页面按中文原文推测原因会再制造一套易漂移规则。修改全部CSP接口为结构化错误会扩大范围；复用既有显式错误标记即可把已知事实传到公共Provider与首页健康接口。

## Consequences

首页分类错误能保留明确类型，HTTP与连接失败可与解析失败区分。Dart、FFI及引擎输入未变，新核心配套匹配AOT后继续实际Windows验收。流式搜索事件仍只传原因字符串，类型保留尚属13的独立缺口，不把Provider测试声称为搜索页面类型已通过。完整08/13/18保持开放。
