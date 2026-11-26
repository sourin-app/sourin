# Agent Note: 首页本机源列表失败的归属与重试

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)13；[首页源状态提示](2026-11-26-windows-home-source-availability.md)。

## Problem

`list_providers` 读取本机核心注册表，不是远程源请求。首次读取失败且还没有当前源时，首页显示“重试”，但 `_refreshCurrentSource` 因当前源为空直接返回。读取失败还被误标为“当前源请求未完成”。

## Decision

首页记录失败发生在本机列表还是源目录阶段。本机列表失败显示“内容源列表读取失败”和固定的可操作说明；不回显内部异常，也不归因于远程源。本机列表失败时允许无当前源的重试，并保留在途去重。列表恢复后清除本机错误归属，后续源错误沿用原提示。已有内容在本机读取失败时保留；已有请求代次检查继续拒收迟到失败。

## Alternatives considered

不将本机注册表的失败伪装为上游 HTTP 503，也不以空源列表掩盖异常。没有改变源参与规则、动态分类或已完成的 JS 和排序行为。

## Verification

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。

- `home-registry-red-v82` 保留两个业务失败：无当前源时重试未发起第二次读取，以及本机错误被归给当前源。
- `home-registry-green-v82` 的两个新增用例通过；旧可用性用例仍期待错误归属，整体失败原件保留。将其本机读取错误与断言校正后继续。
- `home-registry-green-v82-r2` 共30项 Windows 上的组件回归通过，涵盖无选中源重试/忙碌去重、错误说明、旧卡片保留、再次失败后恢复、后续远程错误归属、旧本机失败迟到、相邻切源与缓存路径。
- `home-registry-analyze-v82-r2.log` 无 error/warning，4条既有 info；首轮分析新增的括号提示已修正，原分析日志保留。移除了格式化引入的无关源码差异。
- v65新AOT已构建，845产品源码与67运行成员/ZIP逐SHA核对通过。本机读取失败的实际Windows后继尚未执行；组件通过不作为实际验收通过，13及完整18项仍开放。非输入独立desktop已恢复用于其他页面验收，guest仍停在认证界面。

## Consequences

下一次实际验收必须在同一隔离资料中触发真实本机读取失败，验证首次无源、原重试、旧内容保留和恢复，并保留前后数据审计。v65包含本修复，但后继封面修复需要另构建新包。
