# Windows 浏览页拒绝旧配置结果

Status: implemented; component verification passed; packaged Windows acceptance pending

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)12；接续[首页分类配置往返](../testing/2026-11-28-windows-category-config-roundtrip.md)。

## Problem

浏览页的分类目录、分类列表和榜单请求虽然已按配置隔离健康记录，仍可能把 A→B→A 之前的业务结果交给页面。旧成功会显示过期分类或作品，旧失败会错误显示成当前 HTTP 503。列表重试还会继续使用可能已删除的分类 ID。

## Decision

三个 API 启用现有配置归属检查。浏览页按结构化的 source_changed 类型清除旧目录、筛选和分页，结束加载；原重试先取得当前动态目录，再请求有效分类。普通目录失败仍允许当前分类内容独立显示，普通分页失败保留已有内容。已失效的分类回调不能继续发请求。

## Verification

证据根：D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1。

- `browse-config-red-v209-r2`：真实 BrowsePage、API 和 FFI lease 解码，三种请求各覆盖旧成功/旧503，6项业务失败全部复现。
- `browse-config-green-v209`：6项修复后与8项原失败恢复、16项翻页/页头相邻场景，共30项通过。
- `browse-config-boundaries-v209`：上述6项及2项旧第二页成功/失败，共8项通过。额外确认原第一页清除、过期回调不发请求、目录重试502后仍能恢复到成功空目录，不再请求已删除分类。
- `browse-config-neighbors-v209`：47项详情/解析配置归属、健康、首页状态相邻测试通过。累计79个不同场景，不把重复运行累加。
- `browse-config-analysis-v209-r2`：产品前后各90条既有诊断，新测试0诊断，无新增。第一次因新测试缺花括号失败，原件保留。
- `browse-config-red-v209`：首个旧分类业务断言已失败，随后测试文件的磁盘清理停滞；仅终止该隔离 flutter_tester，原日志、进程身份和动作记录保留。后继在禁用磁盘根中测试配置归属，自然exit1；不把未完成的5项算业务失败。

## Consequences

源码及组件层通过，Windows 新包与可达的浏览退出/父更新/重开路径待验。浏览页是独立路由，回首页更新源会销毁旧页；该原生路径不能冒充保留浏览页时发生配置变化。此子项不关闭完整12，也不替代网盘播放、性能、键盘和最终普通窗口启动。
