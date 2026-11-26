# Agent Note: Windows 切源后迟到列表的页面与健康归属

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)13；接续[首页状态](../bug-fix/2026-11-26-windows-home-source-availability.md)与[搜索取消](2026-11-26-windows-search-cancellation.md)。配置变更及ABA仍归12。

## Problem

首页已有代次检查与组件回归，仍需在真实Windows包确认：旧源列表在切源后成功或失败，都不能改写当前源的作品或错误提示；健康记录应留在实际发出请求的源。

## Decision

沿用v61、原`w24-home-states-v51`隔离资料和唯一凭据命名空间。通过原开关临时启用已有A/B源，以原AppGet源延迟13秒返回列表，原刷新后切B。没有改产品、原driver、租约或守卫；动作时间取原helper的QPC，响应时间取服务端单调时钟。

## Verification

外置根为`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`，最终`home-late-actual-v76/result.json`。

- 初次JS目录延迟13秒，源请求在切B前已达到registry的8秒目录超时；不能算迟到成功验收。`home-late-fixture-v75/late-success-not-accepted.json`及原树/请求保留。服务向已关闭连接发送时出现WinError10053，夹具自然退出，不称无异常。
- 后继AppGet列表200：原切B动作结束早于两份旧列表响应，B已显示自己的分区/作品；旧成功到达后仍为B，无旧分类和内容。
- 后继AppGet列表503：同样先切B后返回两份503，B保持自己的作品且无错误/重试。健康文件两份失败准确保留在AppGet的对应列表记录，含network/503；B仍为成功，未串写。
- 恢复正常服务并原按钮切回AppGet，两个当前分类和列表重新成功。原开关关闭A/B，首页选择仍为原AppGet；prefs整份相同，停用集合完全相同、无重复，三个JS字节相同。停用集合的序列化顺序因正常开关改变，初次把列表顺序当业务状态的审计断言失败保留，后继按集合核对，未改写资料。
- 40业务步/41命令，原Ask/Quit自然exit0，149次Job零成员持续8.021秒；七业务表逐行一致且SQLite完整性通过。844产品源码、67成员及v61 ZIP匹配。实际迟到失败截图已查看。

## Alternatives considered

服务器在切源后响应不等于产品仍在等待，必须排除产品已提前超时。目录请求的8秒限制与现有原工具每步约9秒不匹配，本轮保留目录待验；没有延长产品超时或改变输入守卫来迎合测试。

## Consequences

接受首页列表迟到成功/失败拒收及健康归属、切回恢复。目录迟到、源列表读取失败原生路径及完整13仍开放；不将已完成搜索取消重复测试。整份18项与最终真实资料普通启动继续。
