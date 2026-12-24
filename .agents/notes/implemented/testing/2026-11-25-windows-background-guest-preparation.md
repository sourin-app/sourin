# Agent Note: 锁屏期间的完整 Windows 外壳隔离环境

Status: implemented

Relations: 延伸[Windows合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)及[备份预览和WebDAV提示修复](../bug-fix/2026-11-24-backup-preview-and-webdav-test-toast.md)的05/18隔离验收安排，保留已有产品实现和有限通过证据，不取代它们。候选包仍遵循[Windows运行包清单](../bug-fix/2026-11-08-windows-package-runtime-inventory.md)。

## Problem

合并计划 05 的系统文件选择器和 18 的任务栏、托盘需要完整 Windows 外壳。宿主独立 desktop 仍使用个人 Shell 资料，不能证明文件选择取消没有写个人 MRU。用户已明确要求休息期间自行推进，不再请求解锁；宿主输入、焦点、桌面切换和个人资料测试性写入仍禁止。

## Decision

使用便携 QEMU 11.1.0 的 TCG 软件模拟及 Microsoft 官方 Windows 10 Enterprise LTSC 2021 Evaluation x64 镜像。安装器没有在宿主执行；没有启用 Hyper-V、安装驱动、修改宿主防火墙或安全设置。后台 VM 使用 4 GiB RAM、两个虚拟 CPU、任务目录下新建的 64 GiB QCOW2 系统盘，两张只读任务介质，不附加物理磁盘或个人目录。

通过 Autounattend 创建专用本地测试账号并安装系统。账号使用本次生成的测试密码，不复用个人凭据。任务介质仅包含 v27 候选包、Python 官方嵌入运行时、安装说明和测试控制脚本。凭据命名空间固定为 `sourin-feedback17-smoke-w24-full-guest-v1`，在核心加载前设置；应用 APPDATA、LOCALAPPDATA、临时目录与日志均指向 guest 的 `C:/SourinAcceptance/profile-v1` 或结果目录。

宿主仅有 loopback QMP 与 loopback 测试回执服务。QMP screendump 读取 guest 画面，不选择宿主窗口；测试回执服务不提供任意文件，不执行任意终端命令，目前只支持 guest 状态读取和启动已核对的候选应用。启动应用前仍核对核心与 AOT 摘要。

## Alternatives considered

宿主新建独立 desktop 不能隔离 Shell MRU；直接打开系统选择器不满足个人资料约束。启用宿主 Hyper-V 或修改安全设置会扩大环境变更。TCG 较慢，但可以在宿主锁屏期间继续安装与测试准备。

## Verification

下载最终结果已读回，ISO 长度 4,898,582,528 字节且本地 SHA256 为 `E4AB2E3535BE5748252A8D5D57539A6E59BE8D6726345EE10E7AFD2CB89FEFB5`。这是本次下载的完整性摘要，尚无官方发布 SHA256 对照。QEMU 安装包 SHA512 与官方 sidecar 相符；7-Zip MSI 的官方 GitHub release asset digest 已核对。两者仅解包，没有执行安装器。

Python 3.11.9 x64 嵌入 ZIP 来自 python.org HTTPS，ZIP 完整性已检查，本地 SHA256 为 `009D6BF7E3B2DDCA3D784FA09F90FE54336D5B60F0E0F305C37F400BF83CFD3B`；没有声称其摘要已与官方发布值对照。三个准备/控制脚本完成语法检查。

v27 候选 ZIP 原摘要 `22E0B9D8A23B7F86B5056C89CF886D5164F986EE6EC96266EC7E6784867C69EC` 已再次核对，原包未改写。静态 PE 导入核查发现候选应用及多个插件依赖包外 VC++ 运行时；候选 `zlib.dll` 依赖 Debug CRT，但尚未发现主启动导入它。该事实只作为新系统启动待查线索，尚不认定实际启动失败或补依赖已通过。

VM 与 loopback 回执服务已实际启动，QMP 连续读取为 running；guest 屏幕由黑色引导阶段转到 “Setup is starting”，随后进入安装页，复制文件完成并显示准备文件0%。guest网卡临时断开以完成离线安装，宿主网络设置未改，尚不能据此认定前一阶段的等待由网络造成。安装尚未完成、专用账号登录回执尚未到达，未执行产品页面验收。第一次 PPM 直接预览不受工具支持的失败保留，后继将原像素无损编码为 PNG 后查看；没有重复下载或重启 VM。

运行原件位于 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/windows-full-session-isolation-v1/guest-v1/`，包括 preparation/start/media-v2 回执、原 PPM、PNG、QMP 状态及磁盘读取证据。静态依赖结果位于同级 `windows-runtime-dependencies-v40.json`。

安装已继续完成文件复制、组件和设备准备。首次启动的原 `guest-install-034.png` 显示“Why did my PC restart?”，系统安装失败证据保留，未当作产品启动失败。只对已观察到的guest安装页操作Next；原立即点击批次只获得焦点，后继在原已聚焦按钮上Enter，实际画面转到Just a moment，再到 `guest-install-042.png` 的“We're getting everything ready for you”。宿主鼠标、键盘、焦点、锁屏和桌面仍未操作；没有自动认证操作、修改安全设置或重启VM。最新relay PID为32432，介质为task-media-v5，旧早期回执和guest-ready缺口保留。

## Consequences

继续等待并核对安装与专用账号 ready 回执，然后验证原 v27 普通冷启动、备份选择器和任务栏/托盘。guest Windows 10 的外壳结果单独注明环境；软件 VM 性能不能替代 07 的同机旧新 5 冷/20 热对比。

本次只新增验收环境和记录，没有修改产品源码、重建 AOT、push、发布或派子代理。已完成的 JS 全文及排序链不重复。完整 18 项、最终匹配源码包与真实数据普通启动仍未完成。
