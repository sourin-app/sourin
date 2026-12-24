# Agent Note: 详情页首次切源自动选最高画质线、源管理聚合分组重构与跨源换源高画质线路贯通

Status: implemented

Related: extends [2026-12-22-playback-cache-resume-sort-desktop-ui-and-live.md](2026-12-22-playback-cache-resume-sort-desktop-ui-and-live.md) and [2026-12-19-source-line-persistence-slow-probe-and-mobile-logs.md](2026-12-19-source-line-persistence-slow-probe-and-mobile-logs.md).

## Problem

1. 详情页在用户曾于其他源看过同一作品后，首次切换至多线路新源时，跨源按集名匹配得到的 `_watchedEpisodeIndex` 会被 `_handleLineQualitySnapshot` 当作锁定条件拦截，导致新源实测出 4K 等最高画质线路后仍停留在默认首条低清线路，未自动选中排序首位的最高画质线路。
2. 设置中的源管理页在平铺与分组视图下，会将聚合订阅内的网盘源、需登录源和免登录源抽离并混入一级「网盘」「需要登录」「免登录源」分组，既破坏了聚合源归属层级，也使聚合源未按期望排在独立网盘与免登录源之后；此外窄屏下订阅行横向布局存在溢出风险。
3. 播放器跨源换源弹窗展示候选源最高画质（例如 2K）后，未将最高画质对应的线路代码传递给播放器 `_applySwitch`，且 `_applySwitch` 默认按目录顺序取第一条覆盖目标集的线路起播，造成弹窗显示高画质但切源后实际起播命中 720P 低清线路。

## Decision

- **条目质量缓存记录最佳线路并贯通显式多线路探测**：在 `EntryQualityRecord` 与 `EntryQualityCache`（`source_origin_display.dart`）增加 `bestLineCode` 字段，由 `DoubanAutoPlayResolver`、`LineQualityBuilder`、`WorkSourceDetailPage` 与 `SourceSwitchDialog` 统一写入实测最高画质（同画质低延迟优先）对应的线路代码；在 `LineQualityBuilder` 新增 `probeExplicitLines`，支持直接按已确认的 `(flag -> episodeId)` 映射复用统一内存/磁盘探测缓存与去重池，避免单集多版本标题差异导致漏探高画质线路。
- **详情页首次切源自动选中覆盖目标集的最高画质线路**：`WorkSourceDetailPage` 新增 `_lineCoversHistoryEpisode`，在 `_pickInitialLine` 中若当前源无用户记忆线路且非当前源 `episodeId` 精确锁定，优先选用 `EntryQualityCache.bestLineCode` 且覆盖观看集的线路；`_handleLineQualitySnapshot` 移除对跨源泛匹配 `_watchedEpisodeIndex != null` 的拦截，仅在 `_manualLinePickedKey != null` 或 `_isHistoryLockedOnCandidate` 时禁止自动改选，其余场景在覆盖目标集的线路集合内按实测清晰度自动切换至最高画质线路。
- **源管理页聚合源按订阅独立分组、内部二次拆分与默认排序**：`SourceManagerPage` 新增 `_ManagedSourceGroup.isSubgroup / subgroups` 与共享 `_buildOriginSubscriptionGroups`。无论是默认平铺视图还是按聚合分组视图，先按是否归属 `isTvboxSubscriptionOrigin` 将独立源与聚合源分离；一级分组固定排序为「网盘 → 需要登录 → 免登录源 → 各聚合订阅源（`origin:<id>` 各自独立一级分组，不合并为一个大组）」，聚合源（含其下网盘、需登录源与免登录源）不再混入一级分类，并在每个聚合订阅分组内部按「网盘 → 需要登录 → 免登录源」二次拆分（缩进展示、独立折叠/计数/批量启停，折叠父组同步收起全部子组）；同步将 `_subscriptionRow` 窄屏动作区调整为自适应 `Wrap` 布局以消除溢出。
- **跨源换源高画质线路端到端贯通**：`SwitchPick` 新增向后兼容的可选字段 `preferredSourceCode`。`SourceSwitchDialog._probe` 扩展为对多线路候选并发拉取最多 6 条线路目录并探测同集各线路实测画质，记录并回传 `preferredSourceCode`；`PlayerPage._applySwitch` 优先校验 `preferredSourceCode` 或 `EntryQualityCache.bestLineCode` 对应线路，若用户抢在弹窗探测完成前点击或尚无缓存最佳线路，且目标源有多条覆盖当前集的线路，则调用 `LineQualityBuilder.probeExplicitLines`（5 秒超时）按实测最高画质择优起播，同时保持 `SourinApi.repointItem` 与多集严格防串集契约不变。

## Alternatives considered

- 不放开当前源 `episodeId` 精确锁定或用户手动点选的线路记忆，避免破坏既有「记住用户偏好线路不自动抢切」的行为约定。
- 当聚合源内全部成员均为免登录源（无网盘或需登录源）时，不强行渲染多余的一层免登录子分组头，减少视觉冗余。
- 不将 `_applySwitch` 的实测探测无限等待；为实时多线路探测设置 5 秒超时与探测失败平滑降级回首条匹配线路，保证弱网环境下切源仍可及时起播。

## Consequences

- 用户跨源观看后在详情页首次切入多线路新源时，实测结果返回或命中缓存即可自动选中覆盖当前观看集的最高画质线路（如 4K），同时继续尊重单源手动选线与精确历史锁定。
- 设置源管理页的一级分组保持清晰排序（网盘 → 需要登录 → 免登录源 → 聚合源），聚合订阅成员完整收口于聚合源分组内并支持内部按网盘/需登录/免登录二次分组管理。
- 播放器跨源换源时，卡片展示的高画质（如 2K）与切过去实际起播的线路保持一致，不再回落到首条低清线路。
