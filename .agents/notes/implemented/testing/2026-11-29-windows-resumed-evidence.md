# Windows 接续证据与剩余边界

Status: 15展示验收通过；02/07/14/18保持开放。

Relations: 补充[合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)、[侧栏Esc](../bug-fix/2026-11-29-windows-sidebar-escape.md)及[进入矩阵](2026-11-28-windows-entry-matrix-v104.md)。证据根为外置`windows-feedback-20261124-v1`。

- `runtime-retention-result-v306.json`：18个冗余解压运行目录逐文件匹配原ZIP并再次验证后清理，保留v107～v111五份交付及诊断基线v100diag-v247。所有原ZIP和证据保留。
- `random-quark-decode-v307/result.json`：v111相同核心SHA重新检查四个旧随机样本。两部当前有夸克线路，详情/线路/剧集解析成功，取流准确返回`unauthorized`、`login_kind=quark`与配置中心登录提示；另两部当前没有夸克线路。未使用个人凭据、未写云盘文件、未取得媒体地址。没有首帧/声音/seek验收，02继续开放。
- `detail-controls-current-v308/result.json`：13项当前组件检查通过，含Miuix信息/操作区分、长来源窄宽约束、收藏/追更独立状态、真实下载菜单及悬停、Esc关闭、键盘返回、禁用态和明暗像素。合成transport与页面组件不冒充候选EXE实测。
- `detail-item15-coverage-v313/result.json`：11组原记录、203份引用SHA核验通过；原false仅引用明确通过范围。首页首尾/长标题/图片、详情旧成功/失败归属、收藏/追更反馈、换源同步、正常明暗长目录、最小窗口滚动与键盘均有对应证据。当前候选原生下载菜单开关仍待补，15未关闭。
- 后继`detail-item15-coverage-v317/result.json`补齐上述缺口：v111实际原“下载”菜单展示本集/全部2集，原全部集入口打开对应作品与集数确认框，原取消关闭后详情/选择保持，原返回到首页。四张截图已查看，37步骤全部通过，原Ask/Quit退出0、Job零8.048秒、七表与20文件恢复。再次核对v313全部203份引用，15展示与交互验收通过；未点击最终下载确认，不把这一项算下载传输、夸克、声音或高分辨率guest停帧通过。
- `guest-v1/interrupted-v309.json`：同v111由命令233启动PID1528后，guest显示关机，未发送任何业务输入。QEMU随后退出，fixture自然exit0；本轮不宣称产品正常退出。关机原因尚未读事件，不能把以前的许可到期事件自动套用到本轮。

普通资源测量使用新的工具副本：全部16个逻辑CPU（0xffff）、Normal优先级；原独立非输入桌面、租约、进程身份、Job、窗口非激活与退出守卫保留。`normal-resource-preflight-v310`的无界面子进程自然退出和8秒Job排空通过。首轮v311因主窗口守卫仍绑定旧owner摘要而失败，出现强制收尾，不计性能通过；`entry-benchmark-v311-old-1/recovery.json`确认七表及20文件已恢复。后继v312绑定完整owner/query摘要，并在无界面子进程验证完整守卫初始化和8秒排空；实际旧/新包测量继续，不能将准备完成等同性能验收。

`entry-benchmark-v312-old-1/result.json`与`entry-benchmark-v312-new-1/result.json`均完成一冷四热实际进入、960×540静音视频和正常退出。旧包首次反馈构建25.335～37.713ms，新包15.045～24.834ms；冷进入最大raster分别80.522/88.269ms，两边进入窗口均无超过100ms的raster帧。只是短2集场景及构建阶段计时，未测精确可见首帧或实际键盘可用时间；完整07继续开放。fixture经stop.request自然退出0。

定时器调查见[实际工具链控制](2026-11-29-windows-engine-timer-investigation.md)。两套编译器下当前未修改的TimerThread六个控制均通过，未应用候选补丁、未重建引擎；不能将上游相似问题当作本地停帧根因。

`guest-v1/playback-v318-followup-v320.json`保留v111高分辨率后继未通过：1440×900 guest、1280×800产品、960×540视频、系统动画On。快捷键面板严重延迟后出现，Esc最终关闭，不能称永久死锁。原X正常退出0、原生纹理释放和FFI回调分离，SQLite完整性OK，5张非播放表摘要不变；播放/历史及缓存按本次运行变化，不声称逐字节恢复。fixture自然退出0，guest暂停。

`recovery-audit-v318.json`核验前次许可关机恢复：本次读取到系统事件1505由wlms.exe发起到期关机，七表摘要及22个审计文件SHA与基线一致。它不把v309中断改记为正常产品退出。

v319诊断dump共1,426,839字节、SHA256 `B9C29EB920464A528C061794B5E59E18979C98C14FC47B27A9021B8BC60FC671`，4分片重组校验通过。第二次启动因文件已存在失败，没有覆盖首次dump。新间接引用内存可读取TimerThread：counter=156683、next_fire_time=0x7fffffffffffffff，说明此次暂停/失焦快照处于空闲等待，不能据24小时等待值判断漏唤醒，也不能外推旧dump。仍未改引擎。

实际日志发现a36媒体被目录回填重新标成a1，已补[普通缺集身份修复](../bug-fix/2026-11-29-windows-unlisted-episode-backfill.md)。视频是120秒片段循环拼接；烧录1:41.125与页面3:41的差值本身不算续播错误。完整14/18和该新修复的候选后继继续。

`entry-normal-long-summary-v322/result.json`补齐普通资源浅色500集同条件对比：旧v100diag-v247与新v112各一冷四热、31步骤，全部正常exit0、Job零8.028/8.045秒、七表与20文件恢复。旧/新首次反馈构建29.544–38.687/7.354–29.313ms，转场结束中位289.164/277.123ms，最大UI帧108.429/37.599ms；超过100ms的UI帧2/0。各次UI P95范围24.234–39.965/4.141–9.471ms，raster P95范围2.806–29.235/1.922–14.299ms。新包首末图已查看，500集和第2集高亮正确，fixture自然退出0。可见首帧及实际键盘ready仍未精确测量，深色/弹幕/慢网络普通资源后继继续，07不关闭。

v112真实缓存缺集后继发现侧栏仍错误高亮第一集，详见[侧栏缺集修复](../bug-fix/2026-11-29-windows-unlisted-sidebar-selection.md)。顶栏/回调/媒体身份局部通过，整体false保留。

宿主只读查询确认现有WHPX可用，`whpx-existing-capability-v324/result.json`的无磁盘无网络QEMU控制启动及退出通过。原TCG guest经虚拟ACPI电源按钮正常关机，50秒观察仍pending、后续确认已结束，未强制终止，未获取到退出码。原盘作为只读backing保留，v324–v327分别用新QCOW2覆盖层尝试现有WHPX；完整Windows都在产品启动前停止，v326/v327的QMP明确记录`guest-shutdown`。默认CPU及Hyper-V enlightenments兼容尝试未解决，不能据此归因产品或声称加速验收通过。没有修改宿主功能、安全设置、系统时间或许可。全部失败与覆盖层保留，当前guest已停止。
