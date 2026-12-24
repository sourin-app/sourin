# Agent Note: Windows 分类列表失败与重试

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)08/13；接续[搜索错误类型实际反例](2026-11-26-windows-search-error-kind.md)。

## Problem

v58 实际 Windows 从“发现”进入“查看全部”后，列表 HTTP503 被静默吞掉，页面显示“这个分类暂无内容”，也没有重试。切换分类失败还可能保留上一分类作品。分类目录错误、下一页错误和正常空结果同样缺少独立状态。

## Decision

目录和列表分别保留安全错误摘要及原重试入口。下一页失败保留已有内容，停止自动补取，重试原失败页。换分类立即清旧作品，过期成功和失败均丢弃；每次重新取第一页也推进请求代次，避免目录重试触发的新第一页被同分类旧请求覆盖。目录成功为空时清掉旧分类并停止请求已删除分类；当前分类被删除时使用本次接口返回的首个分类及标题。

## Verification

外置证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `search-kind-actual-v70/result.json` 的整体 false 与假空态截图保留。搜索子链通过不代表分类通过。
- `browse-state-red-v71` 是测试编译错误，纠正构造和可空参数后 `browse-state-red-v71-r2` 的五项业务 RED 保留。
- `browse-state-green-v71` 新五项通过，相邻十五项通过、一项失败：旧 D1 期望换类期间保留旧作品，与清旧要求冲突。修订其等候期间应为空的断言，仍验证旧页不能拼接及迟到 finally 不能解锁新请求。
- `browse-state-green-v71-r2` 23 项通过。追加同分类目录/列表重试竞态，`browse-state-race-red-v71` 实际复现旧响应覆盖新内容；修复后 `browse-state-green-v71-r3` 24 项通过，包含明暗错误、原重试、正常空、目录刷新、分页重试、重复操作、迟到成功/失败和原分页/吸顶相邻用例。
- 初次误用旧 v20 测试脚本，被其他项目的 flutter_tester 进程检查拦住，未启动测试；改用已有的按本项目归属检查的 v37 脚本，没有停止其他项目进程。
- 两次分析记录保留：首次缺花括号；格式化后又暴露四处同类诊断，第二次基线临时文件名含连字符产生两条工具诊断。补齐花括号并改临时文件名后 `browse-state-analysis-comparison-v71_r3.json` 当前/HEAD 均零诊断。
- v59 新AOT实际后继 `browse-state-actual-v71/result.json` 通过：503原重试恢复真空态；切乙分类坏格式不留甲作品；第2页503保留第1页、无自动循环，原重试仍取第2页并补第3空页结束；目录坏格式保留已知内容，原“重试分类”采用新69/更新分类丙；目录成功空不再请求旧分类。23业务步、24命令，原Ask/Quit自然exit0、150次Job零成员8.021秒，七业务表/三个JS/开关不变，842源码/67成员/ZIP一致。当前包只改变data/app.so，复用经源码对照未变的v58核心。动态筛选与完整08/13/18继续。

## Alternatives considered

将失败继续作为空列表会误导用户；失败后自动循环重试会持续请求同一页。保留明确错误及手动重试，避免把新分类标题与旧作品混在一起。

## Consequences

正常空结果与失败有不同提示。源提供的当前分类仍决定页面内容，不添加固定分类；动态筛选的端到端透传仍单列推进。本次实际验收仅关闭该子链，未冒称完整计划完成。
