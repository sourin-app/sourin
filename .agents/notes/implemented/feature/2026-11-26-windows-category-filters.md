# Agent Note: Windows 源定义分类筛选

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)08；接续[分类列表失败与重试](../bug-fix/2026-11-26-windows-browse-failure-retry.md)。

## Problem

Dart 分类模型虽有 filters 字段，浏览页未使用；Rust Category 丢掉该字段，FFI/home 层每次构造空筛选，JS list 也未转交 filters。HTTP Provider 和聚合列表已有请求筛选支持，但入口无法用到。

## Decision

在宿主契约增加可选源定义筛选，定义见 `docs/CATEGORY-FILTERS.md`。核心保留分类 filters，聚合层保留子源定义；FFI 验证字符串键值对象，home 和 JS 原样传递，HTTP 使用 URL 编码查询参数并保留显式空筛选值；其他端点与旧空分类参数仍保持省略行为。旧调用默认空对象，不填固定年份、地区或选项。

页面根据当前分类渲染源返回的维度和顺序，只有显式且有效的 default 才默认选中。空字符串保留其真实含义。选择变化从第一页加载并清旧，分页/重试沿用选择；换分类使用新分类默认值，重取目录只保留仍有效的旧选择。目录新默认值与旧内容不一致时清旧，即使新列表失败也不能用旧作品冒充新筛选结果。

## Verification

外置证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `category-filters-core-red-v72` 两项业务RED：真实JS分类返回丢filters；原FFI→home→真实JS列表丢请求值，保留原信封及配置租约证据。
- `category-filters-dart-red-v72` 明暗页面、换分类、分页四项RED。首轮28项通过后，追加目录新默认值与旧作品混显反例 `category-filters-refresh-red-v72`。修复后 `category-filters-dart-green-v72-r2` 30项通过，含去重、无筛选、别名、空值、默认、重复点击、同分类重载、迟到结果及原分类/分页/吸顶回归。
- 核心后继首次在会话中断时退出1073807364；第二次测试工具误用未启用的axum Query特性；第三次测试闭包缺async move；第四次测试作品ID不符合命名空间契约。工具失败均保留。第五次 `category-filters-core-green-v72-r5` 发现真正业务失败：HTTP请求层省略源定义的空筛选值。修复后 `category-filters-core-green-v72-r6` 三项通过，含真实HTTP目录/编码/空值及旧空分类兼容、真实JS返回和原FFI请求/租约。相邻插件分页1项、动态目录3项、FFI 28项、HTTP契约7项均通过，共42个核心场景。
- 静态分析初次基线package路径误指当前工作区，产生重复导入；第二次缺pubspec对照配置，出现额外依赖诊断。修正完整副本后 `category-filters-analysis-comparison-v72_r3.json` 当前/HEAD完整lib各531条既有诊断，无新增；新测试零诊断。初次三处花括号提示已修正，不把工具失败删除或记成业务通过。
- v60新核心、新AOT成功，843个源码/67个包成员/ZIP逐SHA核对。`category-filters-actual-v72/result.json` 实际Windows原开关启用既有HTTP源，选项/中文空格与&/空值、换类默认与不串值、第二页503保持第一页与原页原筛选重试、目录503后新类/新维度/新默认值全部通过。51业务步/52命令，查看实际截图，原Ask/Quit自然exit0、148次Job零成员持续8.049秒。原UI恢复首页选择和开关；七表/三个JS不变，无reseed。完整08/13/18保持开放。
- `appget-filter-protocol-v73/result.json` 使用已授权隔离配置只读请求，首页和两个分类均HTTP200；首页包含6类、type_extend和filter_type_list，原CSP仅保留id/name导致丢失。记录仅保存脱敏结构与分类元数据、响应SHA，未写配置或个人凭据。CSP依据真实上游协议的后继仍待实现，不能把HTTP/JS通过代替该项。

## Alternatives considered

客户端硬编码维度/选项与用户要求冲突；只渲染选项却不传请求会造成假筛选。选择贯通已支持的HTTP/JS宿主路径，内置CSP需另外依据各自协议适配，不伪造上游数据。

## Consequences

该改动只为HTTP/JS及其聚合提供动态筛选入口。内置CSP目前没有可透传的筛选定义，因此保持无筛选；其上游协议与实际源覆盖继续核对，不能据此关闭整个08。新字段同时改核心和Dart，必须交付两者都重建且匹配的包。
