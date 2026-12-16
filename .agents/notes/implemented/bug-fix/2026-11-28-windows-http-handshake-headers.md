# Agent Note: HTTP源首次连接携带配置的请求头

Status: implemented

历史状态说明：implemented; HTTP handshake accepted on Windows

Date: 2026-11-28

Relations: [Windows合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)12；接续[源配置草稿与保存边界](2026-11-28-windows-source-import-drafts.md)。

## Problem

v85/v161实际编辑HTTP源后，地址和自定义请求头已落盘，同进程及重启编辑页准确读回，但服务端四次manifest握手都没有收到配置的请求头。初次安装、保存时重新握手和启动时重连都走HttpProvider::connect；它直接发送请求，漏用了spec.headers。后续home等请求与健康检查已有请求头，导致需要身份头的服务连第一步都过不了。

## Decision

在connect发出manifest请求前，按与后续内容请求相同的方式应用spec.headers。保持现有服务器拒绝、契约检查与超时处理，公开源的空头配置仍可用。存储格式、地址和源身份不变。

## Verification

- v161两次Windows实际启动54步的原业务false保留，页面草稿/保存/重开有限通过单独记录；四条原HTTP请求观测到的自定义头均为null，保存只触发一次新握手。隔离配置恢复，七表与JS不变。
- 干净前提交worktree的HTTP生产文件与修复前当前文件SHA相同。新增实际loopback服务检查在该副本中2失败、2通过：带头握手与更换地址/头后重连失败；公开服务空头成功、受保护服务空头401正对照通过。保留`http-headers-baseline-v162`。
- 修复版同一组实际loopback请求4项全部通过；首次连接、home和健康请求都携带initial，更换地址后的握手携带edited；公开源与401拒绝正对照保持。当前与基线各12条既有编译warning，未新增。
- 既有HTTP单元检查7项通过，覆盖地址拒绝、契约解析及错误提示。
- v86/v163两次Windows实际启动42步：初次连接与启动握手均收到initial；原保存错配头返回401，旧配置不写、草稿保留、原保存恢复；改正后原保存及新进程重连均收到edited，编辑页准确读回。五条服务端请求和磁盘记录相互核对。两次自然exit0、Job零各8.032秒、七表不变、全部隔离配置恢复、JS不变，845产品输入与67包成员/ZIP一致。
- v163总体false保留：HTTP错误露内部异常与响应正文，“添加直播”三个可编辑框同父且名称为空；没有按坐标尝试编辑。请求头链路有限通过，两个表单问题接[配置表单反馈](2026-11-28-windows-source-form-feedback.md)，完整12或18项仍开放。

## Consequences

填在HTTP编辑框里的自定义头从第一步连接开始生效；需要身份头的源可以进入原有契约校验。服务端是否接受具体值仍由服务端决定，不将401改成成功。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
