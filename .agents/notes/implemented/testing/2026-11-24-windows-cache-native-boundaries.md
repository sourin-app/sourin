# Agent Note: Windows 修复包缓存与解码边界验收

Status: implemented

## Problem

[HLS 分类修复](../bug-fix/2026-11-24-playback-cache-hls-kind.md)的 PlayerPage 回归证明注册参数正确，不能代替实际 HTTP 落盘、新进程读回与媒体解码。宿主仍返回锁定，无法继续 Flutter 页面验收；原合并计划 11 的缓存生命周期缺口继续推进。

## Decision

重新构建 v9 核心和匹配 AOT，835 个产品/补丁源文件、59 个包文件、9 个资源核对通过。源码冻结提交 `af38238`，实际新 gen_snapshot 自然成功；核心无变更，Cargo 增量成功。v8 的全部字节先归档核对，v9 暂存只改变 data/app.so。绑定通过审核过的 prepare_acceptance bind 新建，没有复制旧 buildReferences。

外置无窗口解码探针使用交付包同一 libmpv-2.dll 的公开软件 render API，关闭个人配置、脚本、输入和宿主声音输出，不创建窗口。先用已核对的 120 秒合成 TS 取得真实像素和时间推进；随后只操作新的 Windows 隔离目录及加载前指定的凭据命名空间。原生核心 FFI、真实 HTTP、SQLite、实际块文件和解码结果各自保留，不把工具控制升格为 Flutter 页面验收。

HLS 用两个独立根分别登记旧 range_file 和新 vod_hls，实际取同一完整清单和 43,343,588 字节视频。旧类型 identity reopen 未命中；新类型保存媒体与 255 字节无地址 JSON 清单，合计 43,343,843 字节。切断夹具媒体和 API，换 Python PID，仅凭同一内容身份重开原生 cache_only 通路；软件渲染、关闭/开启及单项清理分别检查。

## Alternatives considered

- 仅使用 native-open observer 或请求成功，无法证明实际落盘与解码。
- 恢复宿主窗口或操作锁屏界面不满足用户约束；后续独立非输入桌面的页面验证另有授权和记录。
- 把无窗口软件渲染说成桌面播放流畅或声音通过，超出了证据范围。

## Consequences

- 本轮能补充 Windows 包中真实核心、磁盘和 libmpv 的边界证据；01–18 的最终 Flutter 页面条件仍逐项保留。
- 合成媒体没有音轨，宿主声音输出关闭；不能称夸克首帧/声音或正常页面起播通过。
- 原下载保护只检查本轮隔离目录内的标记文件，不宣称检查了用户下载目录或其所有文件类型。

## Verification

外置根目录 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。

- `headless-mpv-control-v1/result.json`：50 帧真实渲染，2 秒时间推进，首末 RGB 不同；同一交付 libmpv，无 GUI、无宿主声音输出。
- `actual-hls-cache-v9-r3/result.json`：旧分类 miss、新分类 hit；新 PID 离线读回 74 帧、3 秒推进，媒体/API 夹具账本逐字节未新增请求，上游 0 请求/0 字节；原生 disable 后 miss、enable 后 hit、单项清理全部缓存字节，隔离下载标记不变。夹具自然退出 0，无 handler failure。
- 原 `actual-hls-cache-v9` 失败是探针只计算视频字节，漏清单；r2 失败是探针把上游原始 m3u8 当原生保存格式。原件均保留，r3 按生产 observe_playlist 的无地址 JSON 模板检查精确标签和 64 位十六进制分片引用，核对真实物理块总量后通过，不记作产品失败或重新修复。
- `actual-range-fifo-v9` 原失败：探针发送普通 200 GET，range_file 生产入口只接收已验证的请求范围 206，所以全程没有缓存条目。后继增加明确完整 Range、精确 Content-Range 和每项实际入库资格，不能把原 24 次 HTTP 读取算容量验收。
- r2 确认 24 项实际完整入库、1,040,246,112 字节后，探针在核心运行时读取 SQLite，因生产 EXCLUSIVE 锁失败；压力尚未执行。r3 对这 24 项退出后的隔离资料逐文件复制核对，并在核心加载前只读审计，运行中只观察 stats 与物理块；因零请求账本文件尚不存在而失败，原件保留。
- `actual-range-fifo-v9-r4/result.json` 通过：复用逐字节核对的 24 项并新增两次实际 Range 入库，总逻辑媒体 1,126,933,288 字节。1 GiB 配置的实际 data capacity 为 1,052,770,304 字节，压力后物理块 1,052,132,420 字节。重读没有更新 FIFO 入库顺序或请求上游；真实未读完的 HTTP body pin 住 42 块，压力下全部保留，72 个未 pin 的旧块按入库前缀淘汰。原 body 最终收到 43,343,588 字节且 SHA 一致，全部 pins 释放；原生 clear 释放 1,052,132,420 字节，隔离下载标记不变，夹具自然退出 0。
- `actual-range-fifo-v9-r4/post-exit-sqlite-audit.json` 在核心退出后只读核对：零数据库块行、零物理 blob。运行期间没有改变生产 SQLite 锁模式。此范围接受 FIFO、实际读取保护、容量和原生全清理；不接受 GUI 清理取消、活动写入或半写恢复，也不将 TS 的 mp4 分类别名说成真实 MP4 编码。

补充[合并 Windows 计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) 11 的实现与边界验证；完整 GUI 生命周期、清理取消、活动写入、半写恢复和完整 FIFO 压力结果继续记录。已通过的 JS 全文保存、重开、取消不写和排序没有重跑。
