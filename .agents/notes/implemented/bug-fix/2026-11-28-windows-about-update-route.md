# 关于页更新结果的页面归属

Status: implemented; Windows regression passed; packaged successor pending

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

匹配修复的AOT及实际Windows后继仍待完成，完整06和18项交付保持开放。

## Alternatives considered

仅检查mounted无法覆盖退出动画和被下级页覆盖的情况；全局关闭Toast则会丢掉用户仍在当前页时需要的正常结果。保留原路由可以直接区分这两个场景。

## Consequences

更新检查和下载继续完成已有工作，页面副作用受发起页面归属限制。当前页仍显示简短失败并支持原按钮重试，新增回归防止把所有提示一并压掉。
