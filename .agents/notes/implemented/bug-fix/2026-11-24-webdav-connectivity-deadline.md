# Agent Note: WebDAV 连接检查独立时限

Status: implemented

## Problem

Windows v6 从真实“测试连接”按钮取得正常、401、404 的底部 Toast，面板上部 600 行像素与静止状态一致。超时场景则显示“测试失败：命令 test_sync 超时（120 秒）”；四个后端请求各等待 30 秒，再加退避，核心工作晚于 Dart 的 120 秒命令预算完成。通用命令错误抢先出现，按钮恢复时旧检查仍未结束。

原失败图像、实际请求序列、包绑定和自然退出记录位于 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/webdav-toast-timeout-failure-v6.json`。本轮不把这张原始命令错误 Toast 当成正确超时提示。

## Decision

`rust/sourin_core/src/sync/webdav.rs` 的 `ping()` 使用已有客户端与代理规则，向当前完整目录发送带 Basic 认证和 `Depth: 0` 的一次 PROPFIND。连接检查的请求时限为八秒，不沿用同步传输的四次重试；超时返回“请求超时：请检查地址和网络后重试”。无法连接和其他传输错误返回简短的可操作提示，不泄露原始 URL 或命令名称。

正常、认证失败和目录不存在仍按实际 HTTP 结果判断。备份、上传、下载与同步的请求时限、重试和退避保持现有规则。原有 `_testSync()` Toast、去重和 mounted 检查继续承担界面结果显示。

## Alternatives considered

- 增大 Dart 的通用命令时限能等待四次请求结束，但连接测试仍需等待两分钟以上，且影响无关命令。
- 全局缩短 WebDAV 请求时限会影响上传和备份；独立限制连接检查只覆盖本轮实际失败路径。

## Consequences

- 连接检查在通用 UI 命令预算前结束，用户获得明确的超时原因和重试提示。
- 一次检查遇到临时服务端故障会直接报告当前结果，用户可再次测试；实际传输仍保留原重试机制。
- 变更需要后继核心与匹配 Windows 包。v6 原失败保持，实际修复后的 Windows 超时及深色主题验收继续单独记录。

## Verification

两个真实本机 HTTP 用例通过：验证认证、完整目录、Depth 与 207/401/404；保持连接不响应，九秒内返回“请求超时”，十秒观察窗没有第二个连接。结果记录在外置 `webdav-ping-tests-v1`，自然 exit 0，两个用例通过、没有忽略项。该结果证明核心连接路径，后继 Windows 包的实际 Toast 仍单独验收。

匹配源码的 Windows v7 已完成核心与 AOT 构建、835 个产品/补丁源文件、59 个包文件和 9 个资源的来源核对。实际超时只发一次 PROPFIND，页面显示正确的简短超时 Toast，之后正常重试也有“连接正常”图像。但两轮外层桌面守卫读取失败，driver 仍继续；正常重试位于守卫停止之后，故 `webdav-timeout-visual-partial-v7.json` 的整轮结果为失败。该事实及图像保留，后继[停止联动](../testing/2026-11-24-private-desktop-stop-linkage.md)已经补齐工具控制，完整 Windows 验收仍待继续。

对应[合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) 06。本项没有关闭备份文件选择、深色主题、迟到结果或其余 18 项验收。
