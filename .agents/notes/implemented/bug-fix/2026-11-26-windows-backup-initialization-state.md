# Agent Note: 本机备份初始化错误归属与重试

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)05；补充[云端列表失败状态](2026-11-25-windows-webdav-backup-list-state.md)。

## Problem

v47 实际 Windows 在全新隔离资料中读取一条类型损坏的片头记录，原核心 backup_preview 明确返回 Invalid column type。页面将英文异常放在导入卡片下方，没有重新读取入口，导出按钮仍可用。该受控错误证明初始化失败呈现有问题，不代表用户的数据库存在同一种损坏；原 null 反馈的可选 credentials 契约修复继续有效。

原运行 w24-backup-states-v48-r1 九步业务动作、原 Ask/Quit 自然退出0、149次 Job 零成员持续8.016秒通过；本地预览业务 false 保存在外置 backup-states-actual-red-v48/result.json。测试只写新建的隔离资料和独立凭据命名空间。

## Decision

本机备份预览单独记录读取中、成功和失败。失败文字与“重新读取备份信息”位于导出卡片内；原始诊断进入 BACKUP_INIT 日志，不把初始化异常当成导入失败。未知预览时暂停导出，选择导入文件仍可用。重读进行中去重，失败不伪造空数据，成功恢复份数并启用导出，离页后忽略结果。

导入成功后的新预览优先于尚未完成的初始化请求。每次读取绑定编号，旧成功或失败不会覆盖新数量；用户重复重试仍去重，导入完成则允许重新取当前数据库内容。

## Alternatives considered

把异常变成空预览会让损坏数据被误报为没有数据。只改文案仍缺少归属和恢复入口。错误与原操作卡片放在一起，可以明确失败环节并直接重试。

## Verification

原实现三项测试 RED，修复后与备份契约、Toast、云端列表共17项通过；相邻设置面板、云盘面板与预设62项通过。均为 Windows Flutter 测试运行，其中旧用例有大窗口尺寸命名，不代表执行 Android/TV 端验收。记录为外置 backup-init-red-v48、backup-init-green-v48 和 backup-init-adjacent-v48。

补充导入与初始预览并发场景：v48去重会吞掉导入后的刷新，原成功回零或旧失败覆盖新状态，两项业务RED保留于 backup-init-import-race-red-v49。请求编号及导入后强制新读修复后，最终单轮81项通过于 backup-init-final-v49。静态分析基线两条既有提示；新增文件选择器测试依照既有测试惯例，仅对传递依赖接口加局部lint说明。v48已打包留存，最终包后继更新为v49。

同次实际 Windows 同时补齐云端列表读取过渡：原重试按钮发出 PROPFIND，服务延迟6.001秒后207；请求中截图 busy-normal-28-2 清楚显示“正在读取云端备份…”，响应后才显示0份。请求、截图与进程命名空间一致；没有 PUT/DELETE。该云端部分通过不覆盖本机初始化失败的整体 false。新包本机错误归属与恢复的实际后继继续。

v49实际后继通过：同一隔离资料未reseed，原页面显示中文初始化错误及原“重新读取备份信息”，错误位于导出卡片、导出禁用、选择文件仍可用。只修复受控记录的一个数字字段后，原重试恢复片头片尾1/插件1、错误消失、导出恢复。原异常仅见BACKUP_INIT日志；正常退出后七张数据库表完整行与修复后的期望一致。九业务步、自然exit0、149次Job零成员持续8.014秒，842源码/67成员/ZIP核对通过。

最终候选为 Sourin-Windows-v49-candidate-20261126.zip，49244588字节，SHA256 FBA7D7F7B755D4530A942223F92F59BB450A9DFCFBD3DE962C5D51D022B129FD，绑定产品提交356d189。汇总 backup-initialization-actual-v49/result.json。v49准备脚本第一次独占创建拒绝覆盖已有v48工具，原失败记录保留，续建核对已冻结文件后完成；没有覆盖旧包或旧证据。第05项完整证据见[备份覆盖验收](../testing/2026-11-26-windows-backup-coverage.md)。

## Consequences

本机预览故障有明确归属和重试入口，导入操作不会被初始化错误误标。未改变核心返回契约或自动修复数据库。第05项覆盖验收通过；18项总验收及真实资料普通启动仍开放。
