# Agent Note: Windows 浏览页拒绝旧配置结果

Status: implemented

历史状态说明：implemented; component checks and packaged Windows browse exit/update/reopen acceptance passed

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

### Windows 原生后继

v93产品提交`ba233e341c24e06ab581eefa9407963d2559d28f`，新AOT实际构建并加载，845产品输入、67运行成员及ZIP逐SHA相符。原“查看全部”发起浏览请求，原“返回”退出浏览页后，原设置及父订阅更新连续应用B、A；旧HTTP随后返回，再从原“查看全部”重新进入。

| 记录 | 旧请求 | 两次父更新完成 | 旧响应返回 | 结果 |
| --- | --- | --- | --- | --- |
| `browse-cycle-actual-v211/result.json` | 分类目录200 | 4.361秒 | 4.681秒 | 当前动态分类/作品、健康归属通过 |
| `browse-cycle-actual-v212/result.json` | 分类目录503 | 6.239秒 | 6.436秒 | 无旧错误，原入口重开恢复 |
| `browse-cycle-actual-v213/result.json` | 分类列表200 | 3.804秒 | 4.108秒 | 过期作品未进入当前页面 |
| `browse-cycle-actual-v214/result.json` | 分类列表503及备用扫描503 | 5.707秒 | 6.003秒 | 真正旧失败未污染当前页面/健康 |

四轮共36步，旧请求均在原返回前发出、最终父更新后成功送达；没有请求过期分类ID。旧分类健康未写入，旧列表没有覆盖较新的当前A成功记录，原重开才产生新的分类/列表成功时间。四张重开截图逐轮查看；无旧分类、旧作品、HTTP503或加载遮罩。夹具没有提供封面URL，预期占位不作为封面验收。

四轮原Ask/Quit自然exit0，Job零成员分别持续8.001/8.037/8.054/8.002秒；七表及20个资料文件恢复，夹具自然退出，无宿主输入、抢焦点或桌面切换。`browse-cycle-actual-v210/result.json`保留false：旧响应拖到40.179秒，客户端已断开；11步操作、原退出和资料恢复独立成立，但不算迟到响应验收。工具后继连续执行原按钮解决计时间隔；第一次工具的阶段常量替换错误被负对照拦截，`browse-cycle-helper-v211/result.json`保持false、未用于GUI，r2的96个组合资格控制和其余5组原控制通过。

## Consequences

源码及组件层、Windows浏览退出/父更新/重开路径通过。浏览页是独立路由，回首页更新源会销毁旧页；该原生路径不冒充保留浏览页时发生配置变化，后者由真实页面组件测试证明。榜单原生配置往返及播放解析等剩余入口继续，完整12保持开放；不替代网盘播放、性能、键盘和最终普通窗口启动。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
