# Agent Note: Windows 动态分类与筛选覆盖验收

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)08；接续[HTTP/JS筛选](../feature/2026-11-26-windows-category-filters.md)和[AppGet筛选](../feature/2026-11-26-windows-appget-dynamic-filters.md)。

## Problem

分类刷新、失败恢复和筛选分批实现，旧笔记保留当时未完成状态，需要依据实际后继逐条汇总。网络短暂超时与本地缺陷分开记录，不凭一次成功声称所有外部源稳定。

## Decision

核对12份原始证据及接受字段、当前源码与已验版本差异。原整体false保持原件，仅接受有后继补齐的对应路径。v61只补AppGet筛选实际操作与真实网络，已通过的JS编辑、排序等不重做。

## Verification

外置根为`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`；汇总`category-item08-coverage-v74/result.json`。

| 要求 | 实际证据 |
| --- | --- |
| 六类变三类再变两类，改ID/名称/顺序/删增、刷新与重开 | `dynamic-directory-windows-v9.json`原Windows页面与核心 |
| 父更新后采用当前分类、跨进程保持、不重复下载父配置 | `windows-current-categories-v22.json`对应通过字段；原总false保留 |
| 成功空清旧、没有历史时不伪造分类、错误类型与原重试 | `windows-typed-catalogue-v24.json`、`appget-kind-actual-v68/result.json` |
| 分类列表失败、换类清旧、原页重试、删除当前类 | `browse-state-actual-v71/result.json` |
| HTTP/JS源定义选项、空值、默认、换类与目录新筛选 | `category-filters-actual-v72/result.json`实际HTTP页面；真实JS/FFI回归 |
| AppGet源定义选项、组合/转义值、分页失败重试、当前目录新维度 | `appget-filters-actual-v73/result.json`，23业务步/24命令 |
| 真实魔方六分类及实际首页 | 原`real-appget-v9`与`w24-real-appget-home-v9`正常退出证据；v61当前核心再次读回6类/5类有筛选 |
| 真实年份/排序确实传递、返回对应作品 | `real-appget-filters-v73-r3/result.json`四种请求各30项，组合前两项与原1997详情一致 |

当前v61实际退出码0，150次Job零成员持续8.031秒；未注入宿主输入或切换桌面。七业务表、三个JS及开关保持，844源码、67运行成员与ZIP匹配。包为`D:/WishProject/daidai_scripts/sourin-w24-build-v1/Sourin-Windows-v61-candidate-20261126.zip`，SHA256 `4FEE282EC04602DF0BB56D36EF50EE0FA83D309A59378D66A29FC2D0A3258EDD`。

源码连续性核对8个相关文件：Wogg解析保持v9、首页保持v55、筛选页面/接口/model/home/FFI保持v60。TVBox相对v40唯一变化为旧分类构造显式空filters；新AppGet桥和HTTP/JS/FFI最新核心回归通过，受影响核心去重32场景，页面30场景。早期页面没有冒称全部在v61重跑。

原真实核心两次20秒超时及独立协议两次25秒超时保留；后继四请求恢复成功。首次覆盖审计错误假定TVBox整文件未变，断言失败保留为`category-item08-coverage-audit-failure-v74.json`；核对提交差异和旧文件SHA后确认仅增加空filters字段，后继审计通过，不将审计工具失败当产品失败。

## Alternatives considered

重复所有已通过窗口步骤不能增加当前缺口的证据。直接改写旧false会抹掉问题发生的事实，故用独立覆盖记录串联原结果与后继。

## Consequences

08在本次反馈涉及的Windows当前分类、AppGet及HTTP/JS筛选路径通过。未声明筛选的其他适配器不生成本地选项；该结论不保证所有外部源持续在线。完整13的请求归属、其余工作项和最终真实资料普通启动继续。
