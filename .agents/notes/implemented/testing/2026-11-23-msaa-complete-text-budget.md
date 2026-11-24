# Agent Note: MSAA完整文本预算与真实截断负控

Status: implemented

## Problem

原512 UTF-16文本预算在真实播放与下载页面误将仅58节点、最大深度12的树变成不完整树：`FromBstr`把合并组正文截为512并置`tree_truncated=true`，原read-tree正确返回22。原[v3错误证据](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/cache-management-viewport-real-v3/step-005/raw.log>)保留；该跑次整体失败，不追认页面显示等于管理操作通过。

## Decision

派生探针把`FromBstr`完整文本硬预算改为8192 UTF-16单元，超过仍截断并全树失败，保留原1000节点/深度32/foreign/身份/角色/祖先/无焦点输入等门。原C39、observed4/E2、v6/B1C原件不覆盖。派生v7仅替换两个helper路径，反向替换后与原v6全部字节一致；原生命周期/监视/自然退出断言保持。

增加真实`SysAllocStringLen`→`SysStringLen`→production `FromBstr`控，验证4096全文、8192边界、8193截断、Unicode/surrogate/嵌入NUL、空BSTR。不是伪COM返回或只编译。预算修复只作用外置任务探针，产品、SDK、metadata、缓存索引均不改。

## Alternatives considered

- **保留512**：输出最小且原失败门可靠。未采用：真实合并组已超过，无法完整取证；不完整原树不能当可操作树。
- **忽略tree_truncated继续动作**：操作路径最短。未采用：会丢掉原完整性门，给截断祖先/重复标签假绿。
- **改产品分组或SDK输入通道**：可以减少AX合并正文。未采用：此缺陷在探针预算，扩大产品/依赖改动会混淆本次根因。

## Consequences

收益：8192内取完整组正文，原实树不是被截断后的伪全文；预算溢出仍真实拒绝。代价：每节点文本输出上界增加，仍有1000节点硬界，不无限读取。真实GUI下完整取证、容量/取消/clear/开关与原Quit结算仍须运行，原失败不翻案。

## Verification

- [原算法真实BSTR RED](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/native-text-budget-v1/baseline-red.log>)：input4096、returned512、truncatedtrue、targetReachedtrue，exit190；build0，非setup193。baseline exe与两CPP归档保留。
- 两派生helpers原编译flags构建0；各五真实BSTR控均0，单8193负控各exit22；原qualify-guards/player28/back2/provenance及observed31匿名控全部实际执行0，未改断言。
- [派生字节回执](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/native-text-budget-v1/derivation-receipt.json>)证明仅两helper路径变化；原v6 B1C与原binary C39/E2哈希保留。
- v4同包/MH29CBE下Root亲见实际1280×1460页面，005 read-tree自然接受：58节点、maxName546（超过旧512）、无truncated/foreign，完整GUI文本预算部分已验证。006后Root亲见1 GiB蓝选中/上限1.00 GB；原客户端退出后只读SQLite实际enabled1、limit_bytes1073741824、133块/126770198bytes一致。
- 整v4仍失败：007已full-live验证的spawn helper76244/held568在QFPI error5前后wait0均TIMEOUT，缺signal/birth/positiveExit/doubleCode终态链，原owner强门失败并forced cleanup；不以正常read raw/主monitor无错追认。原5GiB恢复、clear/cancel/toggle/原Quit完整结算仍待。
- 原v3 resize请求2400实际被限制为1460，精确尺寸断言失败保留；v4只请求并实测1460且原位置/noActivate/foreground保持。该布局不证明原800滚动或2400布局通过，失败原件不倒改。

## Relations

- [原严格主窗口终态守卫](<2026-11-22-main-window-terminal-guard.md>)保持。
- [缓存物理重验决定](<../bug-fix/2026-11-22-cache-dedup-physical-byte-revalidation.md>)不因探针预算改动失效，也不替代UI管理验收。
