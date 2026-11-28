# Agent Note: Windows 进入播放前立即显示可取消等待页

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)07、12、18。

## Problem

作品入口先等观看记录、磁盘身份、详情和剧集，完成后才打开播放页。原来的“正在解析续播位置”仅写日志；任一读取变慢时，用户看不到反馈，也不能取消本次打开。

## Decision

Windows 点击原作品入口后立即打开可取消的等待页，数据确认后在同一路由换成原播放页，避免第二次转场。保留原缓存、线路、剧集和配置身份判断。取消立即释放该作品的打开资格；旧请求的成功、失败或 finally 都不能影响后一次打开。取消只关闭该等待路由。

## Verification

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。

- `entry-wait-red-v243` 两项业务 RED：进度或详情未返回时没有可见反馈。编译错误、夹具读数错误和后继均原样保留。
- `entry-wait-final-v243` 三项通过：进度、详情、剧集等待在首个50ms测试帧显示，持续3秒；重复打开去重，取消后可重开，旧成功不释放新请求，Esc取消及迟到失败不跳页或显示旧错误。这里的50ms是组件测试时钟，不能当实际窗口性能。
- `entry-wait-native-v243` 缓存入口8项通过；源历史配置往返4项因旧夹具的失效卡片迭代器/返回刷新空列表失败。修正夹具以保留原收藏数据后，`entry-wait-native-v243-r3` 源历史10项全部通过，业务断言未删除。
- `entry-wait-regression-v243` 的5项弹窗导航与默认去重通过；3项旧去重用例在不可点击海报卡片处失败。`entry-wait-dedupe-baseline-v243` 使用修改前 shell 复现同样3项失败，原件保留，不将全套记为通过。
- `entry-wait-final-v244` 因误用 native-media 标签未运行测试；r2三项通过。新增的第二次鼠标tap已被离场路由阻挡，产生命中警告，故移除这次无效tap，不将它计为重复取消实测。取消路由存活检查仍保留。
- `entry-wait-analysis-v244` 修改前后均4条既有诊断，无新增。补丁空白检查通过。

## Consequences

需要匹配的 v101 候选包验证实际慢详情、取消与恢复。完整07的同机5次冷进入/20次热进入、首帧及UI/raster耗时尚未完成；组件与构建不替代实际产品验收。
