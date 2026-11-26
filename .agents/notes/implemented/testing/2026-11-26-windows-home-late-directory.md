# Agent Note: Windows 首页迟到目录与弹窗键盘失败

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)13/15；接续[迟到列表](2026-11-26-windows-home-late-list.md)。

## Problem

原目录夹具延迟13秒，在切源前已达到8秒超时，不能证明正在等待的旧目录不会覆盖新源。继续实际Windows验收，并保留原失败。

## Decision

沿用专用Windows guest、`profile-v1`与`sourin-feedback17-smoke-w24-full-guest-v1`。通过原安装JS入口加A/B夹具，A延迟6秒；新输入工具保留磁盘身份、新鲜度和像素守卫，仅缩短动作后的截图等待，截图不代替最终页面判断。不操作宿主输入或焦点，不更改产品超时。

## Verification

外置根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。汇总为`guest-home-fixture-v77/acceptance-result.json`，GUI截图在`windows-full-session-isolation-v1/guest-v1/`。

- 迟到200：A请求9252.446545，B请求9253.4700532，A响应9258.4470917；B已加载自己的分区和作品，旧目录返回后没有被覆盖。截图`guest-current-v61-late-ok-052.png`。
- 迟到503：A请求9341.3982901，B请求9342.4819913，A响应9347.3995669；B保持自己的内容，无A错误。截图`guest-current-v61-late-fail-055.png`。两轮A均6秒返回，未达到8秒超时。
- 实际源卡和请求详情显示A首页503、A先前分类内容成功、B成功。健康归属只确认了实际UI，未导出完整健康JSON。
- 新发现15失败：`escape-064.same-view.json`确认整窗像素一致且按键已送达；065截图弹窗仍开着，最小化按钮有焦点圈；067按Tab后焦点到最大化。原关闭X可关闭（069）。保留`keyboard-business-failure.json`，整轮`passed=false`，不能将按键工具成功当成业务通过。
- A恢复正常服务后，卡片“重试首页失败项”提示没有可重试的列表失败；没有发A首页请求，不算恢复验收。随后原开关停用新增A/B，原示例源、原偏好、设备标识和代理文件SHA保持。新增插件、缓存、目录及健康记录保留，不声称所有资料不变。
- 原标题栏关闭后PID5424自然exit0，无残留产品窗口。命令48/53七张业务表行摘要及SQLite完整性完全一致。命令49验证guest部署；844源码、67包成员和ZIP再次匹配v61。
- 旧观察过期（025/036/060/062）、044目标像素变化均停止输入，原证据保留。汇总脚本默认编码导致中文标签匹配失败、与夹具同名结果文件冲突均保留false；后继显式UTF-8读取且另存验收文件，通过审计，没有改写原日志或夹具结果。

## Alternatives considered

没有放宽原输入守卫，也没有用虚拟机耗时当宿主性能成绩。键盘前重新截图必须整窗逐像素一致，原30秒键盘守卫仍运行。

## Consequences

接受13首页目录迟到200/503拒收与UI健康归属。13源列表读取失败原生路径和覆盖汇总、15弹窗键盘、完整18及最终真实资料普通启动继续。
