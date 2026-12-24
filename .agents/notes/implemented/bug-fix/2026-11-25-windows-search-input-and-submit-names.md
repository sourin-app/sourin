# Agent Note: Windows 搜索输入与提交动作的名称

Status: implemented

日期：2026-11-25

## Problem

[合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) 01 的原失败封面需要从真实源入口逐张核对。当前 Windows 核心已通过真实搜索找回原截图中七部作品，系统/直连/系统后继共 21 次 HTTP 200，同一作品三份图片字节一致。探针 Python 缺 Pillow 的失败原件保留，后继使用已下载字节本地解码 21 份，没有重复联网。七张原海报已查看；不代表客户端卡片显示通过。

v35 新隔离资料的实际首页当前封面显示通过，原搜索入口能打开。但 MSAA 读到的唯一搜索编辑框名称为空，提交与底栏导航都叫“搜索”。已审查的 SetValue helper 明确拒绝空名称，因此没有尝试空参数或放松原守卫。三步原操作与正常退出通过，原作品卡片验收 false 保留。

## Decision

原搜索输入增加语义名称“搜索关键词”；原提交按钮显示文案保留，用 Text 的语义标签区分“开始搜索”与导航“搜索”，忙碌时读作“正在搜索”。原输入、按钮启用、搜索提交及取消逻辑保持，不增加测试控制入口。

## Verification

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `original-feedback-cover-origin-v34/result.json`、`original-cover-local-decoded-v34/result.json`：七个原标题全部精确匹配；21 个 HTTP 200 已本地解码，JPEG/WebP，三种请求逐作品字节相同；没有使用个人凭据或取流。原 ModuleNotFoundError 保留为工具环境失败，没有把它算成产品解码失败。
- `windows-original-cover-search-red-v35.json`：原首页截图、原搜索页与空名输入节点保留；三步、929 次锁定观察、应用退出 0、149 次连续 Job 零成员，无宿主输入或桌面切换。
- `search-native-name-red-v35`：真实 SearchPage 两项 RED，分别为输入空名称和提交名称混同。`search-native-name-green-v35`：14 相邻项通过，新增两项在测试收尾的 foundation 全局变量校验失败；业务断言已过，但整轮仍记失败。恢复平台覆盖放进测试 finally 后，`search-native-name-green-v35-r2` 两项通过，原语义 setText 写入关键词、启用按钮、原 tap 调用真实搜索流程的 runner 均核对。相邻 14 与后继两项合计 16，不重复计数。
- 静态分析无 error/warning，四条既有 info 未改。源码改动仅三行；搜索排序、过滤及迟到结果逻辑不改。

匹配新 AOT 与原七个封面的实际 Windows 卡片后继继续推进。对应原源采用已有隔离系统代理配置和 API 域名例外，不修改用户代理或 Windows 注册表，不把这个例外写入产品。完整 01/18 与真实数据普通启动保持开放。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
