# Agent Note: Windows JS 重载后的请求归属

Status: implemented

历史状态说明：implemented; component and packaged Windows reload acceptance passed

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)12；[浏览页配置归属](2026-11-28-windows-browse-config-roundtrip.md)。

## Problem

“重新加载 JS”会替换全部已注册脚本，但Dart入口没有作废旧请求。脚本ID、名称和能力不变时，源列表重读也无法识别实例已经替换。旧榜单成功或失败仍可回到业务调用方，并重新写入请求健康。

## Decision

调用原生重载前读取已注册源；重载成功后立即通过现有配置归属机制作废其中JS源的旧结果，包括重载后消失或未加载的脚本。返回零个插件仍属于成功重载。重载抛错不作废原请求，独立HTTP/聚合源不受影响。原设置按钮及自建媒体服务页面共用该API，无新增产品测试入口。

## Verification

证据根：D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1。

- `plugin-reload-red-v219-r2`：单次/两次重载×旧成功/失败，以及成功重载零个插件，共5项业务RED；重载失败和独立HTTP请求两个正对照通过。首轮失败回包未使用FFI envelope，错误被测试设施当数据，原日志保留；r2经真实解码分别确认旧Page和旧network错误仍泄漏。
- `plugin-reload-green-v219`：65项通过；8个旧JS地址测试仍查找已经替换的SourceAddressDialog而失败。`plugin-reload-unrelated-baseline-v219`撤回本次产品改动后8项同样失败，当前源码已逐字恢复。保留失败，不把整套称为全绿，也不重复已通过的JS双字段验收。
- `plugin-reload-green-v219-r2`：7项新增及4项原重载按钮/重试/去重/路由退出场景全部通过。前一轮其余通过项包含浏览页配置往返、健康与令牌相邻场景；重复运行不累加场景数。
- `plugin-reload-analysis-v219`：产品前后各90条既有诊断、新测试0，无新增。
- `rank-reload-actual-v220/result.json`：修改前v94原刷新→设置→源→更多操作→重新加载JS，4.361秒完成点击，旧榜单200在5.054秒送达；新榜单已成功，但旧榜单健康checkedAt更新至1795834889873，实际业务false保留。7步原操作和首页当前内容独立通过，原Ask/Quit自然exit0、Job零8.045秒，七表不变/20文件恢复。845个v94冻结输入、67个运行成员与ZIP核对一致；不冒称该包包含新改动。

## Consequences

仅JS重载入口增加一次本机源列表读取；成功时清理受影响JS的旧健康并拒绝在途旧结果。完整12覆盖审计和18保持开放。原窗口/键盘、性能、网盘凭据和最终真实数据普通启动不由本项替代。

## Windows successor

v95对应产品提交`4c94e96cf05457befcb95742411ffbb38d16130e`，新AOT构建成功。845产品输入、67运行成员和ZIP逐SHA一致；仅`data/app.so`相对v94改变。压缩包49,315,524字节，SHA256 `9B8099258B0707ED4DE8A801543BD549CC38236B8D3D97159CCBE216510384D8`。

| 证据 | 旧榜单HTTP | 原重载点击完成 | 迟到响应送达 | 旧健康记录 |
| --- | --- | --- | --- | --- |
| `rank-reload-actual-v221/result.json` | 200 | 3.795秒 | 4.510秒 | 0 |
| `rank-reload-actual-v222/result.json` | 503 | 4.578秒 | 5.315秒 | 0 |

两轮均从原刷新、设置、源、更多操作、重新加载JS一路触发；请求经过真实JS桥接。原重载后当前榜单成功完成，再收到旧结果，页面与磁盘只保留当前成功，原返回首页仍显示“当前榜单作品”。每轮7步全部通过，原Ask/Quit自然exit0，Job零分别8.032/8.004秒；七表不变、20文件恢复，原插件SHA不变，新增夹具文件归档后移除。四张截图已查看，没有旧标题或错误；没有封面URL，不冒称封面通过。

v220的真实失败保持false，v221/v222不覆盖原证据。helper的34项组合资格与原5组守卫检查通过，所有实际动作使用当前树中的原控件；无宿主输入、焦点变化或桌面切换。测试不重复JS全文编辑、模式切换或排序。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
