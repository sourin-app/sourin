# Agent Note: Windows 首页空分类与解析失败状态

Status: implemented

日期：2026-11-25

## Problem

补充合并计划08/13与[苹果CMS 当前分类](2026-11-25-windows-applecms-current-categories.md)。v18实际新进程已显示接口新ID/名称/顺序，父订阅更新结果在重启后仍在，且没有重新下载父配置。503明确保留旧目录，原重试恢复，成功空目录确实清掉旧分类和作品。

但成功空目录留下空白：核心返回包含空 `sections` 的 `ProviderGroup`，页面用分组数量判断是否有内容。格式错误发生在成功空目录之后，还声称正在显示缓存内容；解析原因被通用错误摘要吞没。外置 `windows-current-categories-v22.json` 整体false保留，11业务步、6张已查看实际截图、933次锁定观察、原Ask/Quit自然退出和Job排空均已记录；这些子结果不代表完整18项通过。

## Decision

首页用当前源是否有分区决定空态和缓存提示，成功空显示源名与刷新/换源建议。失败仍提供原重试入口。结构化 `parse` 错误在现有源健康摘要中保留解析原因；只显示固定说明，不把原响应、地址或凭据放入页面或持久错误记录，也不根据任意文字推断解析类型。

## Verification

外置证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `empty-group-red-v23` 两个真实HomePage回归在旧页面失败，复现成功空无文案和空缓存错误标题。
- `empty-group-green-v23` 14项相关回归通过，包含上述2项。
- `empty-group-parse-green-v23` 44项相关回归通过，包含前14项及新增结构化解析原因/持久读回回归，不重复相加。匹配新AOT和实际Windows空态后继待验。

只测Windows，独立资料和唯一凭据命名空间先于核心加载设置。已通过JS全文保存/重开/取消与排序未重测。

## Consequences

v19实际后继：成功空显示源名和刷新/换源建议，随后错误标题正确；首次失败的新源不残留旧源作品，原重试和返回的实际内容归属通过。13业务步、1029次锁定观察、6张截图及自然退出/Job排空保留在 `windows-empty-home-v23.json`。解析原因仍泛化，整体false；根因与后续实现见[分类错误类型穿过核心接口](2026-11-25-windows-catalogue-error-kind-ffi.md)。

需要新应用AOT；当前v18候选保留，其核心匹配最新Rust源码但不含本次页面修复。完整03/08/13与18项继续开放，真实数据普通启动尚未完成。不push/发布、不派代理，不操作宿主鼠标/键盘/焦点或安全界面。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
