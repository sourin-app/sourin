# Agent Note: Windows 播放入口复用已取得的详情与目录

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)07；承接[历史入口实际验证](../bug-fix/2026-11-26-windows-source-history-entry.md)记录的两次B目录请求。

## Problem

v42实际作品卡和历史卡进入同一作品时，Shell先取得详情与B目录来定位历史集，DetailPage随后重复请求同一份数据。除了增加等待和请求，两次结果变化时还会短暂产生不同的目录。

## Decision

入口把本次已取得的详情、选中源及按源读取的目录交给MediaPage，再交给详情栏首次初始化。快照绑定源和作品，仅消费一次；默认详情中的集列表不冒充已重新查询的指定源目录。显式历史卡选中的源一起传递，防止详情栏先读取作品偏好中的另一源。

后续重试、换线、跨作品换源或布局导致详情栏重新创建，都按当前页面重新读取。数据不放进全局缓存，不改变播放器创建和转场方式。

## Verification

外置根为`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。

- `entry-snapshot-red-v45`真实Shell入口回归：六场景中五项因详情读取两次失败，目录失败阻止误播的一项通过。
- `entry-snapshot-green-v45`保留首次后继false：显式A历史在详情栏最初仍读了偏好B再读A。补传实际选中源后，`entry-snapshot-green-v45-r2`六项通过，实际请求次数和原历史/解析身份同时验证。
- `entry-snapshot-detail-boundaries-v45`的详情回归包含快照复用、换线重新读取、不同源/作品拒绝复用和初始化错误后原按钮重试；这些行为通过。混合轮108项通过、1项失败：旧测试精确请求字典遗漏既有`with_health_lease`字段，原false保留。
- `entry-snapshot-entry-and-cache-v45`的缓存入口8项及书架入口5项通过；新增布局测试误用1000像素，实际仍为横排，未触发重建，原false保留。
- 修正夹具精确期待既有健康字段，布局场景改用760像素真实纵排。`entry-snapshot-successors-v45`共91项通过，含六个入口及85项详情相邻回归。布局来回确实重新取目录，但同一播放器只解析一次；没有把保留布局误当成重建。

原失败均保留，没有把跳过媒体open的组件测试当实际视频或耗时验收。受影响文件分析与冻结基线均为6条既有info，新诊断0。新AOT、Windows页面请求计数及同资料历史后继继续；07同机5冷/20热性能仍未完成。

## Alternatives considered

全局目录缓存需要额外处理配置更新和失效。本次数据只跨一次导航交接，保留后续刷新行为，足以消除已经观察到的重复请求。

## Consequences

已定位的入口重复请求得到源码修正并通过受影响回归。尚未据请求减少宣称不卡顿或07通过；匹配新源码的包与实际Windows后继待验，完整18项继续。
