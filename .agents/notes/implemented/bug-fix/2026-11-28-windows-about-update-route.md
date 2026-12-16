# Agent Note: 关于页更新结果的页面归属

Status: implemented

历史状态说明：implemented; Windows regression and packaged About successors passed

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)06；承接[启动更新失败反馈](2026-11-28-windows-update-failure-feedback.md)。

## Problem

“关于”检查更新时返回，退出动画里的原State仍mounted；打开下级全局代理页时，原State也保持mounted。旧请求完成后，失败或已是最新Toast会串到新页面，有新版时甚至在新页面上方弹窗。下载期间离页同样可能冒出旧失败，或在下载成功后继续启动安装。

## Decision

检查和下载开始前记住原路由，异步结果完成时同时核对mounted与原路由仍为当前页面。更新弹窗返回后再核对一次，才继续下载。下载期间离页不再自动启动安装；安装已经交给系统后仍遵循原退出交接，只把迟到的失败提示限制在原页。

不修改请求协议、下载校验、更新偏好或正常页面的重试行为。

## Verification

证据根：D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1。

- `about-update-route-red-v198-r3`：失败、已最新、有新版三种结果在真实Navigator退出动画中均产生业务RED，当前页失败与原按钮重试正对照通过。
- `about-update-route-red-v198-r4`：补充覆盖下级页面的三种结果，三项业务RED；下载测试尚未正确等待文件I/O，相关两项失败不算产品证据。
- `about-update-route-download-red-v198-r5`：下载失败在退出动画中串Toast的业务RED；留在当前页的失败提示正对照通过。七种不同业务缺陷均在修改前被回归捕获。
- `about-update-route-green-v201`：9个新场景与10个相邻更新界面场景通过，均为Windows测试进程。测试使用原About按钮、控制器、Navigator和ToastHost，只替换HTTP边界；下载失败使用独立临时目录，无网络或安装器运行。
- `about-route-analysis-v201`：原产品文件与当前产品/新测试逐诊断比较，前后均0条诊断。
- 首轮Completer位于错误时钟区域、次轮偏好定时器未在测试结束前清理，以及下载测试的真实I/O时钟问题原件保留，未当成产品RED或绿色结果。
- `about-route-actual-v199/result.json` 保留工具false：延迟响应头触发20秒超时及公开元数据回退403，没有复现预期旧弹窗；原退出0、Job零8.012秒，七表不变、20文件恢复、845产品输入/67成员/ZIP一致。
- `about-route-actual-v200/result.json` 保留桌面守卫false：宿主桌面变化时租约返回`INPUT_DESKTOP_UNAVAILABLE:5`，原工具停止且仅隔离Job强制清理，未继续GUI输入；确认目标进程已消失后恢复资料。七表不变、20文件逐字恢复、845产品输入/67成员/ZIP一致。该轮不称自然退出或页面通过。

### v91 Windows实际后继

v91对应产品提交`77b71e12dbf5af5d79acdce9f89b632a786d5b11`，重新编译AOT，845产品输入、67包成员和ZIP逐SHA一致，仅`data/app.so`相对v90变化。ZIP `Sourin-Windows-v91-candidate-20261128.zip`，SHA256 `3E2DBC47C63495BDB7AF1A44969C9AE44EDF6191AECB7C28E1C7B12C6E0D8768`。

- `about-route-actual-v201/result.json`：深色原“关于→检查更新→全局代理设置”，晚到新版不弹窗、晚到无效元数据不串Toast；十张旧失败采样与最终代理页逐像素相同。返回原About检查失败时短提示可见，第7–9帧到期消失；原按钮再次检查正常显示新版对话框，原“稍后”关闭。四张关键截图已查看，提示前后上方控件与底部区域逐像素相同。31步自然exit0，Job零8.044秒。
- `about-download-actual-v202/result.json`：浅色原“检查更新→下载更新→全局代理设置”，55字节自造不可执行文件按真实digest下载校验成功后保留在隔离updates目录，未触发打开；十张采样与代理页终态相同。返回About原按钮重试、重新下载同一文件后，Windows真实拒绝打开一次，Toast显示“没能自动打开安装包，请在「关于」页重试更新。”且第7–9帧消失。原检查按钮、全局代理按钮和镜像选项像素不变。三张关键截图已查看，23步自然exit0，Job零8.051秒，没有安装器运行。
- v202首轮像素审查误用整段底部区域，把Toast阴影y805–810算进控件；原false及差异矩形保留。后继依据实际按钮/选项矩形比较通过，未改变截图、产品或Toast时长。
- 两轮各七表不变、20个配置/插件文件逐字恢复，实际网络请求均为本机夹具，两个夹具自然退出。锁屏期间只运行已授权非输入desktop，无宿主输入、焦点或桌面切换。

上述About检查和下载入口实际闭环。完整06其他受影响入口及18项交付保持开放。

## Alternatives considered

仅检查mounted无法覆盖退出动画和被下级页覆盖的情况；全局关闭Toast则会丢掉用户仍在当前页时需要的正常结果。保留原路由可以直接区分这两个场景。

## Consequences

更新检查和下载继续完成已有工作，页面副作用受发起页面归属限制。当前页仍显示简短失败并支持原按钮重试，新增回归防止把所有提示一并压掉。
