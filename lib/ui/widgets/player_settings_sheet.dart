// ═══════════════════════════════════════════════════════════════════════
//  播放设置面板 —— 字幕 / 音轨 / 连播策略
// ═══════════════════════════════════════════════════════════════════════
//
// # 这个面板存在的理由
//
// 用户目标里逐条列了播放器能力，其中**字幕（内嵌 + 外挂 + ASS 样式）**、
// **音轨切换** 这两项在原版 `PlayerView.vue` 里**根本没有 UI 入口** ——
// 原版把这些交给了 ArtPlayer 的 `setting: true` 内置面板：
// ```ts
// // PlayerView.vue:3429-3450
// art = new Artplayer({
//   setting: true,        // ★ 内置设置面板（清晰度/倍速/比例/镜像都在里面）
//   playbackRate: true,
//   aspectRatio: true,
//   ...
// });
// ```
// 而 ArtPlayer 的内置面板**只有播放速度 / 画面比例 / 镜像 / 清晰度**，
// 没有字幕轨、没有音轨、没有字幕样式（翻过 ArtPlayer 的 setting 定义）。
// 也就是说：**原版本身就没有这三项能力**。
//
// 我们是 libmpv 后端，mpv 原生就支持这些（`sid` / `aid` / `sub-add` /
// `sub-*` 样式属性），只是缺一个入口。所以这里补的是
// 「**mpv 有能力、但原版没有**」的部分 —— 这是**能力补齐**，不是照抄。
//
// # ⚠️ 必须如实标注的交互差异
//
// ```text
// ① 面板形态   原版 ArtPlayer 是"齿轮 → 弹出列表"；这里是全屏 scrim + 居中卡片
//              （与播放页已有的「快捷键提示」「线路」面板同一套视觉语言）
// ② 新增入口   底部控制条上的「设置」按钮 —— 原版没有这个按钮
// ③ 新增能力   字幕轨切换 / 外挂字幕 / 字幕样式 / 音轨切换
// ```
// ①② 是**必须的**：没有入口就点不到面板。③ 是本次任务要求补齐的能力。
//
// # 为什么"连播策略"也放进来
//
// 原版把连播策略做成了 ArtPlayer 的自定义 settings 项
// （`PlayerView.vue:3475-3514` 的 `settings: [...]`）：
// ```text
// 播放完            → endAction（自动连播 / 单集循环 / 播完停止）
// 连播前倒计时       → countdownBeforeNext
// 自动跳过片头       → autoSkip
// ```
// 面板保留已接入播放行为的策略，语义、默认值、可选项与原版一致。
//
// # 样式项的默认值：**不写死，从 mpv 读**
//
// 面板不硬编码 mpv 的默认值（`sub-font-size` 的默认值在不同 mpv 版本
// 之间变过，写死就等于**悄悄改了用户的观感**）。
// 宿主机在打开面板前用 `getProperty` 把当前值读出来传进来
// （`mpvStyle`），面板只负责显示与修改。
//
// # ⚠️ 禁止 `package:flutter/material.dart`
//
// Flutter 3.47 把 Material 拆成了独立包 `material_ui`。混用会让
// `Theme.of` 拿到 `ThemeData.fallback()`（亮色），项目踩过 ——
// 见 `test/material_split_test.dart`。统一 `material_ui`。

import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_miuix/miuix.dart' as miuix;

import 'miuix_controls.dart' as ui;

import '../../core/app_log.dart';
import '../../core/clip_download.dart';
import '../../core/device.dart';
import '../../core/download_dir.dart';
import '../../core/sourin_api.dart';
import '../settings/export_dir.dart';
import '../tokens.dart';
import 'app_dialog_section.dart';
import '../../design/icons/app_icons.dart';

/// 一条可选轨道（字幕或音轨）
///
/// # 为什么不直接用 media_kit 的 `SubtitleTrack` / `AudioTrack`
///
/// 面板是**纯 UI**：它只需要"一个 id + 一行给人看的文字"。
/// 传 media_kit 的类型进来会：
/// ```text
/// ① 把面板和播放后端绑死（将来换后端要改 UI）
/// ② 让面板**没法单测**（构造 media_kit 的轨对象要拉起原生库）
/// ```
/// 所以宿主做一次转换（`PlayerTrackOption.fromMediaKit` 那种活由宿主干）。
class PlayerTrackOption {
  const PlayerTrackOption({required this.id, required this.label, this.hint});

  /// mpv 的轨 id（`"auto"` / `"no"` / `"1"` / `"2"` …）
  final String id;

  /// 主标签（轨标题，没有就用「轨道 N」）
  final String label;

  /// 副标签（语言 / 编码），可为空
  final String? hint;
}

/// 播放完一集之后干什么
///
/// **照抄原版 `stores/player.ts` 的 `PlayEndAction`**（三个选项、默认自动连播）。
enum PlayEndAction {
  /// 有下一集就接着播（原版默认）
  autoNext('autoNext', '自动连播', '播完自动播放下一集'),

  /// 单集循环
  singleLoop('singleLoop', '单集循环', '播完重播本集'),

  /// 播完停在最后一帧
  stop('stop', '播完停止', '播完停在最后一帧');

  const PlayEndAction(this.wire, this.label, this.hint);

  /// 与原版 localStorage 里的字符串一致（将来若要读写原版数据可直接用）
  final String wire;
  final String label;
  final String hint;
}

/// 切到**另一集**时怎么起播（本仓新增，不是照抄原版 —— 原版没有这一项）
///
/// # 为什么需要它（Owner 原话）
///
/// > 如果第3集我看过了,时间是22分钟,我看到20分钟,然后我又从第2集看,正好第二集结束
/// > 自动切换到下一集,那么第三集应该从头播放 **或者** 有个提示从头播放
/// > (这个可以做成一个选项,默认是从头播放,然后可选 提示 从头播放)
///
/// ⇒ Owner 已确认形态：「弹个小浮层」，即**非阻断**的小卡片，
///   两个动作「继续观看」/「从头播放」，**不操作 ⇒ 默认从头播放**。
///
/// # 为什么是**字符串枚举**而不是布尔开关（取值/缺省的裁决）
///
/// ```text
/// ① 与既有 `PlayEndAction`（同为字符串枚举 + wire 白名单校验）**同一形态**，
///    面板 `_playbackSection` 里那一组全是"两/三选一"的胶囊，不是开关。
/// ② ★ 缺省必须是 **fromStart**：老用户升级后**行为一个字都不变**
///    （切集从头播，与 `_gotoEpisode` 里写死的语义逐字一致）。
///    用一个**未知/缺省都落到 fromStart** 的 `firstWhere(orElse:)` 达成 ——
///    偏好文件被写坏、缺键、或者本来就是老版本写的，结果都是 fromStart。
///    ⚠️ 故意**不用** `UiPrefs.get(...) != '0'` 那种布尔写法：那会让"缺键"
///    与"显式设成 prompt" 无法区分，且将来加第三档要改判据。
/// ```
enum PlayEpisodeStartAction {
  /// 切到看过的集也**从头播**（默认 —— 与改前行为逐字一致）
  fromStart('fromStart', '从头播放', '切到看过的集也从第 0 秒开始'),

  /// 切到看过的集时**弹一个小浮层**问「继续观看 / 从头播放」
  prompt('prompt', '提示', '切到看过的集时弹浮层，可选继续观看或从头播放');

  const PlayEpisodeStartAction(this.wire, this.label, this.hint);

  final String wire;
  final String label;
  final String hint;

  /// 反查（白名单校验）—— 非法/缺省一律回落到 [fromStart]
  static PlayEpisodeStartAction fromWire(String? wire) =>
      values.firstWhere((a) => a.wire == wire, orElse: () => fromStart);
}

/// ★★★ task-22 P2-9：解码模式（用户原话：「解码模式 Auto/HW+/HW/SW」）
///
/// # 四个档位与 mpv 的 `--hwdec` 取值一一对应
///
/// ```text
/// Auto  → auto-safe  硬解优先，失败**安全回落**软解（改前就是这个值）
/// HW+   → auto       系统硬解，**不回写**系统内存（最省带宽，部分设备上不可用）
/// HW    → auto-copy  系统硬解，**回写**系统内存（兼容性最好的一档硬解）
/// SW    → no         纯软解（大量耗 CPU，但能解硬件解码器不支持的编码）
/// ```
///
/// 档位表来自 `.probe/research/yamby-可整合清单.md:115-120`（抄录 yamby wiki
/// 的「mpv 解码模式」一节）+ `:410` 第 9 条（P2-9）。
///
/// # 为什么 `wire` 直接就是 mpv 的取值
///
/// 面板只负责「把用户点的档位翻译成 mpv 的字符串」，落点是宿主的
/// `NativePlayer.setProperty('hwdec', …)`。`wire` 就是那个字符串 ⇒ 面板与
/// 宿主之间不需要第二张映射表（少一张表 = 少一处会漂的地方）。
///
/// ⚠️ **面板不许碰 mpv**（本文件文件头那条禁令）：这里只定义常量与档位，
///    真正的 `setProperty` 在 `player_page.dart`。
enum HwdecMode {
  /// 默认档 —— 与改前的行为**逐字一致**（`auto-safe`）
  auto('auto-safe', 'Auto', '硬解优先，失败自动回落软解'),

  /// 系统硬解（不回写系统内存）
  hwPlus('auto', 'HW+', '系统硬解；部分设备上不可用'),

  /// 系统硬解（回写到系统内存）
  hwCopy('auto-copy', 'HW', '系统硬解，回写到系统内存'),

  /// 纯软解
  sw('no', 'SW', '软解，大量消耗 CPU，兼容性最好');

  const HwdecMode(this.wire, this.label, this.hint);

  /// 直接就是 mpv `--hwdec` 的取值（见类文档）
  final String wire;
  final String label;
  final String hint;

  /// 从偏好里存的 `wire` 反解回档位（**白名单校验**）
  ///
  /// 与 `PlayEndAction` 的读法同构：`UiPrefs` 里的值可能被旧版本写坏，
  /// 非法值一律回落到 [auto]（**不抛异常** —— 一个坏偏好不该让播放页起不来）。
  static HwdecMode fromWire(String? wire) => HwdecMode.values.firstWhere(
    (m) => m.wire == wire,
    orElse: () => HwdecMode.auto,
  );
}

/// 面板里的倍速档位
///
/// ★ 与底栏那个 `PopupMenuButton<double>`（`player_page.dart:10142-10148`）的 7 档
///   **逐字一致** —— 两个入口看到的必须是同一组值。
/// ★ 7 档全部落在宿主 `_rateBy` 的 clamp 区间 `0.25–4.0` 内（`player_page.dart:5943`），
///   也全部满足 `_lastRate` 的恢复校验（`player_page.dart:1663`）⇒ 不引入非法值。
/// ★ 7 档全是 0.25 的整数倍 ⇒ 面板选完再按 `,` / `.`（`_rateBy(±0.25)`）不会卡在档位之间。
const _rateOptions = <double>[0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0];

/// 倍速档位的显示文本：`1x` / `0.5x` / `1.25x` …
///
/// 与底栏 `Text('${rate}x')`（`player_page.dart:10155`）同一套写法：
/// 整数档不带小数点，非整数档保留原始小数。
String _rateLabel(double v) =>
    v == v.roundToDouble() ? '${v.toInt()}x' : '${v}x';

/// 字幕样式覆盖模式 —— **直接映射 mpv `--sub-ass-override`**
///
/// # 为什么必须有这一项（否则"调了没反应"）
///
/// mpv 手册（`--sub-font` 那一条）原文：
/// > The `--sub-font` option (and many other style related `--sub-` options)
/// > are ignored when ASS-subtitles are rendered, unless `--sub-ass=no` is
/// > specified.
///
/// 也就是说：**ASS 字幕默认不吃 `sub-font` / `sub-color` 这些样式项**。
/// 用户拖动字号却发现画面没变，不是 bug 而是 mpv 的既定行为。
/// 所以把 `sub-ass-override` 做成一个显式选项，并把三个档位的
/// 后果写在界面上（不给说明的话用户只会以为功能坏了）。
///
/// 档位语义来自 mpv 手册 `--sub-ass-override=<no|yes|scale|force|strip>`：
/// ```text
/// no    Render subtitles as specified by the subtitle scripts, without overrides.
/// yes   Apply all the --sub-ass-* style override options.
/// force Like yes, but also force all --sub-* options. Can break rendering easily.
/// ```
/// `scale` 与 `yes` 同义（额外套用 `sub-scale`）—— 我们不用 `sub-scale`
/// （手册明确警告它会破坏 ASS 渲染），所以不暴露这一档。
/// `strip` 会**剥掉全部 ASS 标签**（等于关掉 ASS），与"ASS 样式"目标相反，不暴露。
enum SubtitleOverride {
  /// `no` —— 完全按字幕脚本渲染（ASS 原样）★ 默认
  assOnly('no', 'ASS 原样', '按字幕自带样式渲染（改下面几项对 ASS 无效）'),

  /// `yes` —— 允许下面的样式项覆盖
  allowStyle('yes', '允许覆盖样式', '下面的字号/字体/颜色会对 ASS 生效'),

  /// `force` —— 连定位一起强行覆盖
  force('force', '强制覆盖', '连 ASS 的定位也覆盖 —— 可能错位');

  const SubtitleOverride(this.wire, this.label, this.hint);

  final String wire;
  final String label;
  final String hint;

  /// 从 mpv 读回来的字符串还原（读到 `scale`/`strip` 时归到最接近的档）
  static SubtitleOverride fromWire(String? s) {
    switch ((s ?? '').trim().toLowerCase()) {
      case 'yes':
      case 'scale':
        return SubtitleOverride.allowStyle;
      case 'force':
        return SubtitleOverride.force;
      default:
        return SubtitleOverride.assOnly;
    }
  }
}

/// 字幕颜色预设
///
/// mpv 的颜色是 `r/g/b`（各分量 0.0–1.0，见手册 `--sub-color`）。
/// 给预设而不是让用户填三个小数：那串东西没法手输。
class SubtitleColorPreset {
  const SubtitleColorPreset(this.label, this.r, this.g, this.b);

  final String label;
  final double r;
  final double g;
  final double b;

  /// mpv 要的 `r/g/b` 形式
  String get wire => '${_f(r)}/${_f(g)}/${_f(b)}';

  /// 面板上的色块
  Color get swatch => Color.fromARGB(
    255,
    (r * 255).round(),
    (g * 255).round(),
    (b * 255).round(),
  );

  static String _f(double v) => v.toStringAsFixed(2);

  /// 与 mpv 读回来的值比较（容差 0.02 —— 避免浮点字符串比对失败）
  bool matches(String? wire) {
    if (wire == null) return false;
    final parts = wire.split('/');
    if (parts.length < 3) return false;
    final vals = parts.take(3).map((s) => double.tryParse(s.trim())).toList();
    if (vals.any((v) => v == null)) return false;
    return (vals[0]! - r).abs() < 0.02 &&
        (vals[1]! - g).abs() < 0.02 &&
        (vals[2]! - b).abs() < 0.02;
  }
}

/// 字幕文字色预设（mpv `--sub-color`）
const kSubtitleTextColors = <SubtitleColorPreset>[
  SubtitleColorPreset('白', 1, 1, 1),
  SubtitleColorPreset('黄', 1, 1, 0),
  SubtitleColorPreset('青', 0, 1, 1),
  SubtitleColorPreset('绿', 0, 1, 0),
  SubtitleColorPreset('浅灰', 0.8, 0.8, 0.8),
];

/// 字幕边框色预设（mpv `--sub-border-color`，别名 `sub-outline-color`）
const kSubtitleBorderColors = <SubtitleColorPreset>[
  SubtitleColorPreset('黑', 0, 0, 0),
  SubtitleColorPreset('深灰', 0.2, 0.2, 0.2),
  SubtitleColorPreset('深蓝', 0, 0, 0.35),
  SubtitleColorPreset('白', 1, 1, 1),
];

/// 常用字体候选
///
/// # 为什么是这几个
///
/// ```text
/// ① 中文字幕必须能落到一个**真实存在**的中文字体上 ——
///    落到西文字体上会显示成方块（fontconfig 找不到字形）
/// ② 这几个是 Windows / Android 两边都**大概率预装**的
///    （Windows: 微软雅黑/黑体/宋体；Android: Noto Sans CJK）
/// ③ 用户仍可自己输入 —— 系统里有的字体都能填
/// ```
/// ⚠️ 不 bundle 字体：最小的中文字体也要 3.4 MB，且 Windows 自带字体
///    是**微软专有**、不能随应用分发（见 `player_page.dart` 的字体注释）。
const kSubtitleFontChoices = <String>[
  'sans-serif',
  'Microsoft YaHei',
  'SimHei',
  'SimSun',
  'Noto Sans CJK SC',
  'Arial',
];

/// 播放设置面板
///
/// # 自包含的程度
///
/// 面板**不持有任何播放状态** —— 它只：
/// ```text
/// ① 把宿主传进来的当前值画出来
/// ② 用户改动时回调宿主（由宿主落到 mpv / 偏好存储）
/// ```
/// 这样面板可以脱离播放器单测（见 `test/player_capability_test.dart`）。
/// 唯一的例外是「加载外挂字幕…」—— 那里要弹系统文件框，
/// 是纯 UI 动作，所以在面板里做，选完把**路径**回给宿主。
class PlayerSettingsSheet extends StatefulWidget {
  const PlayerSettingsSheet({
    super.key,
    required this.isLive,
    required this.subtitleTracks,
    required this.audioTracks,
    required this.currentSubtitleId,
    required this.currentAudioId,
    required this.externalSubtitleName,
    required this.mpvStyle,
    required this.endAction,
    required this.countdownBeforeNext,
    required this.autoSkip,
    required this.rate,
    required this.onSetRate,
    required this.isPlaying,
    required this.clipDownloading,
    required this.clipDownloaded,
    required this.clipDownloadError,
    required this.onSetConcurrency,
    required this.onDownloadClip,
    required this.onOpenClipDir,
    required this.onPickSubtitle,
    required this.onPickAudio,
    required this.onLoadSubtitleFile,
    required this.onRemoveExternalSubtitle,
    required this.onSetMpvProperty,
    required this.onSetEndAction,
    required this.onSetCountdown,
    required this.onSetAutoSkip,
    required this.onClose,
    /*
     * ★★★ task-22：以下四项**全部可选**（带默认值）。
     *
     * 为什么不设成 required：三个测试夹具
     * （`test/player_capability_test.dart:130-178 _sheet({...})`、
     *   `test/t62_player_rate_test.dart:140-221 _sheet({...})`、
     *   `test/t68_android_adapt_test.dart:180-229 makeSheet()`）
     * 都按具名参数逐个传值 —— 设成 required 就要同步改三个测试文件
     * （那是**改测试**，不是加功能）。带默认值之后三处夹具一行都不用动。
     */
    this.hwdecMode = HwdecMode.auto,
    this.onSetHwdecMode,
    this.videoZoom,
    this.onSetVideoZoom,
    /*
     * ★★★ task-31 ⑤：在线字幕搜索入口，**可选**。
     *
     * 传 null ⇒ 按钮不画（面板仍可被别处复用而不带上 assrt）。
     * 与上面四项同理：带默认值 ⇒ 四个测试夹具（player_capability /
     * t62 / t68 / t78）一行都不用改。
     */
    this.onOpenSubtitleSearch,
    /*
     * ★★★ fix/rewatch-prompt：切集起播策略（本仓新增，**可选**）。
     *
     * 与上面四项（hwdecMode / videoZoom / onOpenSubtitleSearch）同一纪律：
     * 带默认值 ⇒ 四个测试夹具（player_capability / t62 / t68 / t78）
     * **一行都不用改**。默认 = `fromStart`（= 改前写死的行为），
     * 所以所有没显式传参的构造点行为**逐字不变**。
     */
    this.episodeStartAction = PlayEpisodeStartAction.fromStart,
    this.onSetEpisodeStartAction,
    /*
     * ★ T7：记忆式片头开关，**可选**（同一纪律：带默认值 ⇒ 三个测试夹具
     *   player_capability / t62 / t68 一行都不用改）。
     * 回调为 null ⇒ 整行不画（与 onOpenSubtitleSearch 同款）。
     */
    this.skipMemoryEnabled = false,
    this.onSetSkipMemory,
  });

  /// 直播 —— 隐藏"连播"整段（直播没有"播完"这回事）
  final bool isLive;

  /// 可选字幕轨（宿主已过滤/补全，含 `auto` / `no`）
  final List<PlayerTrackOption> subtitleTracks;

  /// 可选音轨
  final List<PlayerTrackOption> audioTracks;

  /// 当前字幕轨 id（`"auto"` / `"no"` / `"1"` …）
  final String currentSubtitleId;

  /// 当前音轨 id
  final String currentAudioId;

  /// 已加载的外挂字幕文件名（null = 没有）
  final String? externalSubtitleName;

  /// 从 mpv **读回来**的当前样式值（键是 mpv 属性名）
  ///
  /// 认识的键：
  /// ```text
  /// sub-ass-override   no|yes|scale|force|strip
  /// sub-font-size      int（720p 高度下的缩放像素）
  /// sub-font           字体名
  /// sub-color          r/g/b
  /// sub-border-size    double（别名 sub-outline-size）
  /// sub-border-color   r/g/b（别名 sub-outline-color）
  /// sub-back-color     r/g/b/a（别名 sub-shadow-color）
  /// sub-margin-y       int（距底部）
  /// ```
  /// 缺键时那一项显示"读不到"并**禁用**（而不是假装是默认值）。
  final Map<String, String> mpvStyle;

  final PlayEndAction endAction;
  final bool countdownBeforeNext;
  final bool autoSkip;

  /// ★ task-21 P1-8：当前播放倍速
  ///
  /// 真源是宿主的 `_player.stream.rate` 广播（`player_page.dart:2159-2163`）——
  /// 面板**不持有**倍速状态，只把宿主传进来的值画成高亮。
  /// 用户点某一档 → 回调 `onSetRate` → 宿主 `_player.setRate` →
  /// 那条广播回填 `_rate` 并写 `lastSpeed` ⇒ 面板重画。
  final double rate;

  /// 当前是否正在播放 —— 只用来决定「下载本集到缓存」按钮能不能点。
  ///
  /// ★ 下载必须**正在播放**才有意义：media_kit 只在 open() 之后才
  ///   真正拿到 _current 那条流的地址与 headers；没起播时下载按钮
  ///   点了也只能报错。
  final bool isPlaying;

  /// 正在下载（宿主传进来，面板自己不改）
  final bool clipDownloading;

  /// 本次会话里至少成功下载过一次
  final bool clipDownloaded;

  /// 上一次下载失败的原因（null = 没有失败过）
  final String? clipDownloadError;

  /// ★ task-18 ③：改并发上限。
  ///
  /// 面板**不自己存**这个值 —— 真正的状态在 ClipDownloader（进程级单例），
  /// 面板只是把当前值画出来。所以这里传的是「用户选了第几档」，
  /// 由宿主落到 ClipDownloader.setConcurrency。
  final ValueChanged<int> onSetConcurrency;

  /// 下载**本集**（宿主拿当前流的 url + headers 去真下载）——
  /// 注意下的是整集视频，不是某个片段（Owner 第 5 条）。
  final VoidCallback onDownloadClip;

  /// 在系统文件管理器里打开片段缓存目录
  final VoidCallback onOpenClipDir;

  /// 选字幕轨（`"no"` = 关闭字幕）
  final ValueChanged<String> onPickSubtitle;

  /// 选音轨
  final ValueChanged<String> onPickAudio;

  /// 加载外挂字幕文件（面板已经弹完文件框，这里给**路径**）
  final ValueChanged<String> onLoadSubtitleFile;

  /// 移除已加载的外挂字幕
  final VoidCallback onRemoveExternalSubtitle;

  /// 改一个 mpv 属性（字幕样式项都走这里）
  final void Function(String property, String value) onSetMpvProperty;

  final ValueChanged<PlayEndAction> onSetEndAction;

  /// 改播放倍速
  ///
  /// 宿主落到 `_player.setRate`（与底栏 `onRate` 同一个落点）。
  /// 面板**不写** `lastSpeed` 偏好：`player_page.dart:2163` 的 `stream.rate`
  /// 监听已经无条件写了一次，再写就是两个真相。
  final ValueChanged<double> onSetRate;
  final ValueChanged<bool> onSetCountdown;
  final ValueChanged<bool> onSetAutoSkip;

  /// ★ T7：「记忆式片头」总开关（缺省 false = 关 —— UX 底线①：不开记忆就不跳）
  final bool skipMemoryEnabled;

  /// ★ T7：开关回调。null = 宿主没接 ⇒ 整行不画（与 onOpenSubtitleSearch 同纪律）
  final ValueChanged<bool>? onSetSkipMemory;

  final VoidCallback onClose;

  /// ★★★ task-22 P2-9：当前解码模式（宿主从 `dsh.playprefs.hwdecMode` 恢复）
  final HwdecMode hwdecMode;

  /// 换解码模式
  ///
  /// 宿主落到 `_applyHwdecToMpv()`（`player_page.dart`）—— 面板**不碰**
  /// `NativePlayer`，也不写偏好（与 [onSetRate] 同款单向数据流）。
  final ValueChanged<HwdecMode>? onSetHwdecMode;

  /// ★★★ task-22 P1-11：当前画面缩放（**百分比**，100 = 原始比例）
  ///
  /// ⚠️ 可空、且**没有默认值** —— 与 ASS 字号滑块同一条规矩：
  ///    mpv 的 `video-zoom` 读不到时显示「读不到」并**禁用**，
  ///    而不是假装有个 100%（假装 = 一打开面板就改了用户观感）。
  final double? videoZoom;

  /// 改画面缩放（百分比）。宿主把它换算成 mpv 的 `video-zoom`（log2）
  final ValueChanged<double>? onSetVideoZoom;

  /// ★★★ task-31 ⑤：打开「在线搜索字幕」（assrt.net）面板
  ///
  /// 传 null ⇒ 按钮**不画**。面板本身不知道有 assrt 这回事，
  /// 也不知道搜索面板会怎么挂载 —— 单向数据流同上。
  final VoidCallback? onOpenSubtitleSearch;

  /// ★★★ fix/rewatch-prompt：切到**另一集**时怎么起播（宿主从
  /// `dsh.playprefs.episodeStartAction` 恢复；缺省 = [PlayEpisodeStartAction.fromStart]）
  ///
  /// 面板只把它画成**两选一**的胶囊（不是开关），值由宿主传进来 ——
  /// 与 `endAction` 同款单向数据流。真正的行为落在
  /// `PlayerPage._gotoEpisode` 里（`fromStart` 分支与改前逐字一致）。
  final PlayEpisodeStartAction episodeStartAction;

  /// 改「切集起播策略」。传 null ⇒ 这一档点不动（与 [onSetHwdecMode] 同款）
  final ValueChanged<PlayEpisodeStartAction>? onSetEpisodeStartAction;

  @override
  State<PlayerSettingsSheet> createState() => _PlayerSettingsSheetState();
}

class _PlayerSettingsSheetState extends State<PlayerSettingsSheet> {
  /// 本面板的**取色唯一入口** —— 全部走主题角色，不写死任何颜色。
  ///
  /// # ★★ task-14（2026-10-16）：为什么这个面板必须先改「底」再改「前景」
  ///
  /// 这个面板改前与 bili / danmaku 两个弹窗**不是同一类**：
  /// ```text
  /// bili_import_dialog      卡片底 = colorScheme.surface      （跟主题）
  /// danmaku_settings_dialog 卡片底 = AppDialogShell ⇒ surface  （跟主题）
  /// player_settings_sheet   卡片底 = Color(0xFF14161C)         （★ 写死）
  /// ```
  ///
  /// 底写死 ⇒ 前景也必须写死（Lead 2026-10-16 定的通则：
  /// 「底写死了 ⇒ 前景也得写死；只有底跟着主题走时，前景才该跟主题走」）。
  /// 若**只**把前景改成主题色，浅色主题下会反向回归：
  /// ```text
  /// 对写死深底 #14161C 的 WCAG 对比度（实测）：
  ///   现状（写死 white）                     18.08:1  ✓
  ///   onSurface 深色 #FAFAFA                 17.33:1  ✓ 同档
  ///   onSurface 浅色 #1E2028                  1.11:1  ✗✗ 隐形
  ///   outlineVariant 深色 #222222             1.14:1  ✗  分隔线同病
  /// ```
  ///
  /// ⇒ 顺序必须是：**① 先把底改成跟主题 ② 再把前景改成主题色**。
  ///   第 ① 步是视觉变更（深色下 #14161C → #171717，差 3/255 几乎看不出；
  ///   浅色下从「浅色整页里一块深黑卡片」变成浅色卡片 —— 那是修正），
  ///   已由 Lead 单独授权。
  ///
  /// 映射（旧 → 新）：
  /// ```text
  /// 底       Color(0xFF14161C)@0.98 → colorScheme.surfaceContainerHighest
  /// 描边     Colors.white24         → colorScheme.outlineVariant
  /// 正文     Colors.white           → colorScheme.onSurface
  /// 次要     Colors.white70/60/38   → colorScheme.onSurfaceVariant
  /// 弱化线   Colors.white24         → colorScheme.outlineVariant
  /// 未选中底 Colors.white10         → onSurface.withValues(alpha: 0.04)
  /// ```
  ///
  /// ⚠️ **保留写死色的两处**（理由见各自调用点）：
  /// `Colors.black.withValues(alpha: 0.72)`（遮罩，压在**视频画面**上 ⇒ 与主题解耦）、
  /// `Colors.lightBlueAccent`（选中/已连接信号色，跨主题语义色，不是主题色）。
  ColorScheme get _colors => Theme.of(context).colorScheme;

  /// 外挂字幕的加载状态（'' = 空闲）
  String _subLoading = '';

  /// 外挂字幕加载失败的原因（非空时显示）
  String? _subError;

  /// 日志导出/复制的结果提示（task-18 ⑤；空串 = 无）
  String _logTip = '';

  /// 日志导出进行中（防重复点）
  bool _logBusy = false;

  /// 读一个 mpv 样式值（读不到返回 null）
  String? _style(String key) {
    final v = widget.mpvStyle[key];
    if (v == null || v.trim().isEmpty) return null;
    return v.trim();
  }

  int? _styleInt(String key) => int.tryParse(_style(key) ?? '');

  double? _styleDouble(String key) => double.tryParse(_style(key) ?? '');

  /// 弹系统文件框选字幕
  ///
  /// # 为什么在面板里做（而不是回宿主做）
  ///
  /// 这是**纯 UI 动作**（弹框 → 拿路径），不涉及播放状态。
  /// 放在这里，宿主只需要一个 `onLoadSubtitleFile(path)`。
  ///
  /// ⚠️ 用 `file_selector`（**已经在 pubspec 里**，不是本次新加的依赖）。
  ///    原版用的是 Tauri 的 `plugin-dialog`；我们在 Flutter 侧的对应物
  ///    就是 `file_selector`（它带 Windows / Android 的原生实现）。
  Future<void> _pickSubtitleFile() async {
    setState(() {
      _subLoading = '选择文件…';
      _subError = null;
    });
    try {
      /*
       * 类型过滤：字幕常见后缀。
       *
       * ⚠️ 必须给 extensions —— 不给的话 Windows 上会列出所有文件，
       *    用户很容易点到一个视频文件，然后 mpv 静默加载失败。
       *
       * ⚠️ 也提供"全部文件"那一档：有些字幕后缀很冷门
       *    （`.ssa` / `.txt` / `.smi`），硬过滤会让用户**选不到自己的文件**。
       *    这是"宁可让用户选错"的选择 —— 选错有错误提示，选不到无解。
       */
      const groups = <XTypeGroup>[
        XTypeGroup(
          label: '字幕',
          extensions: <String>[
            'ass',
            'ssa',
            'srt',
            'vtt',
            'sub',
            'smi',
            'txt',
            'idx',
          ],
        ),
        XTypeGroup(label: '全部文件'),
      ];
      final f = await openFile(acceptedTypeGroups: groups);
      if (!mounted) return;
      if (f == null) {
        setState(() => _subLoading = '');
        return;
      }
      setState(() => _subLoading = '加载中…');
      widget.onLoadSubtitleFile(f.path);
      if (!mounted) return;
      setState(() => _subLoading = '');
    } catch (e) {
      if (!mounted) return;
      // 如实报错 —— 静默失败会让用户以为"点了没反应"
      setState(() {
        _subLoading = '';
        _subError = '选择文件失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Positioned.fill(
      child: GestureDetector(
        // 点背景关闭（与播放页其它面板一致）
        onTap: widget.onClose,
        child: ColoredBox(
          color: Colors.black.withValues(alpha: 0.72),
          child: Center(
            /*
             * ★★★ task-25 D：面板自己让开安全区（状态栏 / 手势条）
             *
             * # 症状（真机 1080x2400 @480dpi = 360x800dp）
             * 改前 `Positioned.fill` 的父盒是**视频盒**（360x202.67dp），
             * 卡片被夹在里面：标题压在状态栏下、正文只剩几十 dp，
             * 「片段下载」那一段**滚都滚不到**（`.probe/t24/pan3.txt`）。
             * 宿主（`player_page.dart`）已把这一层提升到
             * `OverlayPortal(rootOverlay)` ⇒ 这里拿到的约束是**整窗**，
             * 卡片这才真的居中在整页上。
             *
             * # 为什么安全区在**这里**让，而不是在宿主外面包一层 Padding
             * `Positioned.fill` 只被**最近的 Stack** 认；在它外面再套一层
             * `Positioned`/`Padding`，两个 ParentDataWidget 会争同一个
             * `StackParentData` —— 内层后应用，外层设的 top/bottom 会被
             * 覆盖成 0（`t57_sheet_scrim_geometry_test.dart:63` 记的是同一个坑）。
             *
             * ⚠️ 让位的是**卡片**，不是那层黑底：scrim 仍然铺满整窗，
             *    用户在状态栏那一条上点一下同样能关掉面板。
             * ⚠️ 桌面 / TV 上 `padding` 恒为 0 ⇒ **严格 no-op**，逐像素不变。
             */
            child: Padding(
              padding: EdgeInsets.only(
                top: MediaQuery.paddingOf(context).top,
                bottom: MediaQuery.paddingOf(context).bottom,
              ),
              child: GestureDetector(
                // 卡片内部的点击不能穿透到背景（否则点滑块也会关掉面板）
                onTap: () {},
                child: SizedBox(
                  width: 560,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 620),
                    // Keep the embedded overlay geometry; Miuix owns the
                    // visible surface and its inherited content color.
                    child: ClipRRect(
                      borderRadius: Radii.rLg,
                      child: miuix.MiuixCard(
                        cornerRadius: Radii.lg,
                        colors: miuix.MiuixCardColors(
                          color: _colors.surfaceContainerHighest,
                          contentColor: _colors.onSurface,
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _header(),
                            Flexible(
                              child: SingleChildScrollView(
                                clipBehavior: Clip.antiAlias,
                                padding: const EdgeInsets.fromLTRB(
                                  Sp.x6,
                                  0,
                                  Sp.x6,
                                  Sp.x4,
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    _subtitleSection(),
                                    const AppDialogSection.divider(),
                                    _audioSection(),
                                    const AppDialogSection.divider(),
                                    /*
                               * ★★★ task-21 P1-8 播放速度
                               *
                               * 位置 = **音轨之后、连播之前**。两个理由：
                               *   ① 它不属于「连播」，不该被 `isLive` 一起藏掉 ——
                               *      底栏的倍速菜单也没有 `isLive` 门控；
                               *   ② `test/player_capability_test.dart:1089` 会**不滚动**直接点
                               *      「关闭」那条字幕轨 —— 新段落必须排在 `_audioSection()`
                               *      之后，否则会把那一行挤出折叠线。
                               */
                                    _rateSection(),
                                    if (!widget.isLive) ...[
                                      const AppDialogSection.divider(),
                                      _playbackSection(),
                                      const AppDialogSection.divider(),
                                      _clipSection(),
                                    ],
                                    /*
                               * ★★★ task-22：画面（缩放 + 解码模式）。
                               *
                               * 位置 = **整段末尾**（连播/下载之后）。理由：
                               *   ① 与 `isLive` **无关**（直播也有画面），所以放在
                               *      那个 `if (!widget.isLive) ...[` 块的**外面**；
                               *   ② `test/t62_player_rate_test.dart:422-424` 钉的是
                               *      「音轨 < 倍速 < 连播」的相对顺序 ⇒ 插在连播块之后
                               *      不动那三条；
                               *   ③ `test/player_capability_test.dart:1089` 会**不滚动**
                               *      直接点「关闭」那条字幕轨 —— 新段落放末尾才不会
                               *      把它挤出折叠线。
                               */
                                    const AppDialogSection.divider(),
                                    _videoSection(),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _header() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(Sp.x6, Sp.x4, Sp.x3, Sp.x2),
      child: Row(
        children: [
          Text(
            '播放设置',
            style: TextStyle(
              color: _colors.onSurface,
              fontSize: FontSizes.lg,
              fontWeight: FontWeight.w600,
            ),
          ),
          const Spacer(),
          ui.IconButton(
            onPressed: widget.onClose,
            icon: Icon(AppIcons.close, color: _colors.onSurface),
            tooltip: '关闭',
          ),
        ],
      ),
    );
  }

  /*
   * ★ task-14（2026-10-16）：这里的 `_divider()` 与 `_sectionTitle()` 已删除。
   *
   * 两段实现与另外两个弹窗**逐字相同**，已抽成共享件：
   * ```text
   * _sectionTitle  player_settings_sheet.dart:806（改前）
   *                bili_import_dialog.dart:345
   *                danmaku_settings_dialog.dart:957
   * _divider       player_settings_sheet.dart:800（改前）
   *                bili_import_dialog.dart:340
   * ```
   * ⇒ 现在统一走 `lib/ui/widgets/app_dialog_section.dart`：
   *   `AppDialogSection.title(...)` / `AppDialogSection.divider()`。
   *
   * ⚠️ 接共享件**不是**纯机械替换：共享件内部取的是 `onSurface` /
   *   `onSurfaceVariant` / `outlineVariant`，所以在接过来之前**必须先**
   *   让卡片底跟主题走（见本文件 build 里第 ① 步的长注释）—— 否则浅色
   *   主题下这些色压在写死的深底上只有 1.11:1。
   */

  /// 一行「标签 + 右侧控件」
  Widget _row(String label, Widget child, {String? hint}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: Sp.x3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: 92,
            child: Text(
              label,
              style: TextStyle(
                color: _colors.onSurfaceVariant,
                fontSize: FontSizes.sm,
              ),
            ),
          ),
          Expanded(child: child),
          if (hint != null)
            Padding(
              padding: const EdgeInsets.only(left: Sp.x2),
              child: Text(
                hint,
                style: TextStyle(
                  color: _colors.onSurfaceVariant,
                  fontSize: FontSizes.cap,
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 一条轨道一个按钮（选中的高亮）
  Widget _trackChips({
    required List<PlayerTrackOption> tracks,
    required String current,
    required ValueChanged<String> onPick,
  }) {
    return Wrap(
      spacing: Sp.x2,
      runSpacing: Sp.x2,
      children: [
        for (final t in tracks)
          _chip(
            label: t.hint == null ? t.label : '${t.label} · ${t.hint}',
            active: t.id == current,
            onTap: () => onPick(t.id),
          ),
      ],
    );
  }

  /// 一枚档位胶囊。
  ///
  /// ★ `onTap` 可为 null = **这一档当前不可设**（例：mpv 的 `video-zoom`
  ///   读不到时）。此时把 `InkWell.onTap` 一起置空，让这一档**在结构上就点不动**，
  ///   而不是塞一个空实现（`() {}`）把用户的点击**静默吞掉** —— 吞掉的表现是
  ///   「点了没反应」，用户会当成卡顿/丢帧，而不是「当前不可用」。
  ///   置空后 `InkWell` 连水波都不起（`material_ui` 里 onTap == null ⇒ enabled == false），
  ///   语义与视觉都与「不可用」一致。
  ///   （照 `_row` 的 `hint: current == null ? '读不到' : null` 同一套范式：
  ///    读不到就**明说 + 不可操作**，绝不假装选中。）
  ///
  /// ★ 2026-10-15（Owner：「…换成 ui 框架提供的…不手写组件」）：
  ///   改前是手写 `InkWell` + `Container(decoration:)`。换成框架的
  ///   `ChoiceChip` —— 上面的契约原样保留，而且是**框架原生**表达的：
  ///   `onSelected: onTap == null ? null : (_) => onTap!()`。
  ///   ChoiceChip 拿到 null 会把整枚胶囊置成 disabled：涟漪不起、
  ///   语义标成不可用，与改前手写 `InkWell.onTap = null` 逐条等价。
  ///   （所以 t62 / t78 那两条「结构上点不动」的断言仍然成立，
  ///     只是判据从 `InkWell.onTap == null` 换成 `ChoiceChip.onSelected == null`。）
  ///
  /// ⚠️ 颜色 / 圆角 / 内边距全部显式给死 ⇒ 长相与改前一致。
  /// ⚠️ `showCheckmark: false`：默认选中时的对勾会把胶囊撑宽。
  Widget _chip({
    required String label,
    required bool active,
    required VoidCallback? onTap,
  }) {
    return ui.ChoiceChip(
      label: Text(
        label,
        style: TextStyle(
          // ★ 选中态**故意保留** Colors.lightBlueAccent：它是跨主题的
          //   「已选中」信号色，不是主题色（同族见 _dot / _colorRow）。
          //   未选中态则必须走主题 —— 改前 Colors.white 在浅色卡片上隐形。
          color: active ? Colors.lightBlueAccent : _colors.onSurface,
          fontSize: FontSizes.sm,
        ),
      ),
      selected: active,
      onSelected: onTap == null ? null : (_) => onTap(),
      showCheckmark: false,
      // 未选中底：Colors.white10 → onSurface@4%（浅色下白 10% 在白卡上等于没有）
      backgroundColor: _colors.onSurface.withValues(alpha: 0.04),
      selectedColor: Colors.lightBlueAccent.withValues(alpha: 0.22),
      side: active
          ? BorderSide.none
          : BorderSide(
              color: _colors.outlineVariant,
            ),
      shape: const RoundedRectangleBorder(borderRadius: Radii.rFull),
      padding: const EdgeInsets.symmetric(horizontal: Sp.x3, vertical: Sp.x2),
      labelPadding: EdgeInsets.zero,
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
    );
  }

  /// 颜色预设行
  Widget _colorRow({
    required String label,
    required List<SubtitleColorPreset> presets,
    required String property,
    required String? current,
  }) {
    return _row(
      label,
      Wrap(
        spacing: Sp.x2,
        runSpacing: Sp.x2,
        children: [
          for (final p in presets)
            ui.Tooltip(
              message: p.wire,
              child: ui.InkWell(
                onTap: () => widget.onSetMpvProperty(property, p.wire),
                borderRadius: Radii.rFull,
                child: Container(
                  width: 30,
                  height: 30,
                  decoration: BoxDecoration(
                    color: p.swatch,
                    shape: BoxShape.circle,
                    border: p.matches(current)
                        ? null
                        : Border.all(
                            color: _colors.outlineVariant,
                            width: 1,
                          ),
                  ),
                  child: p.matches(current)
                      ? Icon(
                          AppIcons.check,
                          size: 16,
                          color: p.swatch.computeLuminance() > 0.5
                              ? Colors.black87
                              : Colors.white,
                        )
                      : null,
                ),
              ),
            ),
        ],
      ),
      // 读不到当前值时不假装"选中了某个" —— 直接说明
      hint: current == null ? '读不到' : null,
    );
  }

  // ═══════════════════════════════════════════════════════════════════
  //  字幕
  // ═══════════════════════════════════════════════════════════════════

  Widget _subtitleSection() {
    final override = SubtitleOverride.fromWire(_style('sub-ass-override'));
    final fontSize = _styleInt('sub-font-size');
    final borderSize = _styleDouble('sub-border-size');
    final marginY = _styleInt('sub-margin-y');
    final font = _style('sub-font');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const AppDialogSection.title('字幕'),

        _row(
          '字幕轨',
          widget.subtitleTracks.isEmpty
              ? Text(
                  '这条流没有字幕轨',
                  style: TextStyle(
                    color: _colors.onSurfaceVariant,
                    fontSize: FontSizes.sm,
                  ),
                )
              : _trackChips(
                  tracks: widget.subtitleTracks,
                  current: widget.currentSubtitleId,
                  onPick: widget.onPickSubtitle,
                ),
        ),

        // ── 外挂字幕 ──
        _row(
          '外挂字幕',
          Row(
            children: [
              ui.OutlinedButton.icon(
                onPressed: _subLoading.isEmpty ? _pickSubtitleFile : null,
                icon: const Icon(AppIcons.subtitles_outlined, size: 18),
                label: Text(_subLoading.isEmpty ? '加载字幕文件…' : _subLoading),
              ),
              if (widget.externalSubtitleName != null) ...[
                const SizedBox(width: Sp.x2),
                Flexible(
                  child: Text(
                    widget.externalSubtitleName!,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: _colors.onSurfaceVariant,
                      fontSize: FontSizes.cap,
                    ),
                  ),
                ),
                ui.IconButton(
                  onPressed: widget.onRemoveExternalSubtitle,
                  icon: const Icon(AppIcons.delete_outline, size: 18),
                  tooltip: '移除这条外挂字幕',
                ),
              ],
            ],
          ),
        ),

        if (_subError != null)
          Padding(
            padding: const EdgeInsets.only(bottom: Sp.x3),
            child: Text(
              _subError!,
              style: const TextStyle(
                color: Colors.redAccent,
                fontSize: FontSizes.cap,
              ),
            ),
          ),

        /*
         * ★★★ task-31 ⑤：在线搜索字幕（assrt.net）。
         *
         * 为什么**单独一行**而不是跟上面那枚并排：
         *   两枚带图标的按钮加起来约 356dp，而这一格在 360dp 屏上只有
         *   ~220dp（面板宽 560 被视口夹到 360，再减两侧 Sp.x6 与 92dp 标签列）
         *   ⇒ 并排必然 RenderFlex overflow。
         *
         * `onOpenSubtitleSearch` 为 null ⇒ **整行不画**（面板可以被别的
         *   宿主复用而不带上 assrt 搜索）。
         */
        if (widget.onOpenSubtitleSearch != null)
          _row(
            '在线字幕',
            /*
             * `_row` 会把 child 包进 `Expanded` ⇒ 按钮会拉满整行。
             * 用 `Align` 把它按自然宽度靠左摆 —— 与上面那枚「加载字幕文件…」
             * 的观感一致（那枚在 `Row` 里也是自然宽度）。
             */
            Align(
              alignment: Alignment.centerLeft,
              child: ui.OutlinedButton.icon(
                onPressed: widget.onOpenSubtitleSearch,
                icon: const Icon(AppIcons.travel_explore, size: 18),
                label: const Text('在线搜索字幕…'),
              ),
            ),
            hint: 'assrt.net',
          ),

        /*
         * ── ASS 样式 ──
         *
         * ⚠️ 这一整段只在「允许覆盖样式 / 强制覆盖」时才有意义 ——
         *    ASS 原样模式下 mpv 会忽略下面这些项。
         *    不禁用它们（用户可以先调好再切模式），但**必须写清楚**，
         *    否则用户拖了滑块画面没变，只会以为功能坏了。
         */
        _row(
          'ASS 样式',
          Wrap(
            spacing: Sp.x2,
            runSpacing: Sp.x2,
            children: [
              for (final m in SubtitleOverride.values)
                _chip(
                  label: m.label,
                  active: m == override,
                  onTap: () =>
                      widget.onSetMpvProperty('sub-ass-override', m.wire),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(left: 92, bottom: Sp.x3),
          child: Text(
            override.hint,
            style: TextStyle(
              color: _colors.onSurfaceVariant,
              fontSize: FontSizes.cap,
            ),
          ),
        ),

        // 字号
        _row(
          '字号',
          Row(
            children: [
              Expanded(
                child: ui.Slider(
                  value: (fontSize ?? 55).toDouble().clamp(20, 120),
                  min: 20,
                  max: 120,
                  divisions: 100,
                  onChanged: fontSize == null
                      ? null
                      : (v) => widget.onSetMpvProperty(
                          'sub-font-size',
                          v.round().toString(),
                        ),
                ),
              ),
              SizedBox(
                width: 36,
                child: Text(
                  fontSize?.toString() ?? '—',
                  style: TextStyle(
                    color: _colors.onSurfaceVariant,
                    fontSize: FontSizes.cap,
                  ),
                ),
              ),
            ],
          ),
          hint: '720p 高度下的像素',
        ),

        // 字体
        _row(
          '字体',
          miuix.MiuixWindowDropdownMenu(
            title: font ?? '读不到',
            insideMargin: const EdgeInsets.symmetric(horizontal: Sp.x2),
            entry: miuix.MiuixDropdownEntry(
              items: [
                for (final choice in kSubtitleFontChoices)
                  miuix.MiuixDropdownItem(
                    text: choice,
                    selected: choice == font,
                    onClick: () => widget.onSetMpvProperty('sub-font', choice),
                  ),
              ],
            ),
          ),
        ),

        _colorRow(
          label: '文字色',
          presets: kSubtitleTextColors,
          property: 'sub-color',
          current: _style('sub-color'),
        ),
        _colorRow(
          label: '边框色',
          presets: kSubtitleBorderColors,
          property: 'sub-border-color',
          current: _style('sub-border-color'),
        ),

        // 边框粗细
        _row(
          '边框粗细',
          Row(
            children: [
              Expanded(
                child: ui.Slider(
                  value: (borderSize ?? 1.65).clamp(0, 8),
                  min: 0,
                  max: 8,
                  divisions: 16,
                  onChanged: borderSize == null
                      ? null
                      : (v) => widget.onSetMpvProperty(
                          'sub-border-size',
                          v.toStringAsFixed(2),
                        ),
                ),
              ),
              SizedBox(
                width: 36,
                child: Text(
                  borderSize?.toStringAsFixed(1) ?? '—',
                  style: TextStyle(
                    color: _colors.onSurfaceVariant,
                    fontSize: FontSizes.cap,
                  ),
                ),
              ),
            ],
          ),
        ),

        // 底部距离
        _row(
          '底部距离',
          Row(
            children: [
              Expanded(
                child: ui.Slider(
                  value: (marginY ?? 0).toDouble().clamp(0, 200),
                  min: 0,
                  max: 200,
                  divisions: 40,
                  onChanged: marginY == null
                      ? null
                      : (v) => widget.onSetMpvProperty(
                          'sub-margin-y',
                          v.round().toString(),
                        ),
                ),
              ),
              SizedBox(
                width: 36,
                child: Text(
                  marginY?.toString() ?? '—',
                  style: TextStyle(
                    color: _colors.onSurfaceVariant,
                    fontSize: FontSizes.cap,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  // ═══════════════════════════════════════════════════════════════════
  //  音轨
  // ═══════════════════════════════════════════════════════════════════

  Widget _audioSection() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const AppDialogSection.title('音轨'),
        _row(
          '音轨',
          widget.audioTracks.isEmpty
              ? Text(
                  '这条流没有音轨',
                  style: TextStyle(
                    color: _colors.onSurfaceVariant,
                    fontSize: FontSizes.sm,
                  ),
                )
              : _trackChips(
                  tracks: widget.audioTracks,
                  current: widget.currentAudioId,
                  onPick: widget.onPickAudio,
                ),
        ),
      ],
    );
  }

  // ═══════════════════════════════════════════════════════════════════
  //  播放速度（task-21 P1-8）
  // ═══════════════════════════════════════════════════════════════════

  /// 倍速一行 —— **复用 `_chip`，不是 Slider**
  ///
  /// # 为什么不是 Slider（两条硬理由，别改回去）
  ///
  /// ① `test/player_capability_test.dart:1252` 拿的是 `find.byType(Slider).first`
  ///    并拖它，断言改到的是 `sub-font-size`。这里插一根滑杆就会**抢走 `.first`**。
  /// ② 同文件 `:1260-1306` 要求「`min=0 / max=8 / divisions=8` 的滑杆有且只有一根
  ///    （并发那根），其余所有 Slider 的 `onChanged` 必须是 null」。
  ///
  /// # 数据流是**单向**的
  ///
  /// ```text
  /// 点 chip → widget.onSetRate(v)
  ///         → 宿主 _player.setRate(v)
  ///         → media_kit 广播 stream.rate
  ///         → 宿主 :2159-2163 setState(_rate = v) + 写 lastSpeed
  ///         → 面板重画，读到新的 widget.rate ⇒ 高亮跟着走
  /// ```
  ///
  /// 面板**不写**偏好（宿主那条广播已经无条件写了），也**不碰** `_lastRateRequest`
  /// （那是 PC 长按快进的探针，`test/pc_arrow_keys_test.dart` 有 15 处断言它）。
  Widget _rateSection() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const AppDialogSection.title('播放速度', note: '原版 ArtPlayer 面板的第一项'),
        _row(
          '倍速',
          Wrap(
            spacing: Sp.x2,
            runSpacing: Sp.x2,
            children: [
              for (final v in _rateOptions)
                _chip(
                  label: _rateLabel(v),
                  /*
                   * ★ 带容差比较：`_rate` 由 mpv 的 `speed` 属性回显，浮点回显未必
                   *   逐位相等；用 `==` 会出现「明明选了 1.5x 却没高亮」的观感 bug。
                   */
                  active: (widget.rate - v).abs() < 0.001,
                  onTap: () => widget.onSetRate(v),
                ),
            ],
          ),
        ),
      ],
    );
  }

  // ═══════════════════════════════════════════════════════════════════
  //  画面（task-22：解码模式 + 缩放）
  // ═══════════════════════════════════════════════════════════════════

  /// 画面缩放档位（**百分比**，100 = 原始比例）
  ///
  /// ⚠️ 档位是「预设」，不是滑块 —— 两条硬理由（与 `_rateSection` 同一组）：
  ///   ① `test/player_capability_test.dart:1257` 拿的是 `find.byType(Slider).first`
  ///      并拖它，断言改到的是 `sub-font-size` ⇒ 这里插滑杆会**抢走 `.first`**；
  ///   ② `test/t62_player_rate_test.dart:439-452` 要求「mpvStyle 全缺时全面板只有
  ///      一根可动滑杆（并发那根）」⇒ 这里的控件在值读不到时必须**不可动**。
  ///
  /// 任意比例由**底栏长按**那条滑动条提供（P1-5），两处共用一个落点
  /// （`player_page.dart` 的 `_applyVideoZoom()`）⇒ 不会出现两个真相。
  static const List<double> _zoomOptions = <double>[75, 100, 125, 150, 200];

  /// 画面段：解码模式（四档）+ 画面缩放（五个预设）
  ///
  /// 数据流与 `_rateSection()` 同构，**单向**：
  /// ```text
  /// 点 chip → widget.onSetHwdecMode / onSetVideoZoom
  ///         → 宿主下发 mpv 属性 + 写偏好 + setState
  ///         → 面板重画，读到新的 widget.hwdecMode / widget.videoZoom
  /// ```
  ///
  /// ⚠️ 面板**不写偏好**（`test/t62_player_rate_test.dart:389-394` 明文禁止
  ///    面板出现 `UiPrefs` / `_savePlayPref`），也**不碰** `NativePlayer`。
  Widget _videoSection() {
    final zoom = widget.videoZoom;
    final onZoom = widget.onSetVideoZoom;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const AppDialogSection.title('画面', note: '原版 yamby 的「解码模式」与「自定义视频缩放」'),
        _row(
          '解码模式',
          Wrap(
            spacing: Sp.x2,
            runSpacing: Sp.x2,
            children: [
              for (final m in HwdecMode.values)
                _chip(
                  label: m.label,
                  active: widget.hwdecMode == m,
                  onTap: () => widget.onSetHwdecMode?.call(m),
                ),
            ],
          ),
          // 每一档「到底解成了什么」由 `_reportHwdecAfterReady` 打日志取证
          // （面板不读 mpv ⇒ 这里不显示「当前用的是哪个解码器」）
          hint: widget.hwdecMode.hint,
        ),
        _row(
          '画面缩放',
          Wrap(
            spacing: Sp.x2,
            runSpacing: Sp.x2,
            children: [
              for (final p in _zoomOptions)
                _chip(
                  label: '${p.toInt()}%',
                  // 带容差：`video-zoom` 回读后要经过 log2 / 2^ 两次换算，
                  // 浮点回显未必逐位相等（与 `_rateSection` 同款理由）。
                  active: zoom != null && (zoom - p).abs() < 0.5,
                  // ★ 读不到时传 **null**（不是空回调）：这一档在结构上就点不动
                  onTap: onZoom == null ? null : () => onZoom(p),
                ),
            ],
          ),
          // 读不到当前缩放时不假装「选中了 100%」—— 直接说明（照 `_colorRow` 范式）
          hint: zoom == null ? '读不到' : null,
        ),
      ],
    );
  }

  // ═══════════════════════════════════════════════════════════════════
  //  连播策略
  // ═══════════════════════════════════════════════════════════════════

  Widget _playbackSection() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const AppDialogSection.title('连播'),

        // 播放完（原版：`html: "播放完"` 的 selector）
        _row(
          '播放完',
          Wrap(
            spacing: Sp.x2,
            runSpacing: Sp.x2,
            children: [
              for (final a in PlayEndAction.values)
                _chip(
                  label: a.label,
                  active: a == widget.endAction,
                  onTap: () => widget.onSetEndAction(a),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(left: 92, bottom: Sp.x3),
          child: Text(
            widget.endAction.hint,
            style: TextStyle(
              color: _colors.onSurfaceVariant,
              fontSize: FontSizes.cap,
            ),
          ),
        ),

        /*
         * ★★★ fix/rewatch-prompt：切到**另一集**时怎么起播。
         *
         * 与「播放完」同款（两选的胶囊 + 一行说明），紧跟其后 ——
         * 两者都属于"连播/切集"这同一段策略，放一起用户才找得到。
         * ⚠️ 默认 `fromStart`（= 改前写死的"换集从 0 开始"）⇒ 老用户升级
         * 行为不变；只有主动切到「提示」才会弹浮层。
         */
        _row(
          '切集起播',
          Wrap(
            spacing: Sp.x2,
            runSpacing: Sp.x2,
            children: [
              for (final a in PlayEpisodeStartAction.values)
                _chip(
                  label: a.label,
                  active: a == widget.episodeStartAction,
                  onTap: widget.onSetEpisodeStartAction == null
                      ? null
                      : () => widget.onSetEpisodeStartAction!(a),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(left: 92, bottom: Sp.x3),
          child: Text(
            widget.episodeStartAction.hint,
            style: TextStyle(
              color: _colors.onSurfaceVariant,
              fontSize: FontSizes.cap,
            ),
          ),
        ),

        _switchRow(
          '连播倒计时',
          widget.countdownBeforeNext,
          widget.onSetCountdown,
          hint: '关掉则播完直接下一集',
        ),
        _switchRow(
          '自动跳过片头',
          widget.autoSkip,
          widget.onSetAutoSkip,
          hint: '片尾仍会先倒计时',
        ),
        /*
         * ★ T7：记忆式片头开关 —— 与「自动跳过片头」同区块同组件（批复裁定②）。
         * 回调为 null 时不画（测试夹具不传 ⇒ 行为不变）。
         * 文案按批复写清两点：这是**记忆式**、记忆**可清除**。
         */
        if (widget.onSetSkipMemory != null)
          _switchRow(
            '记忆式跳过片头',
            widget.skipMemoryEnabled,
            widget.onSetSkipMemory!,
            hint: '记忆式：拖过片头自动记住（可在设置清除）',
          ),
      ],
    );
  }

  // ═══════════════════════════════════════════════════════════════════
  //  片段下载 / 日志（task-18 ③④⑤ 在播放器里的入口）
  // ═══════════════════════════════════════════════════════════════════
  //
  // 为什么入口放在这里：
  //   ③ 的并发上限作用在**下载**上，而下载必须知道「当前这一集的流地址 +
  //   headers」—— 这个信息只有播放页有。放到设置页会变成一个点不到东西的
  //   滑杆（用户没法验证它生效了）。
  //
  // ④ 缓存上限与 ⑤ 日志的完整面板在「设置 → 播放与下载」二级页里
  //   （lib/ui/settings/playback_page.dart）；这里放最常用的两个动作，
  //   用户不用离开播放器。
  Widget _clipSection() {
    final concurrency = ClipDownloader.concurrency;
    final err = widget.clipDownloadError;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        /*
         * ★ 标题是「下载」而不是「片段下载」（Owner 2026-10-07 第 5 条）：
         *   这一区下的**从来不是片段**，是**整集视频** ——
         *   player_page._downloadClip() 用的 st.url 就是整集流地址。
         *   旧标题「片段下载」+ 行标签「当前片段」让用户以为能按片段下，
         *   点下去却下了一整集（几十分钟的 mp4），这是纯误导。
         *   现在标题、行标签、按钮、成功行**四处**都写明「本集」。
         */
        AppDialogSection.title(
          '下载',
          note: '并发 ${ClipDownloader.concurrencyLabel(concurrency)}',
        ),

        // ── ③ 并发上限（0-8）─────────────────────────────────────────
        _row(
          '并发',
          Row(
            children: [
              Expanded(
                child: ui.Slider(
                  value: concurrency.toDouble().clamp(0, 8),
                  min: 0,
                  max: 8,
                  divisions: 8,
                  label: ClipDownloader.concurrencyLabel(concurrency),
                  onChanged: (v) => widget.onSetConcurrency(v.round()),
                ),
              ),
              const SizedBox(width: Sp.x2),
              Text(
                ClipDownloader.concurrencyLabel(concurrency),
                style: TextStyle(
                  color: _colors.onSurfaceVariant,
                  fontSize: FontSizes.cap,
                ),
              ),
            ],
          ),
        ),
        /*
         * ★ 「0」在别处也必须是同一个意思 —— 文案由
         *   ClipDownloader.concurrencyLabel 统一给出，不在这里另写一份。
         */
        Padding(
          padding: const EdgeInsets.only(left: 92, bottom: Sp.x3),
          child: Text(
            '0 = 不限制。上限对所有下载同时生效：改小之后排队中的任务会立刻按新上限收敛，不用重开面板。',
            style: TextStyle(
              color: _colors.onSurfaceVariant,
              fontSize: FontSizes.cap,
            ),
          ),
        ),

        // ── 下载按钮 ────────────────────────────────────────────────
        // 行标签：说清下的是**本集**（不是某个片段）
        _row(
          '本集视频',
          Wrap(
            spacing: Sp.x2,
            runSpacing: Sp.x2,
            children: [
              _chip(
                label: widget.clipDownloading ? '下载中…' : '下载本集到缓存',
                active: widget.clipDownloading,
                /*
                 * ★ 这里**不能**在下载中禁用按钮（Lead 审计 team-message-914508ce
                 *   【中】第 2 条）：一旦禁用，用户就没有任何办法从 UI 起第二个
                 *   下载，并发上限滑杆在真实 UI 路径上就永远不可观测
                 *   （maxObservedActive 恒 ≤ 1）。
                 *
                 * 去重交给 player_page._downloadClip() 按**文件名**做：
                 * 同一集重复点 → 提示「这一集已经在下载了」；
                 * 换一集再点 → 真的并发，两个 download() 同时在池子里。
                 */
                onTap: widget.onDownloadClip,
              ),
              _chip(
                label: '打开缓存目录',
                active: false,
                onTap: widget.onOpenClipDir,
              ),
            ],
          ),
        ),

        /*
         * 下载状态三选一（不是三行都显示）：
         *   正在下载 → 说明下载中，并明说没有进度条的原因
         *   失败过   → 把**原始错误**显示出来（不吞）
         *   成功过   → 只说存到了缓存目录，路径由「打开缓存目录」给
         */
        if (widget.clipDownloading)
          Padding(
            padding: const EdgeInsets.only(left: 92, bottom: Sp.x3),
            child: Text(
              '下载中…（没有进度条：下载走独立连接，不占用播放器的缓冲）',
              style: TextStyle(
                color: _colors.onSurfaceVariant,
                fontSize: FontSizes.cap,
              ),
            ),
          )
        else if (err != null)
          Padding(
            padding: const EdgeInsets.only(left: 92, bottom: Sp.x3),
            child: Text(
              '上次下载失败：$err',
              style: const TextStyle(
                color: Colors.orangeAccent,
                fontSize: FontSizes.cap,
              ),
            ),
          )
        else if (widget.clipDownloaded)
          Padding(
            padding: const EdgeInsets.only(left: 92, bottom: Sp.x3),
            child: Text(
              '已下载本集到缓存目录（受缓存上限约束，超了自动删最旧的）',
              style: TextStyle(
                color: _colors.onSurfaceVariant,
                fontSize: FontSizes.cap,
              ),
            ),
          ),

        // ── ⑤ 日志（分享）───────────────────────────────────────────
        /*
         * 「分享日志」在这里落成「导出成文件 / 复制到剪贴板」——
         * pubspec 里没有分享插件（share_plus 在 pubspec.lock 里 ABSENT），
         * 所以不假装能拉起系统分享面板。详见 lib/core/app_log.dart 文件头。
         */
        _row(
          '日志',
          Wrap(
            spacing: Sp.x2,
            runSpacing: Sp.x2,
            children: [
              _chip(
                label: _logBusy ? '处理中…' : '导出为文件',
                active: _logBusy,
                onTap: _logBusy ? null : _exportLog,
              ),
              _chip(
                label: '复制到剪贴板',
                active: false,
                onTap: _logBusy ? null : _copyLog,
              ),
              _chip(
                label: '打开日志所在位置',
                active: false,
                onTap: _logBusy ? null : _openLogLocation,
              ),
            ],
          ),
        ),
        if (_logTip.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(left: 92, bottom: Sp.x3),
            child: Text(
              _logTip,
              style: TextStyle(
                color: _colors.onSurfaceVariant,
                fontSize: FontSizes.cap,
              ),
            ),
          ),
      ],
    );
  }

  /// 构造导出/复制日志的环境信息表头（版本 / 系统 / 设备形态 / 数据目录）。
  Future<String> _logHeader() async {
    final b = StringBuffer();
    b.writeln('Sourin 播放器日志导出');
    b.writeln('导出时间：${DateTime.now().toIso8601String()}');

    var version = '读不到（核心未加载）';
    try {
      version = SourinApi.version;
    } catch (e) {
      AppLog.write('LOG', '读取核心版本失败：$e');
    }
    b.writeln('版本：$version');

    var os = Platform.operatingSystem;
    try {
      final v = Platform.operatingSystemVersion.trim();
      if (v.isNotEmpty) os = '$os · $v';
    } catch (_) {}
    b.writeln('系统：$os');

    final device = switch (Device.kind) {
      DeviceKind.desktop => '桌面（鼠标键盘）',
      DeviceKind.touchOnly => '触摸端（手机 / 平板）',
      DeviceKind.tv => '电视（遥控器）',
    };
    b.writeln('设备形态：$device');

    var dir = '读不到';
    try {
      dir = await ClipDownloader.dataDir();
    } catch (e) {
      AppLog.write('LOG', '读取数据目录失败：$e');
    }
    b.writeln('数据目录：$dir');
    return b.toString();
  }

  static String _joinPath(String dir, String name) {
    final sep = Platform.pathSeparator;
    if (dir.endsWith(sep) || dir.endsWith('/')) return '$dir$name';
    return '$dir$sep$name';
  }

  /// 弹系统保存框选择导出路径；返回 `null` 表示用户主动取消，绝不误写入日志目录。
  Future<String?> _pickLogSavePath(String suggestedName) async {
    try {
      final loc = await getSaveLocation(
        acceptedTypeGroups: const <XTypeGroup>[
          XTypeGroup(label: '日志文件', extensions: <String>['log', 'txt']),
          XTypeGroup(label: '全部文件'),
        ],
        suggestedName: suggestedName,
      );
      if (loc == null) return null;
      return loc.path.toLowerCase().endsWith('.log')
          ? loc.path
          : '${loc.path}.log';
    } on UnimplementedError {
      // Android：file_selector_android 没实现 getSaveLocation → 降级选目录
      AppLog.write('LOG', '本平台无 getSaveLocation → 降级选目录');
    } catch (e) {
      AppLog.write('LOG', 'getSaveLocation 异常：$e → 降级选目录');
    }

    try {
      final dir = await getDirectoryPath(confirmButtonText: '保存到此处');
      if (dir == null) return null;
      if (dir.isNotEmpty) {
        final target = _joinPath(dir, suggestedName);
        if (await probeWritableFile(target)) return target;
        AppLog.write('LOG', '所选导出目录不可写 → 回退默认导出目录：$dir');
      }
    } catch (e) {
      AppLog.write('LOG', 'getDirectoryPath 不可用：$e');
    }

    final fallback = await writableExportDir();
    return _joinPath(fallback.path, suggestedName);
  }

  /// ⑤ 导出合并后的 Dart+Rust 日志到文件（附带环境信息表头）。
  Future<void> _exportLog() async {
    if (_logBusy) return;
    setState(() {
      _logBusy = true;
      _logTip = '';
    });
    try {
      AppLog.write('LOG', '播放器面板导出日志（合并 Dart+Rust 磁盘日志，含环境信息表头）');
      final stamp = DateTime.now();
      String p2(int n) => n.toString().padLeft(2, '0');
      final suggested =
          'sourin-log-${stamp.year}${p2(stamp.month)}${p2(stamp.day)}'
          '-${p2(stamp.hour)}${p2(stamp.minute)}${p2(stamp.second)}.log';

      final path = await _pickLogSavePath(suggested);
      if (!mounted) return;
      if (path == null) {
        setState(() => _logTip = '已取消');
        return;
      }

      final f = await AppLog.exportToFile(
        intoPath: path,
        header: await _logHeader(),
      );
      final len = await f.length();
      if (!mounted) return;
      setState(() => _logTip = '已导出 $len 字节 → ${f.path}');
    } catch (e) {
      if (!mounted) return;
      setState(() => _logTip = '导出失败：$e');
    } finally {
      if (mounted) setState(() => _logBusy = false);
    }
  }

  /// ⑤ 复制合并后的 Dart+Rust 日志到剪贴板（附带环境信息表头）。
  Future<void> _copyLog() async {
    if (_logBusy) return;
    setState(() {
      _logBusy = true;
      _logTip = '';
    });
    try {
      final text = await AppLog.exportTextWithDiskLogs(
        header: await _logHeader(),
      );
      await Clipboard.setData(ClipboardData(text: text));
      final lines = text.split('\n').where((l) => l.isNotEmpty).length;
      if (!mounted) return;
      setState(() => _logTip = '已复制 $lines 行（含 Dart+Rust 日志与环境信息）到剪贴板');
    } catch (e) {
      if (!mounted) return;
      setState(() => _logTip = '复制失败：$e');
    } finally {
      if (mounted) setState(() => _logBusy = false);
    }
  }

  /// 在系统文件管理器中打开当天日志文件所在位置。
  Future<void> _openLogLocation() async {
    if (_logBusy) return;
    setState(() {
      _logBusy = true;
      _logTip = '';
    });
    try {
      await AppLog.flush();
      final logPath = await AppLog.currentLogFilePath();
      final opened = await DownloadDir.revealFile(logPath);
      if (!mounted) return;
      if (opened) {
        setState(() => _logTip = '已打开日志所在位置：$logPath');
      } else {
        await Clipboard.setData(ClipboardData(text: logPath));
        if (!mounted) return;
        setState(() => _logTip = '当前平台不支持直接打开目录，已复制日志路径：$logPath');
      }
    } catch (e) {
      AppLog.write('LOG', '打开日志所在位置失败：$e');
      if (!mounted) return;
      setState(() => _logTip = '打开日志所在位置失败');
    } finally {
      if (mounted) setState(() => _logBusy = false);
    }
  }

  /// 统一开关行 —— 本面板的三个开关都走这里。
  ///
  /// ★ 2026-10-16（Lead 新加的门禁 `zz_ui1_no_handrolled_controls`）：
  ///   改前这里是「自写 `_row` + **裸 `Switch`**」——
  ///   门禁抓的正是这个形状（`Row` 在 `_row` 里、`Switch` 在实参里，
  ///   词法上不在一段代码里，所以第一版门禁看不见它）。
  ///
  /// 换成框架的 `SwitchListTile`：**整行可点** + 涟漪 + 焦点环，
  /// 并且把「标签 + 开关」读成**一个**控件（读屏语义）。
  /// 长相用 `contentPadding` / `dense` / `visualDensity` 调回原样。
  ///
  /// ⚠️ `_row` **保留**给其余 18 个「标签 + 右侧控件」调用点 ——
  ///   那些不是开关行，换 `SwitchListTile` 是错的。
  ///
  /// ⚠️ 与 danmaku 面板的 `_switchRow` 同款参数（contentPadding: zero +
  ///   dense + compact）：两个面板的开关行必须长得一样。
  Widget _switchRow(
    String label,
    bool value,
    ValueChanged<bool> onChanged, {
    String? hint,
  }) {
    return ui.SwitchListTile(
      contentPadding: EdgeInsets.zero,
      dense: true,
      visualDensity: VisualDensity.compact,
      value: value,
      onChanged: onChanged,
      title: Text(
        label,
        style: TextStyle(
          color: _colors.onSurfaceVariant,
          fontSize: FontSizes.sm,
        ),
      ),
      subtitle: hint == null
          ? null
          : Text(
              hint,
              style: TextStyle(
                color: _colors.onSurfaceVariant,
                fontSize: FontSizes.cap,
              ),
            ),
    );
  }
}
