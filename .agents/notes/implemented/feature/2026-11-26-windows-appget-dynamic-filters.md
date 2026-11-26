# Agent Note: AppGet 动态分类筛选

Status: implemented

Relations: 接续[源定义分类筛选](2026-11-26-windows-category-filters.md)，归[Windows合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)08；不代替完整08/13/18验收。

## Problem

真实AppGet首页返回filter_type_list，但CspCategory及桥接层仅保留id/name，list也丢失filters。分类id直接拼URL，含&时被拆成额外参数；错误筛选格式被当作无筛选成功。

## Decision

CspSite增加兼容的categories/list_filtered方法：旧适配器用原home/list，无筛选定义不生成选项；不支持的非空筛选明确拒绝。AppGet覆盖新方法，一次当前首页请求同时得到分类及筛选，保留源顺序、源值，只做已知协议维度的名称翻译；去重/去空标签，不增加本地年份或地区。分类刷新不依赖导入快照。

请求仅接受真实协议支持的class/area/lang/year/sort，值及分类id分别URL编码；空值和上游的“全部”按真实值传递。返回错误保留parse/network类型，原无筛选调用保持兼容。

## Verification

外置证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `appget-filter-protocol-v73`、`-r2`：已授权隔离配置只读HTTP；实际首页6类，其中5类含filter_type_list，源提供维度、顺序和选项。筛选有效值HTTP200；不存在的筛选值超时如实保留，不能记成正确空结果。
- `appget-filter-protocol-v73-r3`：真实year=1997请求返回30项，抽查前两项详情均明确vod_year=1997。仅保留脱敏字段、SHA与时间，不保存请求凭据、不改源配置。
- 已有`.probe/r3-batchA-AppGet.disasm.txt`只读协议说明与真实字段相符；未运行Android/TV，不将原协议查看作为跨端验收。
- `appget-filters-core-red-v73`三项业务RED保留：动态筛选丢失；坏格式伪装成功；分类ID未编码且请求筛选丢失。`appget-filters-core-green-v73`三项后继通过；`appget-filters-adjacent-v73`原AppGet回归32次通过/1个显式网络用例忽略（包含既有重复test属性）；动态分类桥3项、宿主HTTP/JS/FFI筛选3项通过。真实网络另用上述脱敏只读协议证据，不把忽略用例算通过。
- 上述套件去重后共32个不同核心场景通过；Dart未改，沿用v60已通过的30项页面回归。
- v61新核心构建成功，复用经源码核对的v60 AOT；844个源码、67个运行成员与ZIP逐SHA核对，唯一变化为核心DLL。`appget-filters-actual-v73/result.json` 实际23步通过：不默认选第一项、年份与含中文/空格/&的类型组合、换类清旧、第二页503保留第一页与原页原筛选重试、目录503后采用新ID/名称/语言维度，以及源定义的“全部”真实传值。原Ask/Quit自然exit0，150次Job零成员持续8.031秒；七业务表、三个JS和源开关不变，未重置资料。
- `real-appget-filters-v73`及`-r2`真实核心分类成功，但组合列表20秒超时；独立只读请求两种参数顺序也各25秒超时，原失败全部保留。页面验收结束后的`real-appget-filters-v73-r3`使用同一v61核心/原隔离资料，不筛选、年份、排序及组合四请求均返回30项，用时1.416/2.484/1.334/0.266秒。组合前两部与此前详情年份1997的作品相同，源配置SHA不变。没有将暂时超时判为整源失效，也未把网络恢复说成产品改动。
- [08覆盖验收](../testing/2026-11-26-windows-category-coverage.md)汇总当前与历史后继；整份18项及真实资料普通启动仍开放。

## Alternatives considered

不为所有CSP构造固定分类和年份；新增可选方法避免为支持一个源而修改几十个无筛选源的数据构造。只给页面补按钮无法修复请求丢值，故同时接通协议。

## Consequences

只扩展已有证据的AppGet；其他适配器若将来声明筛选，需要实现对应请求，不能无声回退未筛选结果。Dart/引擎未改，后继包必须使用新核心并核对与v60界面的兼容来源。
