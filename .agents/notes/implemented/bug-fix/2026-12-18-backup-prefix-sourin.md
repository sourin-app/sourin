# Agent Note: 统一备份文件前缀为 sourin- 并兼容历史快照按时间排序

Status: implemented

## Problem

Independent: 本地与云端备份默认文件名沿用历史前缀 `dsh-backup-`，云端快照列表过滤、删除护栏与保留清理均绑定旧前缀；若直接切换前缀而继续按字符串字典序排序，会因 `s` 大于 `d` 在保留清理时误删更新的历史 `dsh-backup-*` 快照。

## Decision

将 `backup.rs`、`sync/mod.rs`、`backup_panel.dart`、`sourin_api.dart` 默认导出前缀统一改为 `sourin-backup-`（同步更新 `backup_panels_probe.dart` 与 `models.dart`、`commands_backup.rs` 注释，保留 `dsh-media.db`、`UiPrefs` 与钥匙串命名空间不变）。`sync/mod.rs` 新增 `LEGACY_SNAPSHOT_PREFIX`、`is_snapshot_name` 双前缀兼容护栏及 `compare_snapshot_names_desc` 按尾部 `YYYYMMDD-HHMMSS` 时间戳降序排序；`sync_panel.dart` 双前缀解析展示与清理提示。

## Alternatives considered

仅修改默认导出前缀并保留字典序会在新旧前缀混存时误删较新的历史快照；在云端批量重命名历史文件会引入不必要的外部写操作与失败回滚风险。

## Consequences

Rust `backup`/`sync`/`webdav` 测试（63/63）与 Flutter 备份及同步面板测试（82/82）全部通过。本地导入继续按 `.zip` 接受任意前缀文件。
