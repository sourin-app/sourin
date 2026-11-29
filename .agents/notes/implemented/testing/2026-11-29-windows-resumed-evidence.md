# Windows 接续证据与剩余边界

Status: 继续验收；02/07/14/15/18保持开放。

Relations: 补充[合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)、[侧栏Esc](../bug-fix/2026-11-29-windows-sidebar-escape.md)及[进入矩阵](2026-11-28-windows-entry-matrix-v104.md)。证据根为外置`windows-feedback-20261124-v1`。

- `runtime-retention-result-v306.json`：18个冗余解压运行目录逐文件匹配原ZIP并再次验证后清理，保留v107～v111五份交付及诊断基线v100diag-v247。所有原ZIP和证据保留。
- `random-quark-decode-v307/result.json`：v111相同核心SHA重新检查四个旧随机样本。两部当前有夸克线路，详情/线路/剧集解析成功，取流准确返回`unauthorized`、`login_kind=quark`与配置中心登录提示；另两部当前没有夸克线路。未使用个人凭据、未写云盘文件、未取得媒体地址。没有首帧/声音/seek验收，02继续开放。
- `detail-controls-current-v308/result.json`：13项当前组件检查通过，含Miuix信息/操作区分、长来源窄宽约束、收藏/追更独立状态、真实下载菜单及悬停、Esc关闭、键盘返回、禁用态和明暗像素。合成transport与页面组件不冒充候选EXE实测。
- `detail-item15-coverage-v313/result.json`：11组原记录、203份引用SHA核验通过；原false仅引用明确通过范围。首页首尾/长标题/图片、详情旧成功/失败归属、收藏/追更反馈、换源同步、正常明暗长目录、最小窗口滚动与键盘均有对应证据。当前候选原生下载菜单开关仍待补，15未关闭。
- `guest-v1/interrupted-v309.json`：同v111由命令233启动PID1528后，guest显示关机，未发送任何业务输入。QEMU随后退出，fixture自然exit0；本轮不宣称产品正常退出。关机原因尚未读事件，不能把以前的许可到期事件自动套用到本轮。

普通资源测量使用新的工具副本：全部16个逻辑CPU（0xffff）、Normal优先级；原独立非输入桌面、租约、进程身份、Job、窗口非激活与退出守卫保留。`normal-resource-preflight-v310`的无界面子进程自然退出和8秒Job排空通过。首轮v311因主窗口守卫仍绑定旧owner摘要而失败，出现强制收尾，不计性能通过；`entry-benchmark-v311-old-1/recovery.json`确认七表及20文件已恢复。后继v312绑定完整owner/query摘要，并在无界面子进程验证完整守卫初始化和8秒排空；实际旧/新包测量继续，不能将准备完成等同性能验收。
