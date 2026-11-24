# Agent Note: 缓存作品入口以可信续播 metadata 恢复精确身份

Status: implemented

日期：2026-11-22。范围：Dart 续播 metadata/service 与 Shell→MediaPage→Player 身份接线。A2/B3 源码已冻结；implemented 只表示本批源码决定落地，服务42项与真实生产宿主1项是组件证据，不表示新运行包、全API离线实机、媒体解码或输入Save验收。原 [缓存 FIFO 决定](<../feature/2026-11-21-persistent-playback-cache-fifo.md>) 保留独立媒体块/唯一表示/SHA/FIFO/原生epoch所有权；本篇仅补入口身份缺口，不翻转原决定。

## Problem

[旧全API离线入口审核](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/api-offline-cached-entry-review.md>) 记录旧包已缓存卡可见，NAV仍先请求详情/episodes，API断连后默认路由缺初始ep/line，未打开/b媒体。[Range默认首集审核](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/range-cross-process-path-review.md>) 另证best=0时已取到的真实eps/id被默认route丢掉，因此实际/s持久Range复用虽通过，不是identity-only入口正控。旧完整Progress有真实episodeId（可为URL）但没有足够line/order；native索引只有opaque关联，不从digest/标题/第一线路猜回四元组。

## Decision

[PlaybackResumeMetadata / private type](<../../../../lib/core/playback_resume.dart>) 复用已有DiskCache v1信封，固定文件 `playback-resume-metadata.json`，自有schemaVersion=1。每row只持久scopeDigest=SHA256(JSON[source,content])、episodeDigest=SHA256(JSON[source,content,episode])、真实非URL lineId及可选一基episodeOrder；不重复明文source/content/episode、title、stream URL/Header/token或/b临时能力。line最大256且拒空、control、URI/地址形态；order只null或>0且≤int32上限。cap512拒新增溢出，不驱逐造成多line/toporder歧义证据丢失。

lookup真实读盘并join同scope现有Progress；episodeId与展示title来自匹配Progress，不改其既有schema。无descriptor/损坏/未知schema、重复Progress、多个line、多候选缺order或最高真实order并列均miss，不按写入时间/标题/first-line猜选。只有lookup可构造私有 `CachedPlaybackIdentity`；provider JSON或普通loopback URL不获此身份，metadata found绝不是native hit。无TTL、无永久URL，native每次严格reopen仍独立验证唯一完整表示、实际SHA与epoch。

[只读dataDirGeneration](<../../../../lib/core/disk_cache.dart#L94-L119>) 在输入路径实际不同的init递增，同输入路径幂等，debugReset每次递增。服务在native register/reopen派发前捕获generation+dir+自己的epoch ticket，A→B→A亦失效；队列、写后读回、typed isCurrent/matches与UI使用均检查同票据，epoch不写row。使用 [main依赖](<../../../../pubspec.yaml#L110-L111>) 中现有synchronized3.4.2 Lock与crypto3.0.7，不手写mutex；锁只串行metadata IO，不等FFI返回后才捕获当前根。

[service](<../../../../lib/core/playback_disk_cache.dart>) 仅在native accepted registered/local /s或strict decoder通过的cache_only结果后排advisory记录。旧2s注册/500ms重开预算不扩大；record失败不丢已接受proxy、不升级为provider健康失败。wrap的recordResumeIdentity默认true供显式完整身份调用；Player只有实际ep.flag、来自真实episodes的selectedFlag或当前typed身份才设true，原sourceCode字节注册fallback保留，但仅sourceCode时false不录metadata。

clear任何content先同步失效全部descriptor再native派发；enabled=false或limitBytes=0亦提前失效。native实际disabled回包仅同captured根/generation/epoch仍有效时消费，显式cleanup不重复；旧回包不禁用新根。已发布旧writer在同Lock清其captured根，清理失败阻止旧sidecar恢复，debugReset不清该failed-cleanup/disabled guard。原DiskCache.write/replace IO不改，服务对实际读回payload、根和epoch进行ack；不信其write(bool)可能忽略_replace失败的返回。局部quiet IO zone只抑制metadata坏JSON/advisory错误原值打印，不影响其他cache owner。

[Shell](<../../../../lib/shell.dart#L5654-L5728>) 在mineProgress之后、getDetail之前做本地lookup，检查typed isCurrent/matches及真实Progress ep匹配，通过既有route传typed身份/真实展示信息，不伪造episodes/index。在线best=0只要属于真实eps合法范围，也透传真实eps/id。[MediaPage](<../../../../lib/ui/media_page.dart#L1607-L1614>) 纯透传，右侧详情仍可独立失败。

[Player](<../../../../lib/ui/player_page.dart#L2429-L2526>) 仅在episodes尚空、精确unlisted ep、同scope/current ticket时为原PlayRequest补line/实际order，绑定首resolve generation与playSessionGen；不另造第二load、不改selectedFlag。真实列表到达、换集/源/台、retry新resolve、显式session变更和销毁清hint；保持原attempt/open/取消守卫及cache-only失败后的network retry。[wrap录入](<../../../../lib/ui/player_page.dart#L7724-L7781>) 与 [strict reopen](<../../../../lib/ui/player_page.dart#L6825-L6862>) 各传真实一基order或null，不猜sourceCode为line。

只读CACHE路由事件区分resume_record recorded/miss、resume_lookup descriptor_found/none、strict native_reopen cache_only/miss；只打印schema/stage/kind/elapsed与scope/episode/line SHA摘要，绝不raw IDs/URLs/Header/token/错误。它用于根的真实计数，不注入状态/帧，也不把descriptor_found标成媒体hit。

## Alternatives considered

- **复用native opaque索引反推身份**：已有绑定/展示字段，避免再落一份metadata，是最小储存方案。索引没有可恢复raw四元组，digest/标题不提供真实ep/line；不逆hash或遍历猜线路，采用hash sidecar与已有Progress join。
- **持久完整身份/临时locator直接开流**：读入口简单、无需join即可回放，是减少API依赖的直接方案。既有episodeId可能是URL，重复raw字段及临时/b/Header/token扩大隐私和过期能力风险；只存最小摘要/真实line/order，原URL仍由native本次严格重开签发。
- **全局修DiskCache写入回报**：能改善多个owner的写入正确性，收益面最大。会改变无关cache的IO契约，本批不扩此修复；只增只读根代次，并在本service真实readback/root/epoch判ack，不以write(true)宣成功。
- **按metadata时间或首线路消歧义**：省掉miss、易取得可展示候选。时间/标题/首条不证明实际选集线路；用一基真实order且唯一，否则保守原网络路径。

## Consequences

收益：API缺失时有可复核的最小身份提示，入口无需猜raw元数据；原媒体byte/SHA/epoch所有权不变，失败优化不破坏原播放。代价：额外小型sidecar与串行IO/readback，root/epoch票据和导航失效约束；单content clear保守失效所有descriptor降低复用，cap512/多义/旧无descriptor均可miss。旧opaque-only缓存不自动回填，需要后续真实accepted writer建立新记录。无性能/整源/普通窗口模式承诺。

## Verification

原A2/B3首批源码冻结SHA（前述首入口/服务回执）：type `9044E003CEA6F808ADABDA0B2D429944E2D833288369FD3064DC29790A1F56C8`；service `93676268A55AFB646226BC48221DD27D93F9CD280FD27E8FB3553DF30216EFCE`；Shell `1B5A9BAD8585D98E78F4958B2237F8278B2A8A2DB5C6B609B5A0968458D3C806`；Media `B6608C47D49646C475CE262ADCCDA36D8D470B50E5E00AB8A32B82EF9EB3B062`；Player `666BBAC88D12B6BD9FD5B02BBB221E7D8A67AC123B3898304198AFD212B6DB40`。首A freeze的4C89/E6C被零关闭/一基修正替代，不混用当前SHA。

| 原件 | 实际结果 / 范围 |
| --- | --- |
| [writer RED](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/resume-metadata-writer-red.log>) / [exit1](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/resume-metadata-writer-red.exit>) | 旧API wrap/local/s及精确register前置先过，真实目标文件不存在、test98 false vs true；有效服务writer行为RED，未手灌目标JSON。 |
| [零容量RED](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/resume-metadata-zero-capacity-red.log>)、[disabled回包RED](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/resume-metadata-native-disabled-response-red.log>)、[order0 RED](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/resume-metadata-actual-order-zero-red.log>) | 三个独立exit1：旧typed仍current/latewriter录入、实际disabled回包未失效、非法order0落盘，都是到目标的业务RED，原件不改。 |
| [首service尝试](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/resume-metadata-service-green-v1.log>) | IOOverrides base/type SDK编译诊断，新metadata测试未执行；仅旧adapter16通过，不计23RED/GREEN或39通过。 |
| [service GREEN_v2](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/resume-metadata-service-green-v2.log>) / [exit0](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/resume-metadata-service-green-v2.exit>) | 26新metadata+16原adapter=42 passed；真实writer文件、读回、paused真实flush/rename、OS目录失败、ABA/clear/disable/歧义/隐私/边界已跑。native transport受控，只是服务组件层。 |
| [完整隔离host RED_v5](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cached-entry-shell-red-v5.log>) / [exit1](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cached-entry-shell-red-v5.exit>) | safe task roots/真实empty scanner/productionwriter+reset lookup先过；真实Home卡callback→Shell→Nav API失败→MediaPage/NativeController，到386 BUSINESS_RED_TARGET expected reopen1 actual[]。 |
| [host GREEN_v2](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cached-entry-shell-green-v2.log>) / [exit0](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cached-entry-shell-green-v2.exit>) | 同原业务断言实际1 passed，lookup→strict native_reopen cache_only→一次guarded open(emptyHeaders)/providerResolve0/无重新register，右详情独立失败允许存在。真实NativePlayer/controller，最终open/纹理/native响应仍受控，不称实际解码。 |

Host RED尝试v1缺import编译、v2 startup mock、v3 scanner未完整隔离、v4 prebody exit79均保留为诊断，v3虽到目标也不记完整隔离有效RED；不引用fixture外Title/目录。[host首GREEN尝试](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cached-entry-shell-green-v1.log>) prebody79/did-not-complete/NoTestsMatch亦仅诊断，不归UI业务失败。有效host依据v5与GREEN_v2，不吞tester异常、不关闭scan造绿。共有42服务+1生产host组件证据，不把两数字替代新包。

此前旧包HLS/b暖Two与Range/s持久Range真实解码/自然退出仍保持其原范围；旧全APIoff卡入口失败和默认首集身份缺口原件不改为通过。本批代码修复的真实全APIoff同包新PID/b解码、0媒体账本、原Ask自然退场，新命名输入实际改变/Saveenabled/完整合法JS落盘/新PID回读，以及额外UI失效对象、best0/no-mine竞态、合批build/新包实机仍以root后续回执为准；本批旧播放器/事件组件回归已取得如下原件。未有该新包/实机通过声明，未复跑旧20步骤或旧媒体正控。

### 2026-11-22 合批前完整回归（实现不变）

| root 已跑原件 | 实际结果与边界 |
| --- | --- |
| [三native回归](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/resume-entry-native-regression-green-v1.log>) / [exit0](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/resume-entry-native-regression-green-v1.exit>) | 14 passed：新Shell host1+原cache host7+原event host6，均实际执行；受控open/texture的宿主组件，不是新包解码。 |
| [metadata/input/source/controls回归](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/resume-input-component-regression-green-v1.log>) / [exit0](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/resume-input-component-regression-green-v1.exit>) | 整组84 passed，含26 metadata+16原adapter及input/source/controls；重叠于前述服务42和宿主1，不累计为新的产品通过数。 |
| [完整vendor源门禁](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/resume-input-vendor-gate.log>) / [exit0](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/resume-input-vendor-gate.exit>) | archiveVerified=true，136 upstream/130未改（6处补丁），全部apply/reverse exact roundtrip，原textfield focus-only前驱亦真实roundtrip；runtimeValidation明确Not performed，不代替UI/Save。 |

以上回归使用同一冻结A2/B3源，旧有效writer/hostRED、诊断和旧包媒体原件不动。root接下来一次合批Flutter release（lib/shell.dart）与新独占runtime/manifest绑定，当前未有其构建/部署或实机通过回执；全APIoff真实/b解码、完整输入Save及新PID回读仍待，不预填成功。本代理仅读回原log/exit并更新此note，未运行任何测试、构建、GUI或门禁。

### 2026-11-22 后继：缓存请求元组贯穿 FFI 与 SDK准备

原B3源码/held包下两个独立有效业务RED保留：[FFI在途RED](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-entry-detail-replacement-red-v1.log>) / [exit1](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-entry-detail-replacement-red-v1.exit>) 中真实详情B及currentEpisodeB先证，held142ms<500ms后strict A结果仍实际openA，475 BUSINESS_RED_TUPLE expectedempty/actualoneA；[texture readiness RED](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-entry-texture-replacement-red-v1.log>) / [exit1](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-entry-texture-replacement-red-v1.exit>) 先证strictA已返回、真实SDK texture尚未ready，再B回填/释放Resize，528同业务断言失败。不是setup或budget超时。[旧代码sameTuple正控](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-entry-same-tuple-positive-v1.log>) exit0，单A/noResolve/noncancel；原服务42/主host1没有覆盖两新窗口，不回标它们为全race通过。

唯一Player后继源码 SHA `4951EA6FC8BC8C2D3BC04E85FC3F3A955543861680627BA516FBB2479C1A565F`（替代旧Player666B…的当前实现；Shell/Media/服务/type未改）。[owner](<../../../../lib/ui/player_page.dart#L721-L734>) 在strict reopen前捕获真实source/content/episode/line与resolve/session，候选Expando携同一对象直到actual open；[FFI finally](<../../../../lib/ui/player_page.dart#L6825-L6862>) 未移交时才release且仅identical清pending，旧完成不清新owner。[connecting新token](<../../../../lib/ui/player_page.dart#L7632-L7664>) 合法移交到同owner而不丢tuple；每个native准备await后到实际open均核原owner/代次，metadata/current-root有效或native cache_only不自动证明当前UI元组有效。

[有限取消](<../../../../lib/ui/player_page.dart#L6746-L6809>) 仅still-pending且拥有当前attempt的tuple变化，退休原resolve/session/seek/candidate，走原Cancelled，不returnmiss后resolve旧A；loading=false、清旧streams/current、generic可恢复错误，retry=_reload读取当前B。updateEpisodes对duplicateID保留pending真实line，不猜first；sameTuple/title/order回填不取消，openCompleted后释放pending，不泛化为已播放时所有metadata更新停止流。[进度门](<../../../../lib/ui/player_page.dart#L12176-L12179>) 在取消后抑制旧position/duration保存，至下一实际guarded open才恢复。原2s/500ms、decoder/emptyHeaders、metadata/file schema及Native byte/epoch所有权不改。

[4case GREEN_v2](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-entry-owned-tuple-green-v2.log>) / [exit0](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-entry-owned-tuple-green-v2.exit>) 实际4 passed、约5s完成：原入口、FFI中B取消、实际texture等待中B取消、sameTuple保留，全部原业务断言。[首GREEN_v1原件](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/cache-entry-owned-tuple-green-v1.log>) 仅first1pass，second writer setup挂起>120s后root停止ownedJob，2/3/4未执行不计GREEN；仅test finally在旧WidgetZone尚可pump时加有界pump+真实flushSubmittedMetadata再dispose/reset，属于cross-FakeAsync IO前置，不伪bool、不删断言、不再改4951源码。

[最新NativeRegression_v2](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/resume-entry-native-regression-green-v2.log>) / [exit0](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/resume-entry-native-regression-green-v2.exit>) 实际17 passed=新host4+旧cache7+event6；与旧14/42/84队列重叠，不累计产品通过数，也不把texture0/受控open当媒体解码。retryB、duplicateID等未独立实跑的场景仍不外推。

修前60-member held Runtime/MH `BF7CBEED0587681F9D75EFF7FEA9216ED9BD3E2F29220788274CF9D052ECFD18` 保持immutable、未GUIaccept；该节写入时root正只增量构建affected Flutter AOT（BuildOnly、不Rust），新runtime/MH另起不覆盖旧manifest。该阶段未收新产物/GUI/fullAPIoff/真实Save新PID验收，后继新MH事实见下，不写成功。本段仅同一身份ownership决定的后继事实，原两RED/旧正控/诊断原件不改，本代理未运行。

### 2026-11-22 新60成员包：实际metadata录入与全API离线媒体部分证明

新runtime `runtime-resume-input-owner-fixed-20261122` 的MH `2922A5C719CE6E5867657A9B6A57DF283CECAE3C4E547834D37DC84F01A3CCBB`、60成员，与修前held BF7包分开，不覆盖其manifest。[fill PID45708](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/next-resume-hls-fill-v1/ready.json>) / [新PID46068](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/next-resume-hls-full-off-v1/ready.json>) 使用同一current-hls-profile-v1、无reseed；以下是真运行而非host受控open，但每层通过资格独立。

fill APIon：[原始路由日志](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/next-resume-hls-fill-v1/app.raw.log#L41-L71>) 先resume_lookup none，再实际native_reopen cache_only287ms与writer recorded；[真实sidecar](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/profiles/current-hls-profile-v1/profile/APPDATA/app.sourin.player/playback-resume-metadata.json>) 有schema1、scopeDigest5c559797…bad33、episodeDigest8e9e3c4d…5e8482、lineId=owned-release/order2，不手灌四元组或locator。root亲看Two90.958/frame2183→119.958/frame2879与原Ask；[fill终态](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/next-resume-hls-fill-v1/result.json#L629292-L634675>) passed/lifecycleAccepted/HWNDgone=true、app自然exit0/forcedfalse、monitor/cleanup[]，只覆盖APIon实际录入/暖复用，不标完整APIoff通过。

全API+媒体off：[真实卡入口→cache-only日志](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/next-resume-hls-full-off-v1/app.raw.log#L41-L65>) 先descriptor_found、native_reopen cache_only100ms、实际/b open且headers={}，右详情API错误可独立存在；root亲看Two7.208/frame173→119.958/frame2879是真图形推进。[origin账本](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/resume-owner-hls-boundary-v1/requests.jsonl>) generation2只有5次API headers/body前断连，各sentBodyBytes0，媒体0请求/0payload。新入口所需最小身份与实际缓存读取/解码已取得部分实证，不从0payload单独推命中，不伪造FFI调用次数字段。

| 主app实际排空 | 完整真0/0样本 | Windows From → Through（原整数） | Δ100ns / Windows秒 | monotonic秒（原精度） |
| --- | --- | --- | --- | --- |
| fill | 148 | 134398148724247997 → 134398148804615781 | 80367784 / 8.0367784 | 8.036779200001547 |
| full-off | 149 | 134398158526440872 → 134398158606464831 | 80023959 / 8.0023959 | 8.002396799998678 |

**full-off完整run未accept**：[原false终态](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/next-resume-hls-full-off-v1/result.json#L681198-L681208>) passed=false/driverexit1/error=WINDOW_GUARD_FAILURE、monitorErrors=[RAW_IMAGE_PATH_QUERY_FAILED]，虽主app自然exit0/forcedfalse和完整真实Job零窗口已证，也不改为整体通过。[冻结部分media proof](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/hls-owner-api-off-media-proof-v1.json>) fullRunAccepted=false及原monitor错误字段保持；后续appDrain不能反证error同期已terminal，原monitor exit_codeNone→QFPI取样间隙仍待独立只读复核/新同步证明。此问题不抹掉实际媒体/metadata事实，也不以其代替完整窗口监视资格。

root正在同新MH的独立inputSave profile操作，尚无实际输入/Save/新PID持久回读through回执；不提前填成功。全17/ordinary focus-taskbar、其它缓存边界及完整GUI资格仍待，旧失败与各scope原件不改。本代理只读分段appDrain和partial proof，未运行或改代码/原件。

## Current strict-driver actual follow-up

新同包MH2922A5…A3CCBB已由root以严格driver6完成 [HLS全API/media离线](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/strict-v6-hls-api-off-proof-v1.json>) 与 [generic Range全API/media离线](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/strict-v6-range-api-off-proof-v1.json>) 新PID重开；同各自原profile不reseed，实际/b cache_only与烧录图形帧推进、原Ask/Quit、严格same-held终态及150完整Job零样本双钟≥8秒成立，原driver/app exit0，无forced/monitor错误。各源站API5/4请求均0载荷、media0/0。Root亲眼HLS7.333/176→117.667/2824，Range7.292/175→119.958/2879，不以首帧宽度代替解码。

Range identity-fill 首次known best0 One到真实/b、native cache_only196ms并原writer录order1；后来原自动连播Two经/s回源录order2，图像One79.250/1902→Two43.333/1040不能当同集两时点。第二PID全离线由真实descriptor order2选择Two并native cache_only125ms，未手种sidecar。Range媒体本体MPEGTS，.mp4只是URI分类别名；不外推真实MP4、完整RFC suffix ranges或其它未跑管理矩阵。

[主窗口观测同批决定](<../testing/2026-11-22-main-window-terminal-guard.md>) 保留旧driver5失败原件，新terminal来源signaled_before_callback非自然QFPI故障覆盖；真实参数故障控制独立验证。全部17、native输入Save、缺块/FIFO/损坏/clear仍按各自证据待验。

## Relations

### 2026-11-24 显式历史选集的拒收边界

Release 8 的受控全断网历史入口仍为失败原件。历史卡现传递实际点选的 episodeId，metadata lookup 只接受该集唯一 descriptor；未指定剧集的作品入口保留多线路歧义拒绝及最靠后集序策略。该选择仅提供身份，不宣称媒体块命中。

网络后备同样必须确认显式选择：详情返回零个或多个同 ID 剧集时停留原页并提示原因；请求失败也停止自动播放。没有按集进度时仍允许尝试网络确认唯一剧集。作品级入口的原后备行为保留。原因是 MediaPage 默认启动及后续剧集回填会在缺失选择时落入首集，不能用携带 episodeId 的默认路由冒充拒收。

外置 `advance-20261123/takeover-selected-fallback-red-v1.log` 在修复前通过真实历史卡 → Home → Shell 进入 MediaPage，于“不应出现播放器”断言失败；`takeover-selected-fallback-green-v1.log` 实际38项通过，覆盖缺失、重复、断网无 descriptor 的可见错误及既有精确元组/取消回归。FFI、纹理和 native open 边界受控，只算宿主组件；合批构建、真实重启缺网解码及非 compact/Follow 历史入口仍待验收。

- [缓存 FIFO](<../feature/2026-11-21-persistent-playback-cache-fifo.md>)：同一媒体缓存决定的入口后继，不替代native唯一SHA/epoch。
- [精确语义资格](<../testing/2026-11-22-owned-semantic-target-qualification.md>)：独立输入/探针决定；其4096字getter未Save旧证据不移植为新输入保存通过。
