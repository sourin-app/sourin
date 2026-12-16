# Agent Note: 原反馈七张封面的 Windows 卡片实测

Status: implemented

日期：2026-11-25

## Problem

[原输入激活记录](2026-11-25-windows-original-cover-search-refocus.md)已保留第一张实际海报和第二次 SetValue 失败。[合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) 01 还需完成原七张卡片，并区分相关作品的其他失败图片。

## Decision

继续使用 v27 包、同一 `w24-original-covers-v35` 隔离资料和对应唯一凭据命名空间，没有 reseed。输入前使用原编辑 tap，再读取实际编辑动作；先前已完成的卡片保留，后继只补未完成卡片。没有改产品源码或重新构建相同 AOT。

## Verification

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `windows-original-cover-search-partial-v37.json`：冻劫、机械凶姬、寒鸦之冬、恶未眠四张原海报已亲眼查看。29 个原生步骤、driver/wrapper、正常退出 0 与 145 次连续 Job 零成员通过。第 29 步的读取在工具 25 秒等待结束后才完成，原实际回执为通过；原 transport false 保留。两次续接因复用旧日志或关键词文件名而在提交下一条命令前失败，原件保留，随后只发原 finish，没有重复原动作。该轮业务仍为 partial/false。
- `windows-original-seven-covers-native-v38.json`：新轮只补电竞女孩、双重偏执，两张原海报已查看；原发现入口返回首页、原刷新按钮之后当前有效封面仍实际显示。19 个原生步骤、driver/wrapper、正常退出 0 和 147 次连续 Job 零成员通过。结合 v36 的潜伏：附身与 v37 的四张，七个原反馈海报全部实际显示。三轮宿主锁定观察均为 0，均在独立桌面且未切换宿主；不将这些轮次追认为锁屏实测。
- 837 个当前产品源码文件、59 个运行包成员与 v27 ZIP 全部再次核对。当前新增内容为测试与笔记，产品字节仍匹配 v27；未 push 或发布。
- 相关结果中的机械姬、机械战争仍显示失败占位，单独保留。`additional-failed-covers-origin-v39/result.json` 在新唯一命名空间、加载核心前设定隔离且确认未登录：机械姬的图片地址实际为站点根目录，三次 HTTP 200 均为同一 1025 字节 HTML；机械战争图片取流均为 502，当前 Windows DNS 查询该图片域名返回 11001。额外经现有系统代理直接请求原地址，分别断连和 TLS EOF，没有取得图片。不修改用户代理，不把连接失败宣称为已永久失效，也不将 HTTP 200 网页计为图片解码成功。原七张图片没有重复下载。

## Consequences

原反馈七张有效海报的当前 Windows 显示案例通过；完整 01 仍需滚动返回、切源、首尾卡片与长标题矩阵，其他实际失效图片继续保留可识别的失败状态。完整 18 项与最终真实数据普通启动仍未完成。后续完整 Windows 外壳隔离方案用于 05 文件选择器和 18 任务栏/托盘，不操作个人 Shell MRU 或用户窗口。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
