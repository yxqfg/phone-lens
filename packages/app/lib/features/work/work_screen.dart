import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show Uint8List, ValueListenable, compute, listEquals, visibleForTesting; // G2: ValueListenable(_StreamingRow 思维链行内自监听);G10 乙组: 观测钩子注解
import 'package:flutter/material.dart';
// R2/D2 的 UserScrollNotification.direction 类型 ScrollDirection 只由
// rendering.dart 导出（widgets.dart 不导出它，SDK 实证）；与 material.dart
// 重叠导出的符号同源，不构成名字冲突。
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:gpt_markdown/gpt_markdown.dart';
import 'package:image_picker/image_picker.dart';
import 'package:uuid/uuid.dart';

import '../../core/api.dart';
import '../../core/camera_socket.dart' show LensLinkState;
import '../../core/download_manager.dart';
import '../../core/file_pick.dart';
import '../../core/global_link.dart';
import '../../core/jpeg.dart' show fitJpegBytes;
import '../../core/open_with.dart';
import '../../core/upload_queue.dart' show UploadQueue;
import '../../ui/focus.dart';
import '../../ui/theme_tokens.dart';
import 'command_mode.dart';
import 'image_viewer.dart';
import 'markdown_image.dart';
import 'work_presets.dart';
import 'work_store.dart';

/// Compute-arg wrapper: compress a picked/captured image into the work
/// channel's prompt budget (base64 rides inside a JSON WS frame, so keep the
/// payload ~≤1.2MB / 1600px before the 1.33× base64 inflation).
class _WorkImgArgs {
  const _WorkImgArgs(this.bytes);
  final Uint8List bytes;
}

Uint8List _fitWorkImage(_WorkImgArgs a) =>
    fitJpegBytes(a.bytes, 1200 * 1024, 1600);

/// 气泡里所有 GptMarkdown 的公共出口。两处(助手气泡/流式行)共用同一套
/// 参数与避险配置。
///
/// 避险一: gpt_markdown 1.4.1 的任务列表复选框默认用 material_ui 的
/// Checkbox,而它被塞进 Text.rich 的 WidgetSpan——Text 的 LookupBoundary
/// 挡住了向上找 Material 的路径,构建期必抛 "No Material widget found":
/// debug 下变成 100000×100000 的红块(ErrorWidget)并把所在行撑爆出黄黑
/// 斜纹(2026-11-13 真机实测)。用 checkboxBuilder/radioOptionBuilder 整体
/// 换成下面的纯自绘勾选框,彻底绕开 material 组件。
/// 避险二: 外面再包一层透明 Material,兜住其他潜在的 material 依赖组件。
const Color _workAccent = Color(0xFF7FB8E6);

/// 深色档样式表:工作区现值原样(R6/C10 深色观感不变)。link/list/alert/
/// highlight/sourceTag 深色档不显式配置、继续走库默认(ambient scheme 恒为
/// dark,与浅色化前完全一致)。
const GptMarkdownStyleSheet _workStyleSheetDark = GptMarkdownStyleSheet(
  heading: HeadingStyle(
    textStyle: TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
    dividerColor: Colors.white24,
    dividerThickness: 1.0,
  ),
  table: TableStyle(
    borderColor: Colors.white24,
    borderWidth: 1.0,
    borderRadius: Radius.circular(6),
    cellPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    headerBackground: Color(0xFF2C313A),
    headerTextStyle: TextStyle(
      fontWeight: FontWeight.w600,
      color: Colors.white,
    ),
    rowStripeColor: Color(0x0FFFFFFF),
  ),
  codeBlock: CodeBlockStyle(
    backgroundColor: Color(0xFF1E2228),
    borderColor: Colors.white12,
    textColor: Color(0xFFD4D4D4),
    // F3(B4-2·C1):流式中未闭合代码块不做语法高亮(闭合后一次性高亮)——
    // 库默认 true 会每 50ms flush 对整个未闭合 fence 全量 rehighlight
    // (shared_render.dart:579),长代码块主线程阻塞掉帧放大抖动。高亮只改
    // 颜色不改字体,不引入行高变化,不影响 golden。
    highlightWhileStreaming: false,
  ),
  // 行内代码:三色必须显式全给。机理修正(原注释与 1.4.1 现实现不符):
  // resolvedStyleSheet 是逐字段 merge(markdown_component.dart:1262-1268),
  // 留空字段由 InlineCodeStyle.resolve 按 ambient ColorScheme 派生
  // (inline_code.dart:150-175),并非"整对象替换 + material_ui 固定浅色
  // fallback 黑字黑底";但留空即随档位漂移,"三色显式全给"纪律仍成立且
  // 必要——显式值随样式表走,两档都稳(2026-11-13 真机事故的现行解法)。
  inlineCode: InlineCodeStyle(
    color: Color(0xFFD4D4D4),
    backgroundColor: Color(0xFF1E2228),
    borderColor: Colors.white12,
  ),
  blockQuote: BlockQuoteStyle(
    barColor: _workAccent,
    backgroundColor: Color(0x147FB8E6),
  ),
  hr: HrStyle(color: Colors.white24),
  latex: LatexStyle(scrollBlockHorizontally: true),
);

/// 浅色档样式表(R6):颜色槽位全部显式给全,不赌库按 ambient scheme 派生;
/// 色值取 PLColors 浅色档(D7)。checkbox 槽不配(checkboxBuilder 自绘,见上),
/// image/script 无颜色语义(script 继承正文),blockSpacing 无色。
final GptMarkdownStyleSheet _workStyleSheetLight = GptMarkdownStyleSheet(
  heading: HeadingStyle(
    textStyle: TextStyle(
      color: PLColors.light().textPrimary,
      fontWeight: FontWeight.w600,
    ),
    dividerColor: PLColors.light().divider,
    dividerThickness: 1.0,
  ),
  table: TableStyle(
    borderColor: PLColors.light().divider,
    borderWidth: 1.0,
    borderRadius: Radius.circular(6),
    cellPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    headerBackground: PLColors.light().tableHeaderBg,
    headerTextStyle: TextStyle(
      fontWeight: FontWeight.w600,
      color: PLColors.light().textPrimary,
    ),
    rowStripeColor: PLColors.light().textPrimary.withValues(alpha: 0.06),
  ),
  codeBlock: CodeBlockStyle(
    backgroundColor: PLColors.light().codeBg,
    borderColor: PLColors.light().codeBorder,
    textColor: PLColors.light().codeText,
    // F3(B4-2·C1):同深色档——流式中未闭合代码块不高亮,消除每 50ms 全量
    // rehighlight 的掉帧源;闭合后一次性高亮。
    highlightWhileStreaming: false,
  ),
  // 行内代码:三色显式全给(同 codeBlock,视觉统一)。
  inlineCode: InlineCodeStyle(
    color: PLColors.light().codeText,
    backgroundColor: PLColors.light().codeBg,
    borderColor: PLColors.light().codeBorder,
  ),
  blockQuote: BlockQuoteStyle(
    barColor: PLColors.light().accent,
    backgroundColor: PLColors.light().accent.withValues(alpha: 0.08),
  ),
  hr: HrStyle(color: PLColors.light().divider),
  link: LinkStyle(
    color: PLColors.light().accent,
    hoverColor: PLColors.light().danger,
  ),
  list: ListStyle(bulletColor: PLColors.light().textSecondary),
  // alert 五类型按语义上色(浅色档显式);important 在 GitHub 风格里是紫色,
  // 项目无紫 token,用 accent 顶位(报备)。
  alert: AlertStyle(
    note: AlertStyle(
      color: PLColors.light().accent,
      backgroundColor: PLColors.light().accent.withValues(alpha: 0.08),
    ),
    tip: AlertStyle(
      color: PLColors.light().success,
      backgroundColor: PLColors.light().success.withValues(alpha: 0.08),
    ),
    important: AlertStyle(
      color: PLColors.light().accent,
      backgroundColor: PLColors.light().accent.withValues(alpha: 0.08),
    ),
    warning: AlertStyle(
      color: PLColors.light().warning,
      backgroundColor: PLColors.light().warning.withValues(alpha: 0.10),
    ),
    caution: AlertStyle(
      color: PLColors.light().danger,
      backgroundColor: PLColors.light().danger.withValues(alpha: 0.08),
    ),
  ),
  highlight: HighlightStyle(
    backgroundColor: PLColors.light().gold.withValues(alpha: 0.22),
    color: PLColors.light().textPrimary,
  ),
  sourceTag: SourceTagStyle(
    backgroundColor: PLColors.light().codeBg,
    textStyle: TextStyle(color: PLColors.light().textSecondary),
  ),
  latex: LatexStyle(
    scrollBlockHorizontally: true,
    textStyle: TextStyle(color: PLColors.light().textPrimary),
  ),
);

/// 按亮度取样式表(双 final 表 + 选择,brief-2 契约 3)。
GptMarkdownStyleSheet _workStyleSheet(Brightness b) =>
    b == Brightness.dark ? _workStyleSheetDark : _workStyleSheetLight;

Widget _workMarkdown(BuildContext context, String text) {
  return Material(
    type: MaterialType.transparency,
    child: GptMarkdown(
      text,
      useDollarSignsForLatex: true, // $...$/$$...$$ 默认关,模型最常用这套语法
      styleSheet: _workStyleSheet(Theme.of(context).brightness),
      // 模型回复里的图片是 Markdown 目标:桌面 DSH 会先把本地路径改写成
      // HTTP URL 再渲染,手机没有那一跳。默认 builder 会把 `C:\...` 交给
      // NetworkImage → 灰色破图;这里接管:远程/data URL 直连,本地路径走
      // WorkStore 的 file_read 回源(见 markdown_image.dart 的判定规则)。
      imageBuilder: (ctx, url, width, height) =>
          _MarkdownImage(url: url, width: width, height: height),
      inlineLatexBuilder: (details) => details.asWidgetSpan(
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          clipBehavior: Clip.hardEdge,
          child: details.defaultWidget(),
        ),
      ),
      checkboxBuilder: _workCheckboxRow,
      radioOptionBuilder: _workRadioRow,
      style: TextStyle(
        fontSize: 15,
        height: 1.45,
        color: Theme.of(context).brightness == Brightness.dark
            ? Colors.white
            : PLColors.light().textPrimary,
      ),
    ),
  );
}

/// Golden 测试用:与气泡内完全相同的渲染配置(_workMarkdown 的测试出口)。
/// 双档由 brightness 参数显式指定(测试环境不走 MaterialApp 主题)。
Widget workMarkdownForTest(String text, Brightness brightness) {
  final b = brightness;
  return Material(
    type: MaterialType.transparency,
    child: GptMarkdown(
      text,
      useDollarSignsForLatex: true,
      styleSheet: _workStyleSheet(b),
      imageBuilder: (ctx, url, width, height) =>
          _MarkdownImage(url: url, width: width, height: height),
      inlineLatexBuilder: (details) => details.asWidgetSpan(
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          clipBehavior: Clip.hardEdge,
          child: details.defaultWidget(),
        ),
      ),
      checkboxBuilder: _workCheckboxRow,
      radioOptionBuilder: _workRadioRow,
      style: TextStyle(
        fontSize: 15,
        height: 1.45,
        color: b == Brightness.dark
            ? Colors.white
            : PLColors.light().textPrimary,
      ),
    ),
  );
}

/// 模型回复里的一张 Markdown 图片。
///
/// 桌面 DSH 在渲染前把本地目标改写成宿主 HTTP URL;手机端没有这一跳,默认
/// `NetworkImage("C:\\...")` 必然失败(盘符被当成 scheme)并落到灰色破图。
/// 这里按 [resolveMarkdownImageTarget] 的分类分流:
/// - remote → Image.network(data: 之外的 URL 原样);
/// - data   → Image.memory;
/// - local  → WorkStore.file_read 回源(按会话 cwd 做 containment);
/// - 其余   → 可重试占位(路径越界/不存在/非图片/过大都会走到这里)。
class _MarkdownImage extends StatefulWidget {
  const _MarkdownImage({required this.url, this.width, this.height});

  final String url;
  final double? width;
  final double? height;

  @override
  State<_MarkdownImage> createState() => _MarkdownImageState();
}

class _MarkdownImageState extends State<_MarkdownImage> {
  late MarkdownImageTarget _target;
  Future<Uint8List?>? _future;

  WorkStore get _store => WorkStore.instance;

  @override
  void initState() {
    super.initState();
    _target = resolveMarkdownImageTarget(widget.url);
    if (_target.kind == MarkdownImageKind.local) _startFetch();
  }

  @override
  void didUpdateWidget(covariant _MarkdownImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      _target = resolveMarkdownImageTarget(widget.url);
      _future = null;
      if (_target.kind == MarkdownImageKind.local) _startFetch();
    }
  }

  void _startFetch() {
    _future = _store.resolveMarkdownImageBytes(_target.value);
  }

  void _retry() {
    _store.retryMarkdownImage(_target.value);
    setState(_startFetch);
  }

  double get _maxWidth => MediaQuery.sizeOf(context).width - 80;

  /// 点开全屏查看（缩放 + 保存到相册）。
  void _openViewer({Uint8List? bytes, String? networkUrl}) {
    final name = _target.kind == MarkdownImageKind.local
        ? _target.value.split('/').last
        : null;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (_) => WorkImageViewerPage(
          bytes: bytes,
          networkUrl: networkUrl,
          title: name,
        ),
      ),
    );
  }

  Widget _image(Uint8List bytes) {
    final constrained = ConstrainedBox(
      constraints: BoxConstraints(maxWidth: _maxWidth),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _openViewer(bytes: bytes),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: Image.memory(
            bytes,
            width: widget.width,
            height: widget.height,
            fit: BoxFit.contain,
            gaplessPlayback: true,
            // 4K 摘要图不该按原始像素解码进内存;1600 已足够手机阅读。
            cacheWidth: widget.width == null ? 1600 : null,
            errorBuilder: (_, __, ___) => _placeholder('图片格式不支持', retry: null),
          ),
        ),
      ),
    );
    return constrained;
  }

  Widget _placeholder(
    String message, {
    VoidCallback? retry,
    bool loading = false,
  }) {
    final w = widget.width ?? 220.0;
    final h = widget.height ?? 140.0;
    return Container(
      width: w.clamp(0.0, _maxWidth),
      height: h,
      decoration: BoxDecoration(
        color: PLColors.of(context).containerBg,
        borderRadius: BorderRadius.circular(8),
      ),
      alignment: Alignment.center,
      child: loading
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.image_not_supported_outlined,
                  size: 22,
                  color: PLColors.of(context).textDisabled,
                ),
                const SizedBox(height: 6),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: Text(
                    message,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 12,
                      color: PLColors.of(context).textTertiary,
                    ),
                  ),
                ),
                if (retry != null) ...[
                  const SizedBox(height: 4),
                  TextButton(
                    onPressed: retry,
                    style: TextButton.styleFrom(
                      minimumSize: const Size(0, 28),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: const Text('重试', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ],
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    switch (_target.kind) {
      case MarkdownImageKind.invalid:
        return _placeholder('无法识别的图片地址');
      case MarkdownImageKind.remote:
        return ConstrainedBox(
          constraints: BoxConstraints(maxWidth: _maxWidth),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _openViewer(networkUrl: _target.value),
            child: Image.network(
              _target.value,
              width: widget.width,
              height: widget.height,
              fit: BoxFit.contain,
              errorBuilder: (_, __, ___) => _placeholder('图片加载失败'),
            ),
          ),
        );
      case MarkdownImageKind.data:
        final bytes = Uri.tryParse(_target.value)?.data?.contentAsBytes();
        if (bytes == null || bytes.isEmpty) return _placeholder('无法解析内联图片');
        return _image(bytes);
      case MarkdownImageKind.local:
        return FutureBuilder<Uint8List?>(
          future: _future,
          builder: (ctx, snap) {
            if (snap.connectionState != ConnectionState.done) {
              return _placeholder('', loading: true);
            }
            final bytes = snap.data;
            if (bytes == null || bytes.isEmpty) {
              return _placeholder('图片不可用', retry: _retry);
            }
            return _image(bytes);
          },
        );
    }
  }
}

// ── R1-R4 视口交互·可测纯函数与共享常量(work_interaction_test 消费)────────────
// 与 widget 解耦的判定/布局/映射逻辑抽在这里,方便单测;widget 层只做接线。

/// R2/C3:共享贴底判定阈值。reverse 语义 pixels≈0 = 视觉底部(最新端)。
/// R1 补偿窗口、R2 模式、R3 短对话隐藏共用同一个 epsilon(C3)。
const double kWorkBottomEpsilon = 2.0;

/// F6(a):最旧端 'history-end' 行('已到最早记录')的固定估算高度。该行是
/// itemCount 尾槽(无 _MeasuredRow 高度缓存),参与 estimateJumpPixels 时用
/// 常数估计:11px 字号单行 + EdgeInsets.symmetric(vertical:10) 两倍 padding
/// ≈ 15 + 20 + 行高 leading ≈ 48px(实测级近似,只用于跳转估计,不影响布局)。
const double kWorkHistoryEndRowEst = 48.0;

/// R2/D2(C14):底部模式退出判定——用户拖动(dragDetails != null)或用户滚动
/// 方向非 idle(UserScrollNotification.direction)即退出,无位移阈值。
/// 禁 pixels 阈值:R3 拖动 jumpTo 无 dragDetails 不得污染;键盘零耦合——
/// 代码无键盘写视口实现(F11 改写:旧"键盘 clamp"实现三轮前已删),键盘
/// 挤压视口由 SDK 按 metrics 自动修正 pixels,不产生用户意图信号。SDK 无
/// dragDelta 字段(C14 裁决),不存在。
bool workShouldExitBottomMode(ScrollNotification n) {
  if (n is ScrollUpdateNotification && n.dragDetails != null) return true;
  return n is UserScrollNotification && n.direction != ScrollDirection.idle;
}

/// F1/B1:底部模式恢复判定——与 workShouldExitBottomMode 对称的入边(贴底
/// 即"视觉底部 = 底部模式")。两条恢复分支:(a) 拖动中贴底(ScrollUpdate 且
/// dragDetails != null,手指未松已到底);(b) 滚动结束停在底(ScrollEnd,
/// 覆盖惯性滚动收敛/程序滚动结束,含 R1 交接帧负 dH 把 pixels 拉进 epsilon
/// 与键盘 metrics 修正贴底(F11:代码无键盘写视口实现,SDK 自动修正)
/// ——语义上视口停在视觉底即底部模式)。联防(勘察
/// bugfix2-vis 1.3 已核):R3 定位条拖动不产生 ListView 的 ScrollNotification;
/// jumpTo/animateTo 无 dragDetails、跳中间不经过贴底;R3 跳底时
/// _railJumpToTick 本就置 true(恢复幂等);loadOlder 判定在 maxScrollExtent
/// 端(最旧端,pixels 大端)与本判定(最新端,pixels<=epsilon)条件互斥。
bool workShouldRestoreBottomMode(ScrollNotification n, double pixels) {
  if (pixels > kWorkBottomEpsilon) return false;
  if (n is ScrollUpdateNotification && n.dragDetails != null) return true;
  return n is ScrollEndNotification;
}

/// R3:均匀刻度布局(用户拍板:显示均匀,魅族字母条式——每回合等高,不按
/// 内容高度加权)。railH 为定位条可用高,每颗 t_i = railH / n;均匀分布下
/// 总高恒等于 railH,无压缩分支。密度保护:每颗低于 4px(不可点)时从最旧端
/// 截断,保最新端(流式行/最新消息)可达。
List<double> layoutRailTicks(List<double> rawHeights, double railH) {
  final n = rawHeights.length;
  if (n == 0 || railH <= 0) return const <double>[];
  const minTick = 4.0;
  final maxCount = (railH / minTick).floor();
  if (maxCount >= 1 && maxCount < n) {
    // 物理极限截断:几何按截断后数目均匀铺满 railH;调用方对 keys 同步
    // 丢弃最旧端(保最新端可达)。
    return List<double>.filled(maxCount, railH / maxCount);
  }
  return List<double>.filled(n, railH / n);
}

/// R3:定位条拖动 y(0 = 视觉顶 = 最旧端)→ 命中的刻度 index(0 = 最旧刻度)。
int railTickIndexAtY(List<double> ticks, double y) {
  if (ticks.isEmpty) return -1;
  var acc = 0.0;
  for (var i = 0; i < ticks.length; i++) {
    acc += ticks[i];
    if (y < acc - 1e-6) return i;
  }
  return ticks.length - 1;
}

// ── R3 定位条贴边侧(左/右可配置)· 几何纯函数 ───────────────────────────────
// 定位条此前是三处物理右侧硬编码(命中层 right / _RailPainter 右对齐刻度 /
// 气泡 right)。侧别抽成纯函数 + 偏好(core/api.dart 的 LensStore.workRailSide),
// 几何全部由「侧 + 系统手势带」推导;方向语义仍是物理 left/right(不用
// PositionedDirectional:用户选的是屏幕左/右,RTL 下不得左右互换)。

/// 右侧命中带宽度(44dp,与旧 right:20 的 20..64 带宽一致,零回归)。
const double kWorkRailHitWidth = 44;

/// 左侧命中带宽度:36dp(复核修正,verdict rail correction 3)。44dp 会完整压在
/// 正文起始列上(列表 horizontal padding 10 + 气泡 padding 14,助手气泡左缘
/// ≈10),从文字上开始竖滑被定位条认领的概率明显高于右侧(右侧多数压在中国
/// 用户气泡右对齐后的空白)。收窄到 36dp 并内缩到 32dp 后,列表左缘
/// [10, 32) 仍是纯滚动区(不越界抢竖直滑动)。
const double kWorkRailLeftHitWidth = 36;

/// 左侧最小内缩:32dp 起步(verdict rail correction 2——不能把 24 当成"已避让"。
/// Android 的 MediaQuery.systemGestureInsets 在部分机型/系统版本可能为 0,24dp
/// 直接落在系统返回手势带内)。真机实测大于该值时按 max(32, insets.left + 8)
/// 继续内移。真机验收项:正文左缘区域(列表左缘 → 命中带左缘)竖直滑动必须
/// 滚动列表,不得被定位条认领。
const double kWorkRailMinInset = 32;

/// 系统手势带与命中带之间保留的缝(MediaQuery.systemGestureInsets.left + 本值)。
/// Flutter 无 SystemGestureExclusionRects API(SDK 3.47 检索无匹配),只能内缩避让。
const double kWorkRailGestureGap = 8;

/// 气泡与命中带外缘的间距(右 72 = 20 + 44 + 8;左 76 = 32 + 36 + 8,与旧左值同)。
const double kWorkRailBubbleGap = 8;

/// 侧别偏好 → 是否贴左(未知值按默认左;LensStore.workRailSide 已做白名单,
/// 这里再兜一次便于纯函数单测)。
bool workRailOnLeft(String side) => side != LensStore.workRailSideRight;

/// 命中带宽度按侧别取值:左侧收窄到 36(少压正文起始列),右侧维持旧 44。
double workRailHitWidthFor(bool onLeft) =>
    onLeft ? kWorkRailLeftHitWidth : kWorkRailHitWidth;

/// 命中带距贴边侧的内缩:右侧维持旧值 20(零回归);左侧避让系统手势带
/// max(32, systemGestureInsets.left + 8)。
double workRailInsetFor({
  required bool onLeft,
  required EdgeInsets systemGestureInsets,
}) {
  if (!onLeft) return 20.0;
  return math.max(
    kWorkRailMinInset,
    systemGestureInsets.left + kWorkRailGestureGap,
  );
}

/// 气泡锚点(距贴边侧):命中带外缘 + 8。右 20+44+8=72(旧值逐字节相同);
/// 左 32+36+8=76。
double workRailBubbleAnchorFor(
  double railInset, {
  double hitWidth = kWorkRailHitWidth,
}) => railInset + hitWidth + kWorkRailBubbleGap;

/// 气泡最大宽:240 上限,且不得越过列表区(单边 Positioned 的子约束宽无界,
/// 只靠 maxWidth 自限时窄屏会被 Stack 的 Clip.hardEdge 硬裁)。下限 80 防负宽。
double workRailBubbleMaxWidth(double listWidth, double anchor) =>
    math.max(80.0, math.min(240.0, listWidth - anchor - 12));

/// 该行是否是 `/compact` 压缩标记行。双路判据:
/// - host 的 `command/run` 带 `commandName`(正常路径);
/// - 只有 `command/done`、run 已滑出分页窗口时,commandName 为空,靠
///   work_store 为 compact 追加的「已压缩对话」文案兜底(见 command/done 分支)。
/// 数值/文案任一命中即认——宁可多裁一颗刻度,也不要因判据缺口让定位条继续增长。
bool workRailIsCompactionRow(WorkItem it) {
  if (it.kind != 'command') return false;
  if (it.commandName == 'compact') return true;
  final text = it.commandText;
  return text != null && text.contains('已压缩对话');
}

/// 定位条应覆盖的 items 起点下标:最后一个压缩标记行本身起算(含该行),
/// 之前的历史不再生成刻度。找不到 compression 行时返回 0(全量照旧)。
///
/// 只影响刻度/气泡的可达范围,不影响正文本体:压缩前的回合仍留在 items 里
/// 可自由滚动,只是不再占用定位条位置——这正是"避免随反复压缩无限增长"的
/// 目的。跳转寻址走 tick 的 seq/key,与下标无关,因此裁剪不会破坏点击定位。
int workRailCompactedStartIndex(List<WorkItem> items) {
  for (var i = items.length - 1; i >= 0; i--) {
    if (workRailIsCompactionRow(items[i])) return i;
  }
  return 0;
}

/// F3/B2a:刻度回合归组(方案 A 前向切分)——items(最旧→最新,work_store
/// _refold 保序)按"用户动作行"切为回合,每回合一颗刻度 (高度和, 锚行 key,
/// 锚行 seq)。规则:遇 kind=='user'||'command'(pending/optimistic 行同 kind,
/// 天然覆盖)为回合起点;其后所有行(turnwrap/answer 裸行/loose tool/note/
/// context)归当前回合直到下一个起点;连发多条用户动作行合并为同一回合
/// (回合尚未收到任何非起点行 = "进行中",新起点并入而非新开);头部无起点
/// 的遗留段(分页窗口最旧端,turn/start 已出窗的 loose/wrapper 行)自成首颗,
/// 锚行取该段第一行(锚行必在 items 内,寻址天然命中)。流式行(__streaming__)
/// 高度归最后一个回合;items 为空的纯流式首帧单独成颗(锚 key 保留
/// '__streaming__',seq=-1,跳转/气泡特判路径与旧行为一致)。heightOf 由调用方
/// 注入(逐行高度缓存 + 均值估计),流式行同样经它取值。
///
/// F7(B4-1)拍板:第三个分量 = 回合锚行 seq(WorkItem.seq,durable 行稳定,
/// work_store 的 'kN' 连号 key 每次 _refold 从 0 重编、loadOlder 头部插入后
/// 旧 key 会漂移命中另一行)。seq<0(pending/echo 合并行/头部遗留段段首行)
/// 由调用方回退 key 寻址兜底。
List<(double, String, int)> workRailTurnGroups(
  List<WorkItem> items,
  String streaming,
  double Function(String key) heightOf,
) {
  final groups = <(double, String, int)>[];
  var sum = 0.0;
  String? anchor; // 当前回合锚行 key(起点行;头部遗留段取段首行)
  int anchorSeq = -1; // F7:当前回合锚行 seq(WorkItem.seq ?? -1)
  var hasContent = false; // 当前回合是否已收非起点行(回复/工具/叙述)
  void flush() {
    // 局部快照判空:anchor 被 flush 闭包捕获写入,flow analysis 不提升
    // (捕获可变变量),直接 groups.add((sum, anchor)) 会报 String? → String。
    final a = anchor;
    if (a != null) groups.add((sum, a, anchorSeq));
    sum = 0.0;
    anchor = null;
    anchorSeq = -1;
    hasContent = false;
  }

  for (final it in items) {
    final h = heightOf(it.key);
    final isStart = it.kind == 'user' || it.kind == 'command';
    if (isStart && anchor != null && hasContent) {
      flush(); // 有内容的回合遇新起点 → 封口开新回合
    }
    if (anchor == null) {
      anchor = it.key; // 首颗锚行(含头部遗留段:锚取段首行)
      anchorSeq =
          it.seq ?? -1; // F7:锚行 seq(pending/synthetic 行为 -1 → 调用方 key 兜底)
    }
    if (!isStart) hasContent = true;
    sum += h;
  }
  flush();
  if (streaming.isNotEmpty) {
    final sh = heightOf('__streaming__');
    if (groups.isNotEmpty) {
      final last = groups.last;
      groups[groups.length - 1] = (last.$1 + sh, last.$2, last.$3);
    } else {
      groups.add((sh, '__streaming__', -1)); // F7:纯流式特例无 seq,走 key 特判路径
    }
  }
  return groups;
}

/// R3:气泡摘要截断——首行 + 开头约 80 字。
String workRailClampSummary(String s) {
  final first = s.split('\n').first.trim();
  if (first.isEmpty) return '（空消息）';
  return first.length <= 80 ? first : '${first.substring(0, 80)}…';
}

/// R3/D4:目标 WorkItem 的定位条摘要。turnGroup = 组内首条消息摘要(无消息
/// 时退首个工具行/状态);工具行 = "工具调用:<工具名/首行>";其余 = 首行文本。
String workRailSummaryFor(WorkItem it) {
  if (it.kind == 'turnGroup') {
    final g = it.group;
    if (g == null) return '回合记录';
    for (final n in g.notes) {
      if (n.text.isNotEmpty) return workRailClampSummary(n.text);
    }
    // 答案提升(promote)后组内 notes 会被清空,正文已搬进 g.answer(组外顶层
    // assistant 行)——不兜这一层,气泡摘要会退化成"工具调用:ask_user_question"。
    for (final a in g.answer) {
      if (a.text.isNotEmpty) return workRailClampSummary(a.text);
    }
    if (g.toolRows.isNotEmpty) {
      return '工具调用：${g.toolRows.first.toolName ?? '(unnamed)'}';
    }
    return (g.open) ? '执行中…' : '已完成回合';
  }
  if (it.kind == 'tool') {
    final name = it.toolName ?? '';
    final line = name.isNotEmpty
        ? name
        : (it.text.isNotEmpty ? it.text : (it.resultText ?? '(unnamed)'))
              .split('\n')
              .first;
    return '工具调用：$line';
  }
  if (it.kind == 'command') {
    return workRailClampSummary(
      it.text.isNotEmpty ? it.text : (it.commandName ?? '/命令'),
    );
  }
  return workRailClampSummary(it.text);
}

/// R3/D4:流式行刻度的摘要 = streamingText 首行。
String workRailStreamingSummary(String streaming) =>
    workRailClampSummary(streaming);

/// R3/D5:跳转目标"顶对齐视口顶(16px 边距)"的 pixels 估计。builderHeights
/// 为 builder 序(index 0 = offset 0 端 = 视觉底/最新)行高估计;reverse 语义
/// 行的视觉顶 = 该行 offset 区间上端。返回值已被 clamp 进 [0, maxScrollExtent]。
///
/// F6(b) 修正依据:ListView padding 是 `EdgeInsets.symmetric(vertical: 8)`
/// (work_screen.dart build 内),offset 0 端与最旧端各 8px——原实现 listPadding
/// 只按 offset 0 端单侧计入,最旧端 padding 系统性漏算 8px,跳转目标恒偏小。
double estimateJumpPixels({
  required List<double> builderHeights,
  required int targetBuilderIndex,
  required double viewportExtent,
  required double maxScrollExtent,
  double listPadding = 8,
  double topMargin = 16,
  double farEndPadding = 8, // F6(b):最旧端(vertical:8)顶部端 padding
}) {
  if (builderHeights.isEmpty || viewportExtent <= 0) return 0;
  final idx = targetBuilderIndex.clamp(0, builderHeights.length - 1);
  var endOffset = listPadding;
  for (var j = 0; j <= idx; j++) {
    endOffset += builderHeights[j];
  }
  endOffset += farEndPadding; // F6(b):顶部端 padding 计入
  final target = endOffset - viewportExtent + topMargin;
  return target.clamp(0.0, math.max(0.0, maxScrollExtent));
}

/// F10(B4-4 拍板):折叠锚定补偿的目标 pixels——单分支"钉回点击行"。
/// reverse 语义 dy = 被点击行顶缘相对视口顶的视觉距离,toggle 改变内容高度
/// ΔH 后行顶缘移动 Δdy = dyAfter − dyBefore;把行钉回原位需
/// pixels += (dyBefore − dyAfter)(展开 Δdy=−H → pixels+H,组与旧端钉回原
/// 位、更新端视觉下移 H=推开;收起对称收回),与 R1 流式补偿同一公式族
/// (fold 报告 §1.3 验算通过,方向没算反)。clamp 进 [0, maxScrollExtent]:
/// 上界 = 收起时更新端内容不足以填满视口,点击行物理上钉不回,贴底是唯一
/// 正确解(Flutter 默认行为同);下界 = 0(不能滚过最新端)。maxScrollExtent
/// 防负与 estimateJumpPixels 同款。no-op 判定(|target−pixels|>0.5 才写)
/// 与 G7(a) 阈值放弃判定(clamp 截断量 > 视口高时放弃 jumpTo,workAnchored-
/// JumpAbandon,maxScrollExtent 是 dead reckoning 估计,fold2 §1.2)均由
/// 调用方处理,本函数只算目标(签名与语义自 B4-4 起不变,㉖-㉙ 单测不回退)。
double workAnchoredJumpTarget({
  required double pixels,
  required double dyBefore,
  required double dyAfter,
  required double maxScrollExtent,
}) {
  final target = pixels + (dyBefore - dyAfter);
  return target.clamp(0.0, math.max(0.0, maxScrollExtent));
}

/// G7(a)(B5-4 拍板): 阈值放弃判定——clamp 截断量(|p2_target − p2_clamped|)
/// 超过视口高时放弃 jumpTo。钉不回 = 物理不可能:maxScrollExtent 是 SliverList
/// 的 dead reckoning 估计(fold2 §1.2),大截断意味着估计失真或补偿量虚增,
/// 硬 jumpTo 会瞬移最旧端(SliverList 从 index 0 全量 walk 白屏 + loadOlder
/// 误触头插历史,fold2 §1.4-§1.5)。小截断(≤ 视口)保留 F10 贴边语义(收起时
/// 更新端内容不足以填满视口,贴底是唯一正确解)。判定抽纯函数供单测直测
/// (G10 丙组);调用方 = _runAnchoredToggle 的 postFrame 补偿段。
bool workAnchoredJumpAbandon({
  required double p2Target,
  required double p2Clamped,
  required double viewportDimension,
}) => (p2Target - p2Clamped).abs() > viewportDimension;

/// fold2 §2.2: SelectableText 排版宽比可见宽少 3px(RenderEditable 的
/// _caretMargin = _kCaretGap 1.0 + cursorWidth 2.0,editable.dart:25/2275-2285)。
/// 预排宽度按 textWidth − 24 再减本值,跨行边界不再差一整行。
const double kWorkSelectableTextCaretMargin = 3.0;

/// G8/B5-3 修订(展开首帧残差修复):预补偿允许的 pixels 上界。
/// 旧实现一律 clamp 到「toggle 前」的 maxScrollExtent——短会话(内容 ≤ 视口,
/// max=0)展开向预补偿被整段截断成 no-op,首帧残差 = 整段 ΔH(数百 px)再靠
/// postFrame 补,即"抖一下"。展开向改用内容高度估计推算新 max:
/// estimatedContentHeight(展开前内容总高)+ hEst − 视口高 = 展开后可滚量,
/// 与旧 max 取大(估计失真时旧 max 兜底)。收起向语义不变(maxScrollExtent
/// 单调不增,仍以旧 max 为上界)。结果下界 0。
double workAnchoredPreCompUpper({
  required bool expanding,
  required double maxScrollExtent,
  required double hEst,
  required double estimatedContentHeight,
  required double viewportDimension,
}) {
  if (!expanding) return maxScrollExtent;
  final contentAfter = estimatedContentHeight + hEst - viewportDimension;
  return math.max(maxScrollExtent, math.max(0.0, contentAfter));
}

/// fold 单次写点判定:postFrame 校正与当前 pixels 的差超过死区才写,避免亚像素
/// 二次写点造成的末帧微跳。G7(a) 阈值放弃与 F10 钉回公式本身不变。
bool workAnchorNeedsCorrection({
  required double p2,
  required double pixels,
  double deadZone = 1.0,
}) => (p2 - pixels).abs() > deadZone;

/// G8(B5-3): 折叠工具行折叠态高度缺省值(任务书拍板 ~30px;调用方优先吃
/// _itemHeights 实测值,本常数只兜未物化行)。
const double kWorkToolRowCollapsedEst = 30.0;

/// G8(B5-3): TextPainter 预排辅助——按真实渲染同款 style/宽度/maxLines 排版
/// 取高(预排与渲染走同一字体解析器,高度一致;测试环境 Ahem 同样自洽)。
/// 空文本按 0 高返回(渲染 Text('') 高为 0,属精确值而非失败);宽度非法或
/// 排版异常返回 null(调用方退化为现状一帧,postFrame 校正兜底)。顶层函数:
/// 预排纯函数与 _ChatViewState._anchoredPreEstimate 共用。
double? _workPaintTextHeight(
  String text,
  TextStyle style,
  double maxWidth,
  TextScaler textScaler, {
  int? maxLines,
}) {
  if (maxWidth <= 0) return null;
  if (text.isEmpty) return 0.0;
  try {
    final tp = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
      maxLines: maxLines,
      textScaler: textScaler,
    )..layout(minWidth: 0, maxWidth: maxWidth);
    final h = tp.height;
    tp.dispose();
    return h;
  } catch (_) {
    return null; // G8: 预排失败退化为现状
  }
}

/// G8(B5-3): _ToolRow 展开区高度预排(拍板:monospace 12px height 1.35 无
/// maxLines 精确可预排)。结构与 _ToolRow build 展开分支的 Container
/// (padding fromLTRB(12,4,12,10))逐项对齐:args 非空 = 11px 标签 + 12px
/// monospace 预排;result 非空 = 6px 间隔 + 同款;textWidth = 行宽 − 24
/// (水平 padding 12×2)。返回 null = 预排失败(宽度非法),调用方退化现状。
/// fold 修订:labelStyle/bodyStyle 可传「真实生效样式」(DefaultTextStyle.merge
/// 后,含 height 1.43 等),默认值保持旧 const → 既有单测期望不变。
double? workToolRowExpandHeight({
  required String? argsText,
  required String? resultText,
  required double textWidth,
  required TextScaler textScaler,
  TextStyle labelStyle = const TextStyle(fontSize: 11),
  TextStyle bodyStyle = const TextStyle(
    fontSize: 12,
    fontFamily: 'monospace',
    height: 1.35,
  ),
}) {
  final label = labelStyle;
  final mono = bodyStyle;
  var h = 14.0; // 展开 Container padding 垂直 4+10
  if (argsText != null && argsText.isNotEmpty) {
    final labelH = _workPaintTextHeight('参数', label, textWidth, textScaler);
    final bodyH = _workPaintTextHeight(argsText, mono, textWidth, textScaler);
    if (labelH == null || bodyH == null) return null;
    h += labelH + bodyH;
  }
  if (resultText != null && resultText.isNotEmpty) {
    final labelH = _workPaintTextHeight('结果', label, textWidth, textScaler);
    final bodyH = _workPaintTextHeight(resultText, mono, textWidth, textScaler);
    if (labelH == null || bodyH == null) return null;
    h += 6.0 + labelH + bodyH;
  }
  return h;
}

/// fold 修订: _ToolRow 折叠态高度精确值——旧实现组内工具行只吃
/// _itemHeights(仅列表顶层 _MeasuredRow 上报,组内行从不被测量)→ 常数 30
/// 系统性少算 ~4.6px/行。结构: margin vertical 1×2 + Padding vertical 7×2
/// + max(icon 15, 名称行高, 状态行高)。名称/状态单行(maxLines:1),排版宽用
/// 大值即可得单行高;任一预排失败返回 null(调用方退 kWorkToolRowCollapsedEst)。
double? workToolRowCollapsedHeight({
  required String toolName,
  required String stateLabel,
  required TextStyle nameStyle,
  required TextStyle stateStyle,
  required TextScaler textScaler,
}) {
  final nameH = _workPaintTextHeight(
    toolName,
    nameStyle,
    10000.0,
    textScaler,
    maxLines: 1,
  );
  final stateH = _workPaintTextHeight(
    stateLabel,
    stateStyle,
    10000.0,
    textScaler,
    maxLines: 1,
  );
  if (nameH == null || stateH == null) return null;
  return 2.0 + 14.0 + math.max(15.0, math.max(nameH, stateH));
}

/// G8(B5-3): _TurnGroupRow 展开区高度预排(拍板:FileEditsCard 结构常数 +
/// notes 12px height 1.4 不限行 + toolRows 折叠态,全部可预排/常数)。
/// 展开态语义:用户主动展开即为看全文——notes(正文)完整渲染无行数上限
/// (null),折叠摘要由组头单行承担;reasoning(思维链)放宽到 maxLines:200
/// 作极端超长护栏。预排公式与 _TurnGroupRow 展开分支严格同款,否则折叠/
/// 滚动锚点会错位。
/// 结构与 _TurnGroupRow build 展开分支逐项对齐:colWidth = 组宽 − border 1×2;
/// toolRows 区 Padding(8,0,8,8) 恒在;notes 各占 Padding(12,2,12,2) 4px +
/// 12px 预排(maxLines: null 不限行,展开态完整渲染);toolRowHeight 回调由调用方提供(优先
/// _itemHeights 实测,缺省 kWorkToolRowCollapsedEst,与拍板 ~30px 对齐);
/// fileEdits 非空 = _FileEditsCard 结构展开(头行/文件行/二级按钮,单行高度
/// 同款 TextPainter 预排)。返回 null = 预排失败。
/// 需求3:思考小节纳入公式——reasoningTexts 各占 Padding(12,2,12,2) 4px +
/// 12px 预排(maxLines:200 与渲染同款);「思考 N 段」标签行 = Padding(12,6,12,2) 8px +
/// 11px 单行预排(仅 reasoningTexts 非空);「工具调用 N 次」标签行同款
/// (仅 toolRowCount>0)。labelStyle 默认值保持旧 const → 既有单测期望经
/// 显式传参更新后仍可复算。
double? workTurnGroupExpandHeight({
  required List<String> noteTexts,
  required int fileEditCount,
  required int toolRowCount,
  required double colWidth,
  required TextScaler textScaler,
  required double Function(int index) toolRowHeight,
  List<String> reasoningTexts = const [],
  // fold 修订:可选「真实生效样式」(调用方传入 DefaultTextStyle.merge 结果,
  // 含 theme 的 height 1.43 等);默认值保持旧 const → 既有单测期望不变。
  TextStyle noteStyle = const TextStyle(fontSize: 12, height: 1.4),
  TextStyle labelStyle = const TextStyle(fontSize: 11),
  TextStyle headerStyle = const TextStyle(fontSize: 12),
  TextStyle fileRowStyle = const TextStyle(
    fontSize: 12,
    fontFamily: 'monospace',
  ),
  TextStyle buttonStyle = const TextStyle(fontSize: 11),
}) {
  if (colWidth <= 0) return null;
  try {
    var h = 8.0; // toolRows 区 Padding fromLTRB(8,0,8,8) 恒在(无 tool 行也在)
    // 需求3:思考小节(标签行 + 段)——置于 notes 之前,与 _TurnGroupRow 展开
    // 分支顺序一致。
    if (reasoningTexts.isNotEmpty) {
      final lblH = _workPaintTextHeight(
        '思考 ${reasoningTexts.length} 段',
        labelStyle,
        colWidth - 24,
        textScaler,
        maxLines: 1,
      );
      if (lblH == null) return null;
      h += 6.0 + lblH + 2.0; // Padding fromLTRB(12,6,12,2) 垂直 6+2
      for (final t in reasoningTexts) {
        // 展开态:reasoning 放宽到 200 行(与渲染同款),防极端超长思维链卡死列表。
        final bodyH = _workPaintTextHeight(
          t,
          noteStyle,
          colWidth - 24,
          textScaler,
          maxLines: 200,
        );
        if (bodyH == null) return null;
        h += 4.0 + bodyH;
      }
    }
    for (final t in noteTexts) {
      // 展开态:notes(正文)不限行(maxLines: null 与渲染同款)——展开即看全文,
      // 折叠摘要由组头承担。
      final bodyH = _workPaintTextHeight(
        t,
        noteStyle,
        colWidth - 24,
        textScaler,
        maxLines: null,
      ); // 水平 padding 12×2
      if (bodyH == null) return null;
      h += 4.0 + bodyH;
    }
    // 需求3:「工具调用 N 次」小节标签(仅 toolRows 非空)。
    if (toolRowCount > 0) {
      final lblH = _workPaintTextHeight(
        '工具调用 $toolRowCount 次',
        labelStyle,
        colWidth - 24,
        textScaler,
        maxLines: 1,
      );
      if (lblH == null) return null;
      h += 6.0 + lblH + 2.0;
    }
    for (var i = 0; i < toolRowCount; i++) {
      final th = toolRowHeight(i);
      if (th < 0 || th.isNaN) return null;
      h += th;
    }
    if (fileEditCount > 0) {
      // _FileEditsCard(Container padding h10 v8 + border 1):头行 =
      // max(icon 14, '已编辑 N 个文件' 12px 行高);SizedBox 4;min(4, count)
      // 文件行(各 Padding vertical 2×2 + 12px monospace 单行);count>4 时
      // 二级按钮(Padding top 4 + max(11px 行高, icon 14))。
      final cardW = colWidth - 16; // 外层 Padding fromLTRB(8,0,8,4) 水平 8×2
      if (cardW <= 0) return null;
      // fold 修订:卡片内容宽 = cardW − 22(padding 10×2 + border 1×2),旧实现
      // 用 cardW 系统性多算 22px,头行文案临界折行时预排少算一整行。
      final innerW = cardW - 22;
      if (innerW <= 0) return null;
      final headH = _workPaintTextHeight(
        '已编辑 $fileEditCount 个文件',
        headerStyle,
        innerW,
        textScaler,
      );
      if (headH == null) return null;
      var card = 16.0 + math.max(14.0, headH) + 4.0;
      final rowH = _workPaintTextHeight(
        'M',
        fileRowStyle,
        innerW,
        textScaler,
        maxLines: 1,
      );
      if (rowH == null) return null;
      final shown = fileEditCount < 4 ? fileEditCount : 4;
      card += shown * (4.0 + rowH);
      if (fileEditCount > 4) {
        final btnH = _workPaintTextHeight(
          '全部 $fileEditCount 个文件',
          buttonStyle,
          innerW,
          textScaler,
          maxLines: 1,
        );
        if (btnH == null) return null;
        card += 4.0 + math.max(14.0, btnH);
      }
      card += 2.0; // border 1×2
      h += card + 4.0; // 外层 Padding 下 4
    }
    return h;
  } catch (_) {
    return null; // G8: 预排失败退化为现状
  }
}

/// G6(c)(B5-2·escalation 2 拍板【做】): 逐行高度缓存稳定键——治 E1(高度缓存
/// 高频全清)。durable 行 `s<seq>`(WorkItem.seq 每会话单调,与 F7 寻址同源);
/// turnwrap('turnwrap-t*')/command('cmd-*')/pending('pending-*') 在 work_store
/// 本就稳定(或短命自洽)照用;'__streaming__' 特判键由 R1 补偿回调维护,不经
/// 此处。旧 'kN' 连号键(nk() 每次 _refold 从 0 重编)必须彻底移除:换代不清表
/// 后,同一 kN 键会先后落到两代不同行上("同 key 不同行"错位源)。seq<0 的
/// live echo 行无稳定标识可派生,以换代代号 gen 作命名空间隔离(`e<gen>-<key>`):
/// 同代内键唯一,换代即灭(_invalidateHeightsIfNeeded 清 'e' 前缀),跨代永不
/// 串行。纯函数,单测直测(work_interaction_test G10 乙组)。
String workRowHeightKey(WorkItem it, int gen) {
  final k = it.key;
  if (k.startsWith('turnwrap-') ||
      k.startsWith('cmd-') ||
      k.startsWith('pending-')) {
    return k;
  }
  final seq = it.seq;
  if (seq != null && seq >= 0) return 's$seq';
  return 'e$gen-$k';
}

/// G6(b)(B5-2·escalation 3 拍板:剔除而非中位数): est 均值估计——剔除
/// '__streaming__'(流式行可达数千 px)与 >3× 均值的离群行(折叠展开大行),
/// 消除 E2(未物化行系统性高估 + 均值随缓存内容漂移)。两处消费点
/// (_railRawKeys/_railJumpTargetFor)同源本函数。纯函数,单测直测。
double workRailHeightsEstimate(Map<String, double> heights) {
  var sum = 0.0;
  var n = 0;
  heights.forEach((key, h) {
    if (h > 0 && key != '__streaming__') {
      sum += h;
      n++;
    }
  });
  if (n == 0) return 80.0; // 全空回缺省(与旧实现一致)
  final raw = sum / n;
  var sum2 = 0.0;
  var n2 = 0;
  heights.forEach((key, h) {
    if (h > 0 && key != '__streaming__' && h <= raw * 3) {
      sum2 += h;
      n2++;
    }
  });
  if (n2 == 0) return raw; // 防御分支(正值全表数学上不可达全离群),退一次均值
  return sum2 / n2;
}

/// R4:锚定开关签名——headContext 为折叠条头(视觉顶部)的 context,
/// toggle 为展开/收起状态切换动作。_ChatViewState 提供实现,三件套消费。
typedef WorkAnchoredToggle = void Function(
  BuildContext headContext,
  VoidCallback toggle,
);

/// R1/R3:逐行高度采集包装。postFrame 量自己 RenderBox 高度并上报(只写
/// 缓存,不触发 rebuild——测量循环需要单向)。高度缓存挂 _ChatViewState 单处
/// (C4 基础上 G6(c) 改版:键为稳定高度键 workRowHeightKey,items.value 换代
/// 不再全清,行重建时 didUpdateWidget 新上报覆盖,未重建行保留旧实测值;
/// 会话切换/字号档仍全清)。G5:经 onContext 向 _rowContexts 注册表上报本行
/// context(终验实测寻址),键与 itemKey 同为稳定高度键。
class _MeasuredRow extends StatefulWidget {
  const _MeasuredRow({
    super.key,
    required this.itemKey,
    required this.onHeight,
    required this.child,
    this.onContext,
  });
  final String itemKey;
  final void Function(String key, double height) onHeight;
  // G5(B5-2·方案A 第 1 项): 行 context 注册回调——present=true 登记
  // (_rowContexts[key]=context,同键覆盖),present=false 守卫注销(仅当登记
  // 仍为注销行自己的 context:同帧"新一代同稳定键行先注册、旧行后
  // dispose/didUpdateWidget"时不得误删活行登记)。initState/didUpdateWidget
  // 上报,dispose 注销。收敛循环终验按稳定键(G6(c) workRowHeightKey)查
  // _rowContexts 定位锚行 RenderBox 实测。
  final void Function(String key, BuildContext context, bool present)?
  onContext;
  final Widget child;

  @override
  State<_MeasuredRow> createState() => _MeasuredRowState();
}

class _MeasuredRowState extends State<_MeasuredRow> {
  double _last = -1;

  void _report() {
    if (!mounted) return;
    final ro = context.findRenderObject();
    if (ro is RenderBox && ro.hasSize && ro.size.height != _last) {
      _last = ro.size.height;
      widget.onHeight(widget.itemKey, _last);
    }
  }

  // G5: 登记/注销本行 context(dispose 期 context 仍可读:Element 在 unmount
  // 完成前存活)。
  void _present(bool present, {String? key}) {
    widget.onContext?.call(key ?? widget.itemKey, context, present);
  }

  @override
  void initState() {
    super.initState();
    _present(true); // G5: context 上报注册
    WidgetsBinding.instance.addPostFrameCallback((_) => _report());
  }

  @override
  void didUpdateWidget(_MeasuredRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.itemKey != widget.itemKey) {
      _last = -1;
      // G5: 键变更(换代后同 ValueKey 槽位换行/echo 换代键)→ 守卫注销旧键
      // + 登记新键。
      _present(false, key: oldWidget.itemKey);
      _present(true);
    } else {
      _present(true); // G5: 幂等重申(context 对象随 Element 存续不变)
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _report());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    WidgetsBinding.instance.addPostFrameCallback((_) => _report());
  }

  @override
  Widget build(BuildContext context) => widget.child;

  @override
  void dispose() {
    _present(false); // G5: 守卫注销(仅当登记仍为本行 context)
    super.dispose();
  }
}

/// R3 定位条刻度绘制:每颗 t_i 段中线画一条水平短线(最旧在视觉顶,D5 拖动只
/// 更新指示——高亮目标刻度,不滚动)。onLeft = 刻度线贴命中带左缘(默认左),
/// 否则贴右缘(旧行为);刻度仍是横向短线,不做镜像(坐标系与命中层同源)。
class _RailPainter extends CustomPainter {
  _RailPainter({
    required this.ticks,
    required this.highlight,
    required this.base,
    required this.active,
    required this.onLeft,
  });
  final List<double> ticks;
  final int highlight;
  final Color base;
  final Color active;
  final bool onLeft;

  @override
  void paint(Canvas canvas, Size size) {
    var y = 0.0;
    for (var i = 0; i < ticks.length; i++) {
      final t = ticks[i];
      final mid = y + t / 2;
      final hl = i == highlight;
      final w = hl ? 14.0 : 7.0;
      final p = Paint()
        ..color = hl ? active : base
        ..strokeWidth = hl ? 4.0 : 3.0
        ..strokeCap = StrokeCap.round;
      final x0 = onLeft ? 0.0 : size.width - w;
      final x1 = onLeft ? w : size.width;
      canvas.drawLine(Offset(x0, mid), Offset(x1, mid), p);
      y += t;
    }
  }

  @override
  bool shouldRepaint(_RailPainter oldDelegate) =>
      oldDelegate.highlight != highlight ||
      !listEquals(oldDelegate.ticks, ticks) ||
      oldDelegate.base != base ||
      oldDelegate.active != active ||
      oldDelegate.onLeft != onLeft;
}

Widget _workCheckboxRow(
  BuildContext context,
  bool checked,
  Widget content,
  CheckboxStyle style,
) {
  // C9:保持纯自绘路径,绝不回默认 Checkbox(LookupBoundary 崩溃史);颜色按
  // ambient 亮度取 token(深色档等价现值 _workAccent/white38)。
  final accent = PLColors.of(context).accent;
  final unchecked = PLColors.of(context).textTertiary;
  return Row(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.baseline,
    textBaseline: TextBaseline.alphabetic,
    children: [
      Text.rich(
        WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 5),
            child: Container(
              width: 16,
              height: 16,
              decoration: BoxDecoration(
                color: checked ? accent.withValues(alpha: 0.30) : null,
                border: Border.all(
                  color: checked ? accent : unchecked,
                  width: 1.6,
                ),
                borderRadius: BorderRadius.circular(3),
              ),
              child: checked
                  ? Icon(Icons.check, size: 13, color: accent)
                  : null,
            ),
          ),
        ),
      ),
      Flexible(child: content),
    ],
  );
}

Widget _workRadioRow(
  BuildContext context,
  bool selected,
  Widget content,
  CheckboxStyle style,
) {
  final accent = PLColors.of(context).accent;
  final unchecked = PLColors.of(context).textTertiary;
  return Row(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.baseline,
    textBaseline: TextBaseline.alphabetic,
    children: [
      Text.rich(
        WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 5),
            child: Container(
              width: 16,
              height: 16,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                  color: selected ? accent : unchecked,
                  width: 1.6,
                ),
              ),
              child: selected
                  ? Padding(
                      padding: const EdgeInsets.all(3),
                      child: Container(
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: accent,
                        ),
                      ),
                    )
                  : null,
            ),
          ),
        ),
      ),
      Flexible(child: content),
    ],
  );
}

/// Magic-byte format sniffing — same rule as `UploadQueue.sniffMediaType`,
/// but unknown bytes return null so the caller refuses the attachment BEFORE
/// enqueueing: the receiver validates the declared content-type against the
/// real header, and the old always-image/png fallback doomed the send.
String? _sniffMediaType(Uint8List b) {
  if (b.length >= 3 && b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF) {
    return 'image/jpeg';
  }
  if (b.length >= 4 &&
      b[0] == 0x89 &&
      b[1] == 0x50 &&
      b[2] == 0x4E &&
      b[3] == 0x47) {
    return 'image/png';
  }
  return null;
}

/// Suggestion panel mode: `/` command directory or `@` mentions.
enum _SuggestKind { command, mention }

/// 1.2.1:composer 的「原子 token」——从 / 命令或 @ 引用弹层里选中的项不再作为
/// 普通字符混进正文,而是前置在输入框最前的一整块 chip:光标永远进不去(它
/// 不是文本),删除只能是整块(chip 上的 X)。
///
/// [payload] 是发送时拼回消息的原文(与桌面 owner codec 展开的纯文本一致:
/// `/compact`、`@path`、`@"path with spaces"`、`@[label](dsh-session:…)`);
/// [label] 只用于 chip 展示。
///
/// 命令与技能都是「消息开头的指令」:各自最多一个(唯一),且互斥——选技能
/// 会顶掉命令,反之亦然。技能不是命令执行,而是普通 prompt(host 侧
/// dsh-tool-skill 注入),所以 [payload] 仍以 `/name` 开头,发送时必须带
/// `asPrompt:true` + `slashKind:'skill'`。
enum _ComposerTokenKind { command, skill, mention }

class _ComposerToken {
  const _ComposerToken({
    required this.kind,
    required this.label,
    required this.payload,
    this.commandName,
    this.inputMode,
  });
  final _ComposerTokenKind kind;
  final String label;
  final String payload;

  /// command/skill: host 目录里的 canonical name(去掉 `/`,不含中文别名)。
  /// 发送期仲裁用它识别「permission」这类有额外校验的命令。
  final String? commandName;

  /// command only:host 在 commands_list 里声明的入参模式
  /// (standalone/parameter/commandText/commandWithPrompt/clientAction)。
  /// null = 旧 host 未提供,发送期按整条命令消息处理。
  final String? inputMode;

  bool get isDirective =>
      kind == _ComposerTokenKind.command || kind == _ComposerTokenKind.skill;
}

/// 「工作(Beta)」tab root. Hidden entirely until the settings switch is on;
/// shows the session list first, and dives into the mirrored conversation on
/// tap. Everything here talks to the host through [WorkStore].
class WorkScreen extends StatefulWidget {
  final LensStore store;
  const WorkScreen({super.key, required this.store});

  @override
  State<WorkScreen> createState() => _WorkScreenState();
}

class _WorkScreenState extends State<WorkScreen> with WidgetsBindingObserver {
  final WorkStore work = WorkStore.instance;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    work.attach(widget.store);
  }

  @override
  void didUpdateWidget(WorkScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 重新配对/切换接收端后 main._refresh 会带着同一个 State rebuild 本页
    // （const key），store.server 已换新 host/token——attach 幂等：配置没变
    // 时是 no-op，变了会拆掉旧 socket 朝新地址重连（与取景页 didUpdateWidget
    // 同一套防线；缺了它，换 IP 重配对后工作页会永远朝旧地址退避）。
    work.attach(widget.store);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    // Unmount means the work tab is GONE for real: beta switched off (the
    // settings path already detached — idempotent no-op here) or every pairing
    // was deleted (main swaps in PairScreen). Without this the singleton
    // socket keeps retrying a receiver that no longer exists — a ghost link
    // nobody owns.
    work.detach();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Android freezes Timers in the background: on return, retry the link NOW
    if (state == AppLifecycleState.resumed) work.kick();
  }

  @override
  Widget build(BuildContext context) {
    final scale = widget.store.workFontSizeScale;
    return MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: TextScaler.linear(scale)),
      child: ValueListenableBuilder<String?>(
        valueListenable: work.subscribedId,
        builder: (context, sid, _) {
          if (sid == null) return _SessionList(store: widget.store, work: work);
          return _ChatView(store: widget.store, work: work, sessionId: sid);
        },
      ),
    );
  }
}

// ── session list ──────────────────────────────────────────────────────────────

class _SessionList extends StatefulWidget {
  final LensStore store;
  final WorkStore work;
  const _SessionList({required this.store, required this.work});

  @override
  State<_SessionList> createState() => _SessionListState();
}

class _SessionListState extends State<_SessionList> {
  String _query = '';
  // 搜索框放在 ListView 首项：失焦后滚出视口会被回收，没有 controller 时
  // 文本丢失但 _query 过滤仍在（「空框仍过滤」）。controller 让文本跟着
  // State 存活；失焦时也主动收起键盘。
  final TextEditingController _searchCtrl = TextEditingController();
  // in-flight "+" requests per group key: disables the button while minting
  // (a double-tap would pile blank sessions — dsh mints one per create call)
  final Set<String> _creatingGroups = {};
  // in-flight archive requests per session id (tile shows a mini spinner)
  final Set<String> _archivingSessions = {};
  // in-flight delete requests per group key (registry groups only — the
  // header delete button shows a mini spinner while the host acks; same
  // re-entry guard shape as _creatingGroups / _archivingSessions)
  final Set<String> _deletingGroups = {};
  // bulk-archive of the 'ungrouped' pseudo-group in flight (its header
  // button archives ALL member sessions — the group has no workspace entity
  // to delete, so its button means bulk-archive, not registry deletion)
  bool _archivingUngrouped = false;

  WorkStore get work => widget.work;

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  // Grouping moved off this widget: WorkStore.buildSessionGroups (pure,
  // unit-testable) keys buckets by WorkStore.normPath(cwd / registry path)
  // — contract A1 — and seeds 0-member buckets from the registry rows so
  // they still render a header with "+". The devices sheet's "same project"
  // tier keeps its basename notion (WorkStore.deviceTier) — a display-side
  // heuristic, deliberately NOT the group key.

  /// "+" at the trailing edge of a workspace-group header: mint a blank
  /// session in that directory and drop straight into it (subscribedId flip
  /// swaps the list for the chat view — no Navigator involved).
  Widget _groupPlusButton(String key, String cwd) {
    final busy = _creatingGroups.contains(key);
    return IconButton(
      onPressed: busy
          ? null
          : () async {
              // 模式在创建时确定（首个回合后宿主锁定）；direct 跳过选择，
              // ask 保持旧行为。取消弹层不进入创建，也不占用 busy 标记。
              final String preset;
              if (widget.store.workNewSessionMode ==
                  LensStore.workNewSessionDirect) {
                preset = widget.store.workDefaultPreset;
              } else {
                final selected = await showNewSessionModeSheet(context);
                if (selected == null || !mounted) return;
                preset = selected;
              }
              setState(() => _creatingGroups.add(key));
              try {
                final sid = await work.createSession(cwd, preset: preset);
                if (!mounted) return;
                if (sid != null) {
                  // 在 subscribe 前读取创建应答确认的模式：subscribe 会切换
                  // 会话并清空 notifier，不能靠它判断本次创建实际用了什么。
                  work.subscribe(sid);
                  // The chat title reads the authoritative preset. A host that
                  // ignored or overrode the request therefore cannot leave the
                  // UI claiming the requested mode was applied.
                } else {
                  // the list page renders sessionListError only when EMPTY —
                  // surface the failure here or it dies silently
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(work.sessionListError.value ?? '新建会话失败'),
                      duration: const Duration(seconds: 3),
                    ),
                  );
                  work.sessionListError.value = null;
                }
              } finally {
                if (mounted) setState(() => _creatingGroups.remove(key));
              }
            },
      icon: busy
          ? SizedBox(
              width: 11,
              height: 11,
              child: CircularProgressIndicator(
                strokeWidth: 1.6,
                color: PLColors.of(context).textTertiary,
              ),
            )
          : Icon(Icons.add, size: 14, color: PLColors.of(context).textTertiary),
      visualDensity: VisualDensity.compact,
      constraints: const BoxConstraints(minWidth: 30, minHeight: 24),
      padding: const EdgeInsets.only(left: 6),
      tooltip: '在此工作区新建对话',
    );
  }

  /// "删除" at the trailing edge of a registry workspace-group header (Row
  /// tail order: 名称→成员数→箭头→删除→'+'). Rendered only when the wsId
  /// reverse lookup landed a registry row — the 'ungrouped' pseudo-group
  /// carries no workspaceId and gets the bulk-archive button instead
  /// (_ungroupedArchiveButton below). The actual deletion needs a second
  /// explicit action (confirm dialog in _deleteGroup) — nothing here fires
  /// on its own (C3). Shape mirrors _groupPlusButton above.
  Widget _groupDeleteButton(String key, String wsId, String title) {
    final busy = _deletingGroups.contains(key);
    return IconButton(
      onPressed: busy ? null : () => _deleteGroup(key, wsId, title),
      icon: busy
          ? SizedBox(
              width: 11,
              height: 11,
              child: CircularProgressIndicator(
                strokeWidth: 1.6,
                color: PLColors.of(context).textTertiary,
              ),
            )
          : Icon(
              Icons.delete_outline,
              size: 14,
              color: PLColors.of(context).textTertiary,
            ),
      visualDensity: VisualDensity.compact,
      constraints: const BoxConstraints(minWidth: 30, minHeight: 24),
      padding: const EdgeInsets.only(left: 6),
      tooltip: '删除工作区',
    );
  }

  /// The 'ungrouped' pseudo-group's header button: archive ALL member
  /// sessions (bare-cwd buckets have no workspace entity to delete — the
  /// button means bulk-archive, not registry deletion). Same double explicit
  /// action as _deleteGroup (C3): header button + confirm dialog, nothing
  /// fires on its own. Running sessions are skipped (the host rejects
  /// archiving them); archiving the open chat falls back to the list.
  Widget _ungroupedArchiveButton(String key, List<WorkSessionRow> members) {
    return IconButton(
      onPressed: _archivingUngrouped
          ? null
          : () => _archiveUngrouped(key, members),
      icon: _archivingUngrouped
          ? SizedBox(
              width: 11,
              height: 11,
              child: CircularProgressIndicator(
                strokeWidth: 1.6,
                color: PLColors.of(context).textTertiary,
              ),
            )
          : Icon(
              Icons.archive_outlined,
              size: 14,
              color: PLColors.of(context).textTertiary,
            ),
      visualDensity: VisualDensity.compact,
      constraints: const BoxConstraints(minWidth: 30, minHeight: 24),
      padding: const EdgeInsets.only(left: 6),
      tooltip: '归档全部会话',
    );
  }

  /// Bulk-archive every (non-running) session of the ungrouped pseudo-group.
  /// Leans on the host's per-archive session_list broadcast to refresh every
  /// client; once all members are gone the group disappears on its own (a
  /// 0-member ungrouped bucket is dropped by buildSessionGroups).
  Future<void> _archiveUngrouped(
    String key,
    List<WorkSessionRow> members,
  ) async {
    final targets = members.where((r) => !r.running).toList();
    if (targets.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('运行中的会话无法归档，请等待其结束'),
          duration: Duration(seconds: 2),
        ),
      );
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('归档未分组会话?'),
        content: Text(
          '将归档「未分组」下的 ${targets.length} 个会话（运行中的会话会跳过）。会话不会丢失，可在历史页查看归档记录。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('归档'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _archivingUngrouped = true);
    try {
      var done = 0;
      String? firstErr;
      for (final r in targets) {
        final err = await work.archiveSession(r.sessionId);
        if (err == null) {
          done += 1;
          if (work.subscribedId.value == r.sessionId) {
            work.leaveSession(); // archived the open chat → back to list
          }
        } else {
          firstErr ??= err;
        }
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(firstErr ?? '已归档 $done 个会话'),
          duration: const Duration(seconds: 2),
        ),
      );
    } finally {
      if (mounted) setState(() => _archivingUngrouped = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: PLColors.of(context).scaffoldBg,
      appBar: AppBar(
        backgroundColor: PLColors.of(context).scaffoldBg,
        title: const Text('工作'),
        actions: [
          ValueListenableBuilder<LensLinkState>(
            valueListenable: globalWorkLink,
            builder: (context, st, _) => Padding(
              padding: const EdgeInsets.only(right: 14),
              child: Center(child: linkChip(st)),
            ),
          ),
        ],
      ),
      body: ValueListenableBuilder<List<WorkSessionRow>>(
        valueListenable: work.sessions,
        builder: (context, rows, _) =>
            ValueListenableBuilder<List<WorkWorkspaceRow>>(
              // contract A1: 双监听——registry 行与 sessions 任一更新都重建分组
              valueListenable: work.workspaces,
              builder: (context, wsRows, _) {
                final q = _query.toLowerCase();
                final filtered = q.isEmpty
                    ? rows
                    : rows.where((r) {
                        final t = (r.title ?? '').toLowerCase();
                        final c = (r.cwd ?? '').toLowerCase();
                        return t.contains(q) || c.contains(q);
                      }).toList();
                // contract A1 grouping (store-side pure fn): registry rows seed
                // buckets first, session rows fold in by WorkStore.normPath(cwd);
                // a 0-member registry bucket still renders (empty-group
                // hardening, V1 P6). 0-member buckets only show while the search
                // matches their title/path; member buckets always show.
                final groups = WorkStore.buildSessionGroups(
                  filtered,
                  wsRows,
                  query: q,
                );
                // 搜索非空 = 穿透折叠（B1 ①）：全部组展开，折叠 override 暂不生效
                final punchThrough = _query.trim().isNotEmpty;
                final children = <Widget>[];
                for (final g in groups) {
                  final expanded =
                      punchThrough ||
                      work.isSessionListGroupExpanded(
                        g.key,
                        anyRunning: g.members.any((r) => r.running),
                      );
                  // '+'可达性 = 代表 path 非空（registry 行 → 恒有'+'，含 0 成员组）
                  final hasCwd = g.repPath != null && g.repPath!.isNotEmpty;
                  // registry 行反查（contract A1）：normPath 撞键时 buildSession-
                  // Groups 的 drafts[key] 后写覆盖——这里同样不 break，取最后一个
                  // 匹配，两侧口径一致。未分组伪组查不到行 → null → 归档按钮
                  // （删除只对有 workspaceId 的 registry 组开放）。
                  String? wsId;
                  for (final w in wsRows) {
                    if (WorkStore.normPath(w.path) == g.key) {
                      wsId = w.workspaceId;
                    }
                  }
                  children.add(
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
                      child: InkWell(
                        // 组头整行折叠开关（B1 ②）；'+'IconButton 自带 hit test，
                        // 命中它时 tap 不会落到这里（折叠期保留'+'可达）
                        onTap: () {
                          // 穿透期也写 override（意图保留，清搜索后生效，B1 ⑥）
                          work.setGroupExpanded(g.key, !expanded);
                          setState(() {});
                        },
                        // 桌面右键「重命名工作区」的手机等价动作:长按组头弹改名框
                        // (2026-11-30 需求)。只有 registry 组有 workspaceId;未分组
                        // 伪组与裸 cwd 组没有实体可改,给未分组一个明确提示。
                        onLongPress: () {
                          if (wsId == null) {
                            if (g.key == WorkStore.ungroupedGroupKey) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text('未分组不能重命名'),
                                  duration: Duration(seconds: 2),
                                ),
                              );
                            }
                            return;
                          }
                          _renameGroup(wsId, g.title);
                        },
                        child: Row(
                          children: [
                            Icon(
                              Icons.folder_outlined,
                              size: 13,
                              color: PLColors.of(context).textTertiary,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                g.key == WorkStore.ungroupedGroupKey
                                    ? '未分组'
                                    : g.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: PLColors.of(context).textTertiary,
                                ),
                              ),
                            ),
                            // 折叠期也保留成员数（B1 ③ Row 尾顺序：名称→成员数→箭头→删除/归档→'+'）
                            Text(
                              '${g.members.length}',
                              style: TextStyle(
                                fontSize: 11,
                                color: PLColors.of(context).textDisabled,
                              ),
                            ),
                            // 折叠三件套（照 _TurnGroupRow）：箭头 150ms 旋转
                            AnimatedRotation(
                              turns: expanded ? 0.5 : 0,
                              duration: const Duration(milliseconds: 150),
                              child: Icon(
                                Icons.keyboard_arrow_down,
                                size: 18,
                                color: PLColors.of(context).textTertiary,
                              ),
                            ),
                            if (wsId != null)
                              _groupDeleteButton(g.key, wsId, g.title)
                            else if (g.key == WorkStore.ungroupedGroupKey &&
                                g.members.isNotEmpty)
                              _ungroupedArchiveButton(g.key, g.members),
                            if (hasCwd) _groupPlusButton(g.key, g.repPath!),
                          ],
                        ),
                      ),
                    ),
                  );
                  if (expanded) {
                    for (final r in g.members) {
                      // 未分组成员 tile 带 cwd basename 副标题——合并后靠它区分
                      // 会话来自哪个目录（desktop 未分组分区的信息量对齐）
                      children.add(
                        _sessionTile(
                          r,
                          showCwd: g.key == WorkStore.ungroupedGroupKey,
                        ),
                      );
                    }
                  }
                }
                return RefreshIndicator(
                  onRefresh: () => work.refreshSessions(),
                  child: ListView(
                    physics: const AlwaysScrollableScrollPhysics(),
                    padding: const EdgeInsets.only(bottom: 12),
                    children: [
                      // 4003 = the PC side's beta switch is off: a generic "未连接"
                      // chip tells the user nothing actionable, so surface the real
                      // cause (phone on / PC off) instead
                      ValueListenableBuilder<bool>(
                        valueListenable: work.hostRefused,
                        builder: (context, refused, _) => refused
                            ? Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  12,
                                  8,
                                  12,
                                  4,
                                ),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                    vertical: 10,
                                  ),
                                  decoration: BoxDecoration(
                                    color: PLColors.of(context).danger
                                        .withValues(alpha: 0.15),
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                  child: Row(
                                    children: [
                                      Icon(
                                        Icons.power_settings_new,
                                        size: 16,
                                        color: PLColors.of(context).danger,
                                      ),
                                      const SizedBox(width: 8),
                                      Expanded(
                                        child: Text(
                                          '电脑端未开启「工作」——请在电脑端 dsh 设置里打开',
                                          style: TextStyle(
                                            fontSize: 12,
                                            color: PLColors.of(context)
                                                .textSecondary,
                                          ),
                                        ),
                                      ),
                                      TextButton(
                                        onPressed: () => work.kick(),
                                        style: TextButton.styleFrom(
                                          minimumSize: const Size(44, 30),
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                          ),
                                        ),
                                        child: Text(
                                          '重试',
                                          style: TextStyle(
                                            fontSize: 12,
                                            color: PLColors.of(context)
                                                .textSecondary,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              )
                            : const SizedBox.shrink(),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                        child: TextField(
                          controller: _searchCtrl,
                          onChanged: (v) => setState(() => _query = v.trim()),
                          textInputAction: TextInputAction.search,
                          // 点其它地方/按搜索键立即收键盘,防止焦点残留后点按钮
                          // 或关闭弹窗时输入法又弹出来。
                          onTapOutside: unfocusOnTapOutside,
                          onSubmitted: (_) => dismissKeyboard(),
                          style: const TextStyle(fontSize: 14),
                          decoration: InputDecoration(
                            hintText: '搜索会话或工作目录…',
                            prefixIcon: Icon(
                              Icons.search,
                              size: 20,
                              color: PLColors.of(context).textTertiary,
                            ),
                            isDense: true,
                            filled: true,
                            fillColor: PLColors.of(context).containerBg,
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 10,
                            ),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(12),
                              borderSide: BorderSide.none,
                            ),
                          ),
                        ),
                      ),
                      if (children.isEmpty)
                        ValueListenableBuilder<bool>(
                          valueListenable: work.loadingSessions,
                          builder: (context, loading, _) =>
                              ValueListenableBuilder<String?>(
                                valueListenable: work.sessionListError,
                                builder: (context, err, _) {
                                  if (loading && rows.isEmpty) {
                                    return const Padding(
                                      padding: EdgeInsets.only(top: 80),
                                      child: WorkLoadingIndicator(
                                        label: '正在载入工作区列表…',
                                      ),
                                    );
                                  }
                                  if (err != null && rows.isEmpty) {
                                    return Padding(
                                      padding: const EdgeInsets.only(
                                        top: 60,
                                        left: 24,
                                        right: 24,
                                      ),
                                      child: Center(
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Icon(
                                              Icons.cloud_off,
                                              size: 40,
                                              color: PLColors.of(context)
                                                  .textTertiary,
                                            ),
                                            const SizedBox(height: 12),
                                            Text(
                                              err,
                                              textAlign: TextAlign.center,
                                              style: TextStyle(
                                                color: PLColors.of(context)
                                                    .textTertiary,
                                                fontSize: 13,
                                              ),
                                            ),
                                            const SizedBox(height: 16),
                                            OutlinedButton.icon(
                                              icon: const Icon(
                                                Icons.refresh,
                                                size: 16,
                                              ),
                                              label: const Text('重试'),
                                              onPressed: () =>
                                                  work.refreshSessions(),
                                            ),
                                          ],
                                        ),
                                      ),
                                    );
                                  }
                                  return Padding(
                                    padding: const EdgeInsets.only(top: 80),
                                    child: Center(
                                      child: Text(
                                        rows.isEmpty ? '暂无会话' : '无匹配会话',
                                        style: TextStyle(
                                          color: PLColors.of(context)
                                              .textTertiary,
                                        ),
                                      ),
                                    ),
                                  );
                                },
                              ),
                        )
                      else
                        ...children,
                    ],
                  ),
                );
              },
            ),
      ),
    );
  }

  Widget _sessionTile(WorkSessionRow r, {bool showCwd = false}) {
    final title = (r.title != null && r.title!.isNotEmpty)
        ? r.title!
        : (r.blank ? '(新会话)' : '(未命名会话)');
    final when = DateTime.fromMillisecondsSinceEpoch(r.updatedAt);
    final whenText =
        '${when.month}/${when.day} ${when.hour.toString().padLeft(2, '0')}:${when.minute.toString().padLeft(2, '0')}';
    final sub = showCwd && (r.cwd?.isNotEmpty ?? false)
        ? '$whenText · ${r.cwd}'
        : whenText;
    final archiving = _archivingSessions.contains(r.sessionId);
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
      title: Text(
        title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 15),
      ),
      subtitle: Padding(
        padding: const EdgeInsets.only(top: 3),
        child: Text(
          sub,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 12,
            color: PLColors.of(context).textTertiary,
          ),
        ),
      ),
      trailing: r.running
          ? SizedBox(
              width: 10,
              height: 10,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: PLColors.of(context).success,
              ),
            )
          : archiving
          ? SizedBox(
              width: 12,
              height: 12,
              child: CircularProgressIndicator(
                strokeWidth: 1.6,
                color: PLColors.of(context).textTertiary,
              ),
            )
          : IconButton(
              onPressed: () => _archiveSession(r),
              icon: Icon(
                Icons.archive_outlined,
                size: 16,
                color: PLColors.of(context).textTertiary,
              ),
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
              tooltip: '归档会话',
            ),
      onTap: () {
        dismissKeyboard(); // 进会话前收键盘,避免搜索焦点带到对话页
        work.subscribe(r.sessionId);
      },
    );
  }

  /// Desktop context-menu parity: archive the session (running sessions are
  /// rejected by the host — the reason shows in a SnackBar). Archiving the
  /// session currently open → fall back to the list.
  /// R5(裁决 6/D6):先弹确认再置 busy——对齐 _archiveUngrouped(:379→391)与
  /// _deleteGroup(:677→689)的"先弹窗后 busy"顺序;文案对齐批量归档先例,
  /// 归档目标是当前打开会话时补"归档后将退回会话列表"(对应 leaveSession 行为);
  /// 确认按钮走中性 FilledButton(现有 5 处先例全中性,不引入危险红)。
  Future<void> _archiveSession(WorkSessionRow r) async {
    dismissKeyboard(); // 开确认弹窗前清焦点,关闭后输入法不回弹
    final archivingOpenChat = work.subscribedId.value == r.sessionId;
    final title = (r.title != null && r.title!.isNotEmpty)
        ? r.title!
        : (r.blank ? '(新会话)' : '(未命名会话)');
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('归档会话?'),
        content: Text(
          '将归档「$title」。会话不会丢失，可在历史页查看归档记录。${archivingOpenChat ? '归档后将退回会话列表。' : ''}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('归档'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _archivingSessions.add(r.sessionId));
    try {
      final err = await work.archiveSession(r.sessionId);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(err ?? '会话已归档'),
          duration: const Duration(seconds: 2),
        ),
      );
      if (err == null && work.subscribedId.value == r.sessionId) {
        work.leaveSession(); // archived the open chat → back to list (+ host unsubscribe)
      }
    } finally {
      if (mounted) setState(() => _archivingSessions.remove(r.sessionId));
    }
  }

  /// Desktop context-menu parity: remove a workspace from the registry.
  /// Double explicit action (header button + confirm dialog) — no code path
  /// can fire the deletion without the user tapping both (C3). Success leans
  /// on the host's session_list broadcast to refresh every client (C2);
  /// sessions degrade to cwd buckets keyed by the same normPath, so the fold
  /// memory (lens.workGroupExpand) is deliberately left untouched — a
  /// leftover override is either still consistent with the degraded bucket
  /// or an unreferenced no-op (R4 §4.6, dead-key).
  Future<void> _deleteGroup(String key, String wsId, String title) async {
    dismissKeyboard();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除工作区?'),
        content: Text('将把"$title"从工作区列表中移除。电脑上的文件夹与会话记录会保留，这些会话将按其所在文件夹继续显示。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _deletingGroups.add(key));
    try {
      final err = await work.deleteWorkspace(wsId);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(err ?? '工作区已删除'),
          duration: const Duration(seconds: 2),
        ),
      );
    } finally {
      if (mounted) setState(() => _deletingGroups.remove(key));
    }
  }

  /// Long-press parity with the desktop context menu "重命名工作区": title-only
  /// rename of the registry row (sessions/folders untouched). The dialog owns
  /// its own saving state and inline errors; this method only seeds it and
  /// reports success.
  Future<void> _renameGroup(String wsId, String displayTitle) async {
    dismissKeyboard();
    WorkWorkspaceRow? found;
    for (final w in work.workspaces.value) {
      if (w.workspaceId == wsId) {
        found = w;
        break;
      }
    }
    final ws = found;
    if (ws == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('工作区不存在'), duration: Duration(seconds: 2)),
      );
      return;
    }
    final existingTitles = <String>{
      for (final w in work.workspaces.value)
        if (w.workspaceId != wsId) WorkStore.workspaceDisplayTitle(w),
    };
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => _WorkspaceRenameDialog(
        initialText: displayTitle,
        unchangedText: WorkStore.workspaceDisplayTitle(ws),
        existingTitles: existingTitles,
        onSubmit: (title) => work.renameWorkspace(wsId, title),
      ),
    );
    if (ok == true && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('工作区已重命名'),
          duration: Duration(seconds: 2),
        ),
      );
    }
  }
}

/// 工作区改名对话框:打开即全选当前名;空名/未变/精确重名时禁用保存;
/// host 拒绝时对话框不关闭,错误内联显示(与桌面 WorkspaceDialogs 同语义)。
class _WorkspaceRenameDialog extends StatefulWidget {
  const _WorkspaceRenameDialog({
    required this.initialText,
    required this.unchangedText,
    required this.existingTitles,
    required this.onSubmit,
  });

  final String initialText;

  /// Display title currently rendered in the header (seed for the "unchanged"
  /// check — matches what the user sees, not necessarily the raw registry row).
  final String unchangedText;

  /// Display titles of the OTHER workspaces (exact, case-sensitive — same
  /// rule as dsh's workspace/name-conflict).
  final Set<String> existingTitles;

  /// Returns null on success, else the rejection text to show inline.
  final Future<String?> Function(String title) onSubmit;

  @override
  State<_WorkspaceRenameDialog> createState() => _WorkspaceRenameDialogState();
}

class _WorkspaceRenameDialogState extends State<_WorkspaceRenameDialog> {
  late final TextEditingController _ctl;
  bool _saving = false;
  String? _serverError;

  @override
  void initState() {
    super.initState();
    _ctl = TextEditingController(text: widget.initialText);
    _ctl.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _ctl.text.length,
    );
  }

  @override
  void dispose() {
    _ctl.dispose();
    super.dispose();
  }

  String get _trimmed => _ctl.text.trim();

  String? get _validationError {
    if (_trimmed.isEmpty) return '工作区名称不能为空';
    if (_trimmed == widget.unchangedText) return null;
    if (widget.existingTitles.contains(_trimmed)) {
      return '已存在名为“$_trimmed”的工作区。';
    }
    return _serverError;
  }

  bool get _blocked {
    if (_saving) return true;
    if (_trimmed.isEmpty) return true;
    if (_trimmed == widget.unchangedText) return true;
    return widget.existingTitles.contains(_trimmed);
  }

  Future<void> _submit() async {
    if (_blocked) return;
    setState(() {
      _saving = true;
      _serverError = null;
    });
    final err = await widget.onSubmit(_trimmed);
    if (!mounted) return;
    if (err == null) {
      Navigator.of(context).pop(true);
      return;
    }
    setState(() {
      _saving = false;
      _serverError = err;
    });
  }

  @override
  Widget build(BuildContext context) {
    final inlineError = _validationError;
    return AlertDialog(
      title: const Text('重命名工作区'),
      content: TextField(
        controller: _ctl,
        autofocus: true,
        maxLines: 1,
        textInputAction: TextInputAction.done,
        onChanged: (_) => setState(() => _serverError = null),
        onSubmitted: (_) => _submit(),
        decoration: InputDecoration(
          hintText: '工作区名称',
          errorText: inlineError,
          errorMaxLines: 2,
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _blocked ? null : _submit,
          child: _saving
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('保存'),
        ),
      ],
    );
  }
}

Widget linkChip(LensLinkState st) {
  return Builder(
    builder: (context) {
      // R6:档位取色——connected/connecting 浅色档换 token 深色变体保证白底
      // 可读(深色档 success=81C784/warning=FFB74D,与原 4CAF50/orange 同族近
      // 似);disconnected 用 textDisabled 弱化(深色档等价 white24)。
      final c = PLColors.of(context);
      final (label, color) = switch (st) {
        LensLinkState.connected => ('已连接', c.success),
        LensLinkState.connecting => ('连接中', c.warning),
        LensLinkState.disconnected => ('未连接', c.textDisabled),
      };
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(20),
        ),
        child: Text(label, style: TextStyle(fontSize: 12, color: color)),
      );
    },
  );
}

/// 通用加载指示器(需求6 受控化): 纯展示组件——主文案 label 与慢提示
/// slowHint 均由调用方按加载阶段/进度/速率传入,组件不再自计时 5 秒报
/// 「当前网络较差」(旧固定文案在 USB 直连/本机快照场景是误导)。
class WorkLoadingIndicator extends StatelessWidget {
  final String label;
  final String? slowHint;
  const WorkLoadingIndicator({super.key, this.label = '加载中…', this.slowHint});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 36),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 32,
              height: 32,
              child: CircularProgressIndicator(strokeWidth: 2.5),
            ),
            const SizedBox(height: 14),
            Text(
              label,
              style: TextStyle(
                fontSize: 14,
                color: PLColors.of(context).textSecondary,
              ),
            ),
            if (slowHint != null) ...[
              const SizedBox(height: 8),
              Text(
                slowHint!,
                style: TextStyle(
                  fontSize: 12,
                  color: PLColors.of(context).warning,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 需求6:按加载阶段生成主文案(分级)——
/// - readingHost(收到 session_snapshot_begin): 「电脑端正在读取会话…」
/// - applyingDelta(缓存灌入后等增量): 「正在进行增量更新…」
/// - downloadingFull: 有总量 → N/M;无总量有事件 → 已收到 N 条;否则默认。
String workSnapshotLoadingLabel(
  WorkSnapshotPhase phase,
  WorkSnapshotProgress progress,
) {
  switch (phase) {
    case WorkSnapshotPhase.readingHost:
      return '电脑端正在读取会话，请稍候…';
    case WorkSnapshotPhase.applyingDelta:
      return '正在进行增量更新…';
    case WorkSnapshotPhase.downloadingFull:
      final r = progress.receivedEvents;
      final t = progress.totalEvents;
      if (r > 0 && t != null && t > 0) return '正在加载会话…（$r/$t 条）';
      if (r > 0) return '会话较大，正在加载…（已收到 $r 条）';
      return '正在载入工作区对话…';
    case WorkSnapshotPhase.idle:
    case WorkSnapshotPhase.done:
      return '正在载入工作区对话…';
  }
}

// ── chat view ─────────────────────────────────────────────────────────────────

class _ChatView extends StatefulWidget {
  final LensStore store;
  final WorkStore work;
  final String sessionId;
  const _ChatView({
    required this.store,
    required this.work,
    required this.sessionId,
  });

  @override
  State<_ChatView> createState() => _ChatViewState();
}

class _ChatViewState extends State<_ChatView> {
  final _controller = TextEditingController();
  final _scroll = ScrollController();
  final _focus = FocusNode();

  // ── composer attachments (images + files riding the next send) ───────────
  final List<WorkSendAttachment> _attachments = [];
  static const int _maxAttachments = 4;

  /// 1.2.0:任意文件草稿。与图片分开两条额度——图片走 dsh 的图片准入
  /// (每张 ≤1.2MB/长边 1600 的压缩),文件按原字节直传、由 host 的
  /// fileUploads 服务流式落盘,两者的限制不是一回事。
  final List<WorkSendFile> _draftFiles = [];
  static const int _maxFiles = 4;
  static const int _maxFileBytes = 32 * 1024 * 1024;

  // ── composer token chips(1.2.1:选中的 / 命令与 @ 引用)──────────────────
  /// 独立于 [_controller] 的原子块:正文 TextField 里永远只有普通文本,chip
  /// 固定显示在输入框最前、光标进不去、只能整块删。顺序即发送顺序——命令
  /// 被强制放在第 0 位(命令必须是消息开头,dsh 的 `/` 语义)。
  final List<_ComposerToken> _tokens = [];

  // ── suggestion panel state (/ command directory, @ mentions) ────────────
  _SuggestKind? _suggestKind;
  String _suggestQuery = '';
  int _triggerStart = 0;
  bool _suggestLoading = false;
  List<WorkCommandInfo>? _commandList;
  WorkMentionResult? _mentions;
  Timer? _mentionDebounce;
  int _mentionSeq = 0;

  // ── R2 底部模式状态机(C3/D2 + F1/B1 恢复边)──────────────────────────────
  // 单 bool 挂 State(生命周期与触发源全在 widget 层);进会话默认 true(新
  // State 天然满足)。转移全集——置 true:① _onScrollNotification 贴底恢复
  // 分支(workShouldRestoreBottomMode:[a]拖动中贴底 dragDetails!=null /
  // [b]ScrollEnd 停底,pixels<=epsilon,"贴底 = 底部模式"的字面入边,F1 新增);
  // ② _enterBottomMode(回底按钮);③ _send(发送强制回底);④ didUpdateWidget
  // (sessionId 变化,fork 直跳兜底);⑤ _railJumpToTick(px1<=epsilon,跳转
  // 目标为视觉底/流式行——"跳到视觉底 = 回底"语义自洽,原第六转移点已并入
  // 全集)。置 false:仅 _exitBottomMode(全代码唯一出口),由
  // workShouldExitBottomMode 触发(拖动 dragDetails!=null 或用户滚动方向非
  // idle,无位移阈值)。键盘零耦合(不接 viewInsets/observer,代码无键盘写
  // 视口实现——F11 改写:旧"键盘 clamp"实现三轮前已删,integration-A V16):
  // 键盘挤压视口由 SDK 按 metrics 自动修正 pixels,贴底结果经恢复分支①进入,
  // 属正确语义。
  bool _bottomMode = true;

  // ── R1 流式补偿 + R3 高度缓存(C4)────────────────────────────────────────
  // 流式行寻址用 GlobalKey(流式行恒 builder index 0,非 WorkItem 行不适用
  // ValueKey 契约;R1 补偿需要在 postFrame 现测高度,ValueKey 无法寻址)。
  final GlobalKey _streamingRowKey = GlobalKey();
  double? _streamingHeightBefore; // 上一帧流式行高(补偿回调每帧滚动更新)
  // F2(B4-2·A2):流式行滚出 cacheExtent 被 ListView 回收的标志——回收期间
  // 保留最后已知高度基线不写 null(旧实现写 null 导致滚回时 dH=+整行高、
  // 视口单帧猛跳整屏),再物化首帧重建基线并放弃该次补偿。
  bool _streamingRecycled = false;
  // 逐行高度缓存挂 State 单处(C4)。G6(c)(B5-2·escalation 2 拍板):键改稳定键
  // (workRowHeightKey:durable 's<seq>' / turnwrap-cmd-pending 原样 / echo
  // 'e<gen>-*'),items.value 换代【不再全清】——稳定键持久累积(Telegram 式
  // 高度缓存,治 E1:旧"实例键全清"使缓存常态只剩视口 ~10 行,r_head 动辄
  // 数百 px 且每次跳转不同);会话切换/字号档变化仍全清('s<seq>' 跨会话重号、
  // 字号档整表高度失真)。('__streaming__' 由 R1 补偿回调写入,原样保留。)
  final Map<String, double> _itemHeights = {};
  Object? _heightsOwner;
  double _heightsScale = -1;
  String _heightsSid = '';
  int _heightsGen = 0; // G6(c):换代代号(echo 高度键命名空间)

  // G5(B5-2·方案A 第 1 项): 回合锚行 context 注册表(键 = G6(c) 稳定高度键)。
  // ValueKey 行无法直接寻址(设计报告 §5.1 改动点 1),_MeasuredRow 经 onContext
  // 上报登记;终验收敛循环按稳定键查表取 RenderBox 实测。读侧 _rowContextFor
  // 校验 mounted 自愈(防注销竞态残留);行滚出 cacheExtent 被 ListView 回收
  // 时 dispose 注销,登记只含视口±cacheExtent 内的行——查无 = 未物化。
  final Map<String, BuildContext> _rowContexts = {};

  // ── R3 定位条状态(D4 回合粒度 + F2/B2c 显隐 + F3/B2b 即时气泡)─────────────
  bool _railCanScroll = false; // 短对话/不可滚隐藏(ScrollMetricsNotification 驱动)
  bool _railVisible = false; // F2:可见条显隐(纯手势驱动:拖动认领浮出,松手延迟隐藏)
  bool _railDragging = false; // 拖动中(抑制 loadOlder,C5)
  double? _railDragY;
  int _railTargetTick = -1;
  bool _railBubbleShown = false;
  String _railBubbleText = '';
  Timer? _railHideTimer; // F2:可见条延迟隐藏(dragStart 必 cancel)
  // 列表区可用高(rail 的 LayoutBuilder 每帧写入)。_railOnDragStart 用它 +
  // 当前 items/streaming 重算刻度——条隐藏期间 items 换代后旧映射会过期。
  double _railLastHeight = 0;
  List<double> _railTicks = const [];
  // F7(B4-1)拍板:_railTickKeys 语义切换——改存"回合锚行 seq"(durable 行
  // 稳定;work_store 'kN' 连号 key 每次 _refold 从 0 重编,loadOlder 头部插入
  // 后旧 key 会漂移命中另一行);seq<0(pending/echo 合并行/头部遗留段段首行
  // /纯流式特例)回退 _railTickAnchorKeys 的 key 寻址兜底。
  List<int> _railTickKeys = const [];
  List<String> _railTickAnchorKeys =
      const []; // F7:seq<0 时回退用的锚行 key(与 keys 同序同步截断)
  int _jumpSeq = 0; // 连续跳转防串(新跳转作废旧校正;G6(a):抓定位条亦作废)
  // F4(B4-1):跳转动画在飞标志——_railJumpToTick 入口置 true、finally 复位
  // (所有路径含提前 return)。让路:流式补偿/锚定补偿遇它直接 return(不
  // 打断动画);抑制:loadOlder 判定跳转期间不补历史。作废路径(_send/
  // didUpdateWidget/回底)不动它,只 ++_jumpSeq 让跳转协程自行退出。
  bool _jumpActive = false;
  // G7(c)(B5-4): 同帧多点防护——折叠补偿在途标志。_runAnchoredToggle 入口置
  // (toggle 前),postFrame 补偿回调开头清(未注册补偿的提前 return 路径同步
  // 清)。pending 期间新点击只 toggle 不注册补偿:第一次点击的 postFrame 用
  // S0→S2 全量 dyBefore−dyAfter 一次补齐,防 fold2 §1.3 路径 B 的叠加虚增
  // (虚增量 = Σ前面各组 H,是 clamp 满滚甩底的第二触发源)。
  bool _anchoredPending = false;
  // G8(B5-3): 展开区高度缓存(key = 折叠行稳定键:turnwrap 组用 group.key、
  // tool 行用 workRowHeightKey 稳定键、FileEditsCard 二级用组 key + '/files',
  // 与 _itemHeights/_rowContexts 的稳定键精神同源)。展开 postFrame 校正时写
  // 实测 H_real;收起向预排直接命中(第二次起零 TextPainter 成本)。
  final Map<String, double> _expandHeightCache = {};
  // fold: 展开缓存的内容指纹——缓存值只对「生成它的内容」有效。同键跨
  // notes/toolRows/宽度/字号变化后若仍命中,预跳量会错得比估算更大(展开
  // 向吃缓存后尤其致命);指纹不符按未命中处理(重新估算/预排)。
  final Map<String, Object> _expandHeightSig = {};

  // ── stream:流式跟随/冻结(用户翻看时视口零写入)────────────────────────────
  // _following 是「几何」开关(是否跟随流式增量),_bottomMode 退回只管回底
  // 按钮显隐。退出跟随(拖动/抓定位条/跳中间刻度/折叠补偿离底)时把当前 live
  // 文本抓成快照,流式行以快照形式继续显示;冻结期 postFrame 补偿一律不写
  // 视口,50ms flush 只重建流式行内部(整列表不再 20Hz 重建)。
  // 快照必须挂 State:流式行持 GlobalKey 且滚出 cacheExtent 会被回收(F2),
  // 放行内再物化首帧会渲染 live 文本 → 整行高跳变。
  final ValueNotifier<bool> _following = ValueNotifier(true);
  bool _streamingActive = false; // 正文缓冲空↔非空翻转(整列表重建的唯一流式触发源)
  String _frozenStreamText = '';
  // 需求3:思维链冻结快照已随白块(_ReasoningSection)拔除——冻结分支不再
  // 渲染思维链,折叠头/展开区才是思考流的唯一出口。
  // G7(c)+stream: 本帧折叠锚定已写过视口——同帧流式补偿让路(双 postFrame 竞争)。
  bool _anchoredWroteThisFrame = false;
  // stream 观测:外层 items ValueListenableBuilder 的 build 次数(50ms flush
  // 不得触发整列表重建的回归断言)。
  int _listBuilds = 0;

  // ── fold 观测:预跳/校正写点计数与 TextPainter 估算调用计数 ──────────────
  int _anchorWriteCount = 0;
  int _estimateCalls = 0;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onTextChanged);
    // 需求3:思维链翻转监听——白块拔除后流式行不再感知思维链;翻转 setState
    // 服务的对象是折叠头(open 组)的「思考中」提示刷新。增量 delta 不再行内
    // 自监听(白块已删),只在翻转帧重建一次整列表。
    widget.work.streamingReasoning.addListener(_onReasoningChanged);
    // stream P1:正文也改行内增量渲染,整列表不再随 50ms flush 重建;逐 tick 的
    // 帧后测量/跟随补偿改由本监听器注册(时机与旧内层 VLB builder 等价:
    // notify → 本帧 build/layout → postFrame 测高)。
    widget.work.streamingText.addListener(_onStreamingChanged);
    _streamingActive = widget.work.streamingText.value.isNotEmpty;
  }

  /// 需求3:只在思维链缓冲空↔非空翻转时重建整列表——触发折叠头(open 组)
  /// 「思考中」提示的出现/消失;非翻转的增量变化静默(思考流不再推动任何
  /// 流式行渲染)。
  bool _reasoningActive = false;

  void _onReasoningChanged() {
    final active = widget.work.streamingReasoning.value.isNotEmpty;
    if (active != _reasoningActive && mounted) {
      _reasoningActive = active;
      setState(() {});
    }
  }

  /// stream:正文缓冲监听——两个职责。
  /// (1) 逐 tick 注册 postFrame:流式行高度采集(_itemHeights['__streaming__'],
  ///     定位条刻度/跳转估计用)+ 跟随补偿。旧实现靠内层
  ///     ValueListenableBuilder(streamingText) 每 flush 重建整个 ListView 来
  ///     注册本回调,那是 20Hz 全列表(含可见 markdown)重排的根因。
  /// (2) 空↔非空翻转:total 公式的行存在性变化(纯正文首帧行出现 / start
  ///     清空帧行消失),必须整列表重建一次——与 _onReasoningChanged 对称。
  void _onStreamingChanged() {
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _compensateStreamingAfterFrame(),
    );
    final active = widget.work.streamingText.value.isNotEmpty;
    if (active == _streamingActive) return;
    _streamingActive = active;
    // stream(复核修正):live 正文清空 = end/tail 交接——快照【无条件】作废,
    // 冻结态同样清(施工规格 steps stream 3 的字面语义;verdict 明确「本批只
    // 冻结流式进行中的增量」)。冻结期保留快照会让流式行与 durable 最终答案
    // 行同文本常驻(重复渲染),且 _railRawKeys/_railJumpTargetFor 会继续把
    // 已结束的冻结行计入高度(刻度/跳转估计偏大)。行随 end 消失、交接瞬间的
    // 位移是已知限制(P9:需 store 提供跨 refold 稳定行 uid,不在本批)。
    if (!active) {
      _frozenStreamText = '';
    }
    if (mounted) setState(() {});
  }

  /// stream:当前应渲染的流式正文——跟随态读 live,冻结态读快照。
  String get _visibleStreamingText =>
      _following.value ? widget.work.streamingText.value : _frozenStreamText;

  /// stream:跟随开关。false = 冻结(抓当前 live 文本做快照,视口零写入);
  /// true = 解冻(清快照,live 由行内 VLB 继续增量渲染)。解冻只允许
  /// 由显式动作驱动(回底按钮动画到位/拖动停底 ScrollEnd/发送/跳底/切会话),
  /// 不在 pixels 跨过 epsilon 的瞬间自动翻转——否则用户拖到底的最后几像素
  /// 会被 +H 顶一下。
  ///
  /// mounted 守卫:_exitBottomMode 会被 _onScrollNotification 在滚动通知里
  /// 调用(通知可能在 State dispose 之后才到达,如布局期 animation 收尾),
  /// dispose 已 `_following.dispose()`,此处不挡就是 "used after dispose"。
  void _setFollowing(bool v) {
    if (!mounted) return;
    if (v == _following.value) return;
    if (v) {
      _frozenStreamText = '';
    } else {
      _frozenStreamText = widget.work.streamingText.value;
    }
    _following.value = v;
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(_ChatView oldWidget) {
    super.didUpdateWidget(oldWidget);
    // G2: store 实例替换时把翻转监听挪到新 notifier
    if (!identical(oldWidget.work, widget.work)) {
      oldWidget.work.streamingReasoning.removeListener(_onReasoningChanged);
      widget.work.streamingReasoning.addListener(_onReasoningChanged);
      _reasoningActive = widget.work.streamingReasoning.value.isNotEmpty;
      oldWidget.work.streamingText.removeListener(_onStreamingChanged);
      widget.work.streamingText.addListener(_onStreamingChanged);
      _streamingActive = widget.work.streamingText.value.isNotEmpty;
    }
    // R2/C3 fork 直跳兜底(:1584 subscribe(child) 复用本 State,_ChatView 无
    // key):sessionId 变化时把"进会话默认底部"做成显式动作——置回底部模式并
    // jumpTo(0),不依赖 Flutter 复用行为(重挂 offset 未真机验证,scout-scroll E3)。
    if (oldWidget.sessionId != widget.sessionId) {
      _bottomMode = true;
      // stream:新会话回到跟随态,旧会话的冻结快照作废。本帧正在重建
      // (didUpdateWidget 内不 setState),直写字段即可。
      _frozenStreamText = '';
      _following.value = true;
      _railCanScroll = false;
      _railVisible = false; // F2:会话切换同步复位可见条
      _railDragging = false;
      _railDragY = null;
      _railBubbleShown = false;
      _railHideTimer?.cancel(); // F2:延迟隐藏 Timer 同步清理(防跨会话迟到回调)
      _railHideTimer = null;
      // F2(B4-2·A2):流式补偿基线随会话切换一并清零——旧会话流式行高度残留
      // 会污染新会话首次补偿的 dH(勘察 jitter §2.5 变体)。
      _streamingHeightBefore = null;
      _streamingRecycled = false;
      // F4(B4-1):作废在飞跳转(用户切换会话 = 最后意图优先,跳转协程下一轮
      // 守卫 seq 不匹配即退出),再 jumpTo(0) 直跳新会话底部。
      ++_jumpSeq;
      if (_scroll.hasClients) _scroll.jumpTo(0);
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_onTextChanged);
    // G2: 翻转监听随 State 生命周期摘除
    widget.work.streamingReasoning.removeListener(_onReasoningChanged);
    widget.work.streamingText.removeListener(
      _onStreamingChanged,
    ); // stream:逐 tick 补偿注册源
    _following.dispose(); // stream:跟随开关随 State 释放
    _controller.dispose();
    _scroll.dispose();
    _focus.dispose();
    _mentionDebounce?.cancel();
    _railHideTimer?.cancel(); // F2
    // a capture armed for THIS chat is void once we leave it (the viewfinder
    // banner disappears with the handshake)
    pendingWorkCapture.value = null;
    super.dispose();
  }

  // ── R1/R2/R3/R4 视口交互方法 ─────────────────────────────────────────────

  /// R2/C3:共享贴底判定(R1 补偿/R2 模式复用本方法;R3 因使用
  /// notification.metrics/局部 pos 直接走常量 kWorkBottomEpsilon,口径同源)。
  /// loading 期 ListView 不在树上 → hasClients false。
  bool isAtBottom() =>
      _scroll.hasClients && _scroll.position.pixels <= kWorkBottomEpsilon;

  void _exitBottomMode() {
    if (!_bottomMode && !_following.value) return;
    _bottomMode = false;
    // stream:_bottomMode 只管回底按钮显隐,_following 才是几何开关——退出
    // 底部模式 = 用户翻看意图,流式行必须在同一动作里冻结(否则 50ms flush
    // 继续把内容顶走)。全代码置 false 的唯一出口仍是本方法。
    _setFollowing(false); // 内部 setState(状态确有变化时)
    if (mounted) setState(() {}); // _bottomMode 的按钮显隐(幂等)
  }

  /// R2/C3:回底按钮路径——animateTo(0) + 置回底部模式。
  Future<void> _enterBottomMode() async {
    _bottomMode = true;
    if (mounted) setState(() {});
    if (isAtBottom()) {
      // 已在底:直接恢复跟随(冻结期攒下的 live 文本立刻透出)
      _setFollowing(true);
      return;
    }
    // F4(B4-1):作废在飞跳转(用户点回底 = 最后意图优先;回底 animateTo(0)
    // 方向与跳转动画相反,不作废会互相拉扯),跳转协程下一轮守卫即退出。
    ++_jumpSeq;
    await _scroll.animateTo(
      0,
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOutCubic,
    );
    // stream:动画到位且仍在底部模式才解冻——一按就解冻会让冻结期攒下的
    // 大段 live 文本在手指下瞬间把视口顶走;动画被用户打断(拖动 → 退出
    // 底部模式)时不得恢复跟随。
    if (!mounted || !_scroll.hasClients) return;
    if (_bottomMode && _scroll.position.pixels <= kWorkBottomEpsilon) {
      _setFollowing(true);
    }
  }

  /// R2/C3:用户滚动通知分流(R2 退出判定 + F1 贴底恢复 + loadOlder 抑制)。
  bool _onScrollNotification(ScrollNotification n) {
    // stream(复核修正):State 已释放(通知迟到/布局期活动收尾)时不再触碰
    // 状态机——_following 已 dispose,后续写 notifier 会抛 used-after-dispose。
    if (!mounted) return false;
    // D2:dragDetails != null 或 UserScrollNotification.direction 判定即退出,
    // 无位移阈值;R3 拖动 jumpTo(无 dragDetails)与键盘 metrics 修正(F11:
    // 代码无键盘写视口实现,键盘挤压由 SDK 自动修正 pixels)天然不触发。
    if (_bottomMode && workShouldExitBottomMode(n)) {
      _exitBottomMode();
    }
    // F1/B1:贴底自动恢复(与退出判定对称的入边)——[a]拖动中贴底手指未松、
    // [b]惯性/程序滚动结束停在底,均把"视口在视觉底"还原为底部模式。联防
    // (勘察 bugfix2-vis 1.3 已核):R3 定位条拖动不产生 ListView 的
    // ScrollNotification;jumpTo/animateTo 无 dragDetails 且跳中间不经过贴底;
    // R1 交接帧负 dH 拉进 epsilon / 键盘 metrics 修正贴底(F11:代码无键盘
    // 写视口实现,SDK 自动 clamp)属正确语义;loadOlder 判定
    // (最旧端 maxScrollExtent 端)与本分支(最新端)条件互斥。
    if (!_bottomMode &&
        _scroll.hasClients &&
        workShouldRestoreBottomMode(n, _scroll.position.pixels)) {
      _bottomMode = true;
      // stream:贴底恢复 = 恢复跟随(ScrollEnd/拖动停底是显式动作,安全)
      _setFollowing(true);
      if (mounted) setState(() {});
    }
    // C5:R3 定位条拖动期间抑制 loadOlder(<80px 判定)——拖动 jumpTo 把
    // pixels 拉向 maxScrollExtent 端会误触 loadOlder。
    // F4(B4-1):跳转动画期间同样抑制(!_jumpActive)——jumpTo/animateTo 的
    // didEndScroll 也发 ScrollEndNotification,跳旧端途中误触 loadOlder 会让
    // items 换实例+头部插入,高度缓存全清、锚行漂移,跳转落点崩坏。
    if (n is ScrollEndNotification &&
        !_railDragging &&
        !_jumpActive &&
        _scroll.hasClients &&
        _scroll.position.maxScrollExtent - _scroll.position.pixels < 80) {
      widget.work.loadOlder();
    }
    return false;
  }

  /// R3/D5:短对话隐藏(maxScrollExtent <= epsilon;C13 裁决口径:SDK 的
  /// maxScrollExtent 本身已是 max(0, 内容高−视口高))。metrics 通知(内容/
  /// 视口尺寸变化)驱动显隐,不进 R2 模式判定(禁 pixels 阈值)。
  bool _onRailMetrics(ScrollMetricsNotification n) {
    final can = n.metrics.maxScrollExtent > kWorkBottomEpsilon;
    if (can != _railCanScroll && mounted) {
      setState(() => _railCanScroll = can);
    }
    return false;
  }

  /// R1(C5/D1 + B4-2 修复):流式 flush 增量补偿——【唯一正当用途 = 底部模式
  /// 下的视觉跟随】。帧前值 _streamingHeightBefore 由上一轮补偿回调滚动写入;
  /// postFrame 现测 after。reverse 轴推演:流式行(builder index 0,视觉底)
  /// 增高 dH → 视口内旧内容上移 dH → pixels += dH 拉回。
  ///
  /// F1(B4-2·A1 拍板)入口判定链(依序,替代旧"几何窗口"单一判定——旧窗口
  /// = 流式行总高+250 随流式增长持续扩大,用户翻看历史期间 pixels 常态落在
  /// 窗口内,每 50ms flush 被拉一次,与手势/回底/跳转互搏):
  ///   (1) _jumpActive:跳转动画期间让路(F4 联防);
  ///   (2) !_following:用户已表达翻看意图(冻结态)一律不写视口(核心语义
  ///       ——无论滚多近都不补偿;stream 批起 _bottomMode 只管回底按钮
  ///       显隐,几何开关是 _following);
  ///   (3) isAtBottom:贴底 reverse 天然跟随,免代码;
  ///   (4) 原几何窗口(pixels<=流式行高+250)保留作二级保险——只放行
  ///       _bottomMode==true 且轻微浮游的状态(键盘挤压 viewport 等,
  ///       escalation jitter-1 拍板:浮游态保留补偿)。
  ///
  /// F2(B4-2·A2 拍板)回收基线三分支:流式行滚出 cacheExtent(默认 250,SDK
  /// viewport.dart:289)被 ListView 回收、GlobalKey 失效时 after==null——旧
  /// 实现写 null 基线,滚回后首个 flush 的 dH=+整行高,视口单帧猛跳整屏
  /// ("偶发剧烈难复现"的主力机理,勘察 jitter §2.4):
  ///   (b) after==null 且流式仍在进行 → 置 _streamingRecycled,【不动
  ///       before】,不补偿(行不在视口内无可见变化);
  ///   (c) after!=null 且 _streamingRecycled → 清标志、重建基线 before=after,
  ///       本帧 dH=0 放弃该次补偿(下一帧起恢复正常增量);
  ///   (a) after==null 且流式已结束(streamingText 空)→ 交接负 dH 分支
  ///       (H→0,_refreshTail 400ms 交接,B5)保持原语义;但回收态下基线已
  ///       过期,负 dH 属虚假补偿,一并丢弃并清基线。
  ///   (d) after!=null 正常 → before=after 走补偿判定链。
  ///
  /// G4(B5-1·M4)防御守卫:(a) 之外新加一条——after==null 且 agentRunning
  /// ==true(start 清空帧的结构性消失:end 交接时 agentRunning 已先置 false,
  /// 据此区分;G3 语义拆开后正文保留,只有纯思维链 step 才会落到这里)→ 清
  /// 基线直接 return,放弃该帧 dH,等重现帧重建基线。防浮游态吃到 ±整行高
  /// 的 dH 猛跳(与 F2(c) 重建基线的修复精神对齐)。
  /// 流式行首次出现(0→H)与交接帧对称,同由 (d)/(a) 公式覆盖。键盘零耦合
  /// (不接 viewInsets/observer,F11:代码无键盘写视口实现):键盘挤压视口的
  /// SDK metrics 自动修正不经 streamingText 变化、无 dragDetails,不进本
  /// 函数也不污染 R2 判定。
  void _compensateStreamingAfterFrame() {
    if (!mounted || !_scroll.hasClients) return;
    final ctx = _streamingRowKey.currentContext;
    double? after;
    if (ctx != null) {
      final ro = ctx.findRenderObject();
      if (ro is RenderBox && ro.hasSize) after = ro.size.height;
    }
    if (after != null) {
      _itemHeights['__streaming__'] = after; // R3 刻度/跳转共用(R1 顺手采集)
    } else {
      _itemHeights.remove('__streaming__');
    }
    // 需求3:流式行存在只看正文——白块拔除后思维链不再驱动任何行渲染
    // (思考流出口在折叠头/展开区);纯思维链 step 正文空时行整体缺席,
    // after==null 由下方 G4 守卫(agentRunning)兜住,不再计入 streamingActive。
    final streamingActive = widget.work.streamingText.value.isNotEmpty;
    if (after != null && _streamingRecycled) {
      // F2(c):回收后首次再物化——重建基线,本帧放弃补偿(避免旧基线参与
      // dH 注入整行高;下一帧起恢复正常增量补偿)。
      _streamingRecycled = false;
      _streamingHeightBefore = after;
      return;
    }
    if (after == null && streamingActive) {
      // F2(b):流式仍在进行但行已滚出 cacheExtent 被回收——保留最后已知
      // 基线【不写 null】(旧实现写 null,滚回时 dH=+整行高),置回收标志。
      _streamingRecycled = true;
      return;
    }
    if (after == null && _streamingRecycled) {
      // F2(a) 回收态特例:行已回收且流式结束——基线是回收前旧值,交接负
      // dH 属虚假补偿,丢弃并清基线(下次流式从 0→H 正常重建)。
      _streamingRecycled = false;
      _streamingHeightBefore = null;
      return;
    }
    // G4(B5-1·M4):start 清空帧的结构性消失守卫——agentRunning 在 start 置
    // true、end 置 false,after==null 且 agentRunning==true 即"行整行
    // unmount 而 end 交接未发生"(纯思维链 step 正文也空时仍会发生)。放弃
    // 该帧 dH 并清基线,等重现帧重建基线;防浮游态吃到 -整行高 的 dH 猛跳。
    // end 交接(agentRunning=false)维持现行负 dH 语义,不走本守卫。
    if (after == null && widget.work.agentRunning.value == true) {
      _streamingHeightBefore = null;
      return;
    }
    final before = _streamingHeightBefore;
    _streamingHeightBefore = after;
    // G7(c)+stream 同帧竞争:折叠锚定的 postFrame 本帧已(或即将)写视口时,
    // 流式补偿让路——同帧两次 jumpTo 会把锚定结果二次挪走。双条件缺一不可:
    // _anchoredPending 覆盖"锚定回调还没跑"(注册顺序先于本回调),
    // _anchoredWroteThisFrame 覆盖"锚定回调已写过但仍在同一帧"。
    // 命中即清帧标志(标志只对产生它的那一帧有效)。
    if (_anchoredPending || _anchoredWroteThisFrame) {
      _anchoredWroteThisFrame = false;
      return;
    }
    // stream P2:冻结(用户翻看)期间一律不写视口——替代旧 !_bottomMode 判定。
    // _bottomMode 现在只管回底按钮显隐;_following=false 才是几何冻结(拖动/
    // 抓定位条/跳中间刻度/折叠补偿离底都会置它)。
    if (!_following.value) return;
    // dH 以 0 为基线:两帧都不在 → 0(no-op);首次出现(before null, 0→H)与
    // 交接帧消失(after null, H→0 负向, B5 显式分支)统一由同一公式覆盖。
    final dH = (after ?? 0) - (before ?? 0);
    if (dH == 0) return;
    final pos = _scroll.position;
    // F1 状态窗口判定链(拍板,依序;替代旧几何窗口单一判定):
    if (_jumpActive) return; // (1) F4 联防:跳转动画期间让路,绝不打断 animateTo
    if (isAtBottom()) return; // (3) 贴底免代码(C3 共享判定;reverse 天然跟随)
    // (4) 原几何窗口作二级保险:仅放行"跟随态下的轻微浮游态"(键盘挤压
    // 等,escalation jitter-1 拍板保留补偿);异常浮游态不补偿。
    final window = math.max(before ?? 0, after ?? 0) + 250.0;
    if (pos.pixels > window) return;
    final target = (pos.pixels + dH).clamp(0.0, pos.maxScrollExtent);
    if ((target - pos.pixels).abs() > 0.5) pos.jumpTo(target);
  }

  /// R3/C4 + G6(c)(B5-2·escalation 2 拍板):高度缓存失效检查(builder 内调用)。
  /// items.value 换新实例(每条 durable 事件/每次折叠点击/400ms 交接都会发生)
  /// 【不再全清】:稳定键(`s<seq>`/turnwrap/cmd/pending)全表保留,行重建时
  /// _MeasuredRow 上报覆盖(行高变化场景),未重建的行保留旧实测高度;只清
  /// 短命 echo 键('e' 前缀,其 kN 源每次换代重编,旧代条目永不再命中)并递增
  /// 换代代号。会话切换/字号档变化仍全清。
  void _invalidateHeightsIfNeeded(List<WorkItem> items, double scale) {
    final sid = widget.work.subscribedId.value ?? '';
    final ownerChanged = !identical(_heightsOwner, items);
    final envChanged = _heightsScale != scale || _heightsSid != sid;
    _heightsOwner = items;
    _heightsScale = scale;
    _heightsSid = sid;
    if (envChanged) {
      _itemHeights.clear(); // G6(c):字号档/会话切换仍全清
      // fold:展开缓存同样随环境失效——'t1'/'s<seq>' 这类键跨会话重号、字号档
      // 改变整表高度失真;不清会把旧实测 H 当本会话真值,预跳量直接错。
      _expandHeightCache.clear();
      _expandHeightSig.clear();
    } else if (ownerChanged) {
      _heightsGen++; // G6(c):换代代号(echo 键命名空间)
      _itemHeights.removeWhere((k, _) => k.startsWith('e')); // G6(c):echo 键随代灭
      // fold:owner 换代(turn/end 重折)不清展开缓存——同组 key 跨 refold 稳定,
      // 保留才有"第二次展开零 TextPainter"(由指纹保证内容变化时不误用)。
    }
  }

  /// _MeasuredRow 上报落缓存(只写 Map,不触发 rebuild——测量单向)。
  void _onRowHeight(String key, double h) {
    _itemHeights[key] = h;
  }

  /// G6(c):当前代稳定高度键(workRowHeightKey 的 State 侧绑定,echo 键带换代代号)。
  String _rowHeightKey(WorkItem it) => workRowHeightKey(it, _heightsGen);

  /// G5:_MeasuredRow onContext 落注册表(present=false 走守卫注销——仅当登记
  /// 仍为注销行自己的 context,防同帧新一代同键行先登记被旧行误删)。
  void _onRowContext(String key, BuildContext context, bool present) {
    if (present) {
      _rowContexts[key] = context;
    } else if (identical(_rowContexts[key], context)) {
      _rowContexts.remove(key);
    }
  }

  /// G5:按稳定键读注册表(带 mounted 校验自愈,防注销竞态/泄漏残留)。
  BuildContext? _rowContextFor(String key) {
    final ctx = _rowContexts[key];
    if (ctx == null) return null;
    if (!ctx.mounted) {
      _rowContexts.remove(key);
      return null;
    }
    return ctx;
  }

  /// G10(B5-2 乙组)/终审观测钩子:私有 State 类无法被测试静态引用,单测经
  /// dynamic 调用直读内部态。
  @visibleForTesting
  Map<String, double> debugHeightsForTest() => Map.unmodifiable(_itemHeights);

  /// G6(a) 终审观测钩子:跳转作废计数(_jumpSeq)。
  @visibleForTesting
  int debugJumpSeqForTest() => _jumpSeq;

  /// G8(B5-3 丙组)终审观测钩子:展开高度缓存直读(预补偿收敛/缓存写入断言,
  /// G10 丙组用;同 debugHeightsForTest 先例——私有 State 类经 dynamic 直读)。
  @visibleForTesting
  Map<String, double> debugExpandCacheForTest() =>
      Map.unmodifiable(_expandHeightCache);

  /// 测试钩子:只清「展开高度实测缓存」,不动 _turnExpand/_open——精确复现
  /// live 组流式 rebuild 让展开点击的 postFrame 失配、缓存没写进来的点击时刻
  /// (字号档变化那种清法会连带重建工具行 State,_open 丢失,复现不出来)。
  void debugClearExpandCacheForTest() {
    _expandHeightCache.clear();
    _expandHeightSig.clear();
  }

  /// stream 观测钩子:外层 items ValueListenableBuilder 的 build 次数——50ms
  /// flush 不得触发整列表重建(增量只在流式行内部)。
  @visibleForTesting
  int debugListBuildsForTest() => _listBuilds;

  /// stream 观测钩子:当前是否跟随(几何冻结开关)。
  @visibleForTesting
  bool debugFollowingForTest() => _following.value;

  /// 命令目录观测钩子:面板当前持有的完整列表(1.2.0 回归用,不受面板视口
  /// 只懒构建前几条的影响)。
  @visibleForTesting
  List<WorkCommandInfo>? debugCommandListForTest() => _commandList;

  /// 文件草稿注入钩子:系统文件选择器在 widget 测试里没有可点路径,用它
  /// 直接造一份草稿,好把「草稿条 → files[] 发送帧」这一段锁进回归。
  @visibleForTesting
  void debugAddDraftFileForTest(Uint8List bytes, String name) {
    setState(() => _draftFiles.add(WorkSendFile(bytes: bytes, name: name)));
  }

  /// fold 观测钩子:预跳 + postFrame 校正的视口写点总数(一次 tap 应 ≤2)。
  @visibleForTesting
  int debugAnchorWriteCountForTest() => _anchorWriteCount;

  /// fold 观测钩子:实际走 TextPainter 估算的次数(第二次展开应 0)。
  @visibleForTesting
  int debugEstimateCallsForTest() => _estimateCalls;

  /// R3/D4 + F3/B2a:刻度原始高度与锚行序列(最旧→最新;回合粒度每回合一颗
  /// ——user/command 行为起点,turnwrap/answer 裸行/loose 工具行归当前回合,
  /// 连发用户动作行合并,流式行高度归最后一回合;归组规则见
  /// workRailTurnGroups)。F7(B4-1)拍板:返回三组同序序列——(高度, 锚行
  /// seq, 锚行 key);seq 是稳定寻址键(durable 行不被 _refold 重编),key 作
  /// seq<0 时的寻址兜底(纯流式首帧特例锚 '__streaming__')。高度缺失用已知
  /// 均值估计(无已知用 80;G6(b):均值剔 '__streaming__' 与 >3× 离群行)。
  (List<double>, List<int>, List<String>) _railRawKeys(
    List<WorkItem> items,
    String streaming,
  ) {
    final est = workRailHeightsEstimate(_itemHeights); // G6(b):剔流式行与离群
    // G6(c):行高查找走稳定高度键('__streaming__' 特判键同步保留);锚行 key
    // 寻址分量维持 it.key(F7 语义,与高度键解耦)。
    final heightsByRowKey = <String, double>{
      for (final it in items) it.key: _itemHeights[_rowHeightKey(it)] ?? est,
    };
    // 压缩前历史不进定位条(默认开):从最后一个 /compact 标记行起算。
    // heightsByRowKey 仍按全量 items 建表——纯 key 查表,裁剪不影响命中;
    // 流式行归最后一回合,天然落在裁剪后的末尾,不受起点影响。
    final railStart = widget.store.workRailSkipCompacted
        ? workRailCompactedStartIndex(items)
        : 0;
    final railItems = railStart > 0 ? items.sublist(railStart) : items;
    final groups = workRailTurnGroups(railItems, streaming, (key) {
      if (key == '__streaming__') {
        return _itemHeights['__streaming__'] ?? est; // G6(c) 特判键同步
      }
      return heightsByRowKey[key] ?? est;
    });
    return (
      groups.map((g) => g.$1).toList(),
      groups.map((g) => g.$3).toList(),
      groups.map((g) => g.$2).toList(),
    );
  }

  /// builder 序高度估计(index 0 = offset 0 端 = 视觉底/最新,含流式行)。
  /// F6(a):hasMoreHistory==false 时 builder 序最旧端还有一行 'history-end'
  /// 提示行('已到最早记录',itemCount 尾槽,无 _MeasuredRow 缓存行)——固定
  /// 估算常数 48px(11px 字号 + vertical:10×2 padding),计入后跳最旧端刻度
  /// 的估计与真实 maxScrollExtent 端点对齐(消除 ~50px 系统性偏小,收敛循环
  /// 才有 clamp(max) 稳定不动点)。
  List<double> _builderHeights(
    List<WorkItem> items,
    String streaming,
    double est, {
    bool includeHistoryEnd = false,
  }) {
    final h = <double>[];
    if (streaming.isNotEmpty) h.add(_itemHeights['__streaming__'] ?? est);
    for (var k = items.length - 1; k >= 0; k--) {
      h.add(_itemHeights[_rowHeightKey(items[k])] ?? est); // G6(c):稳定键查表
    }
    if (includeHistoryEnd) {
      h.add(kWorkHistoryEndRowEst); // F6(a):最旧端 'history-end' 行
    }
    return h;
  }

  /// R3/D5:跳转到刻度 index 对应行——顶对齐视口顶(16px 边距)。
  /// F5(B4-1)拍板:两跳改收敛循环——第一跳 animateTo(280ms,估计初值)后,
  /// postFrame 收敛循环(上限 3 轮);每轮守卫 mounted/seq/hasClients。
  /// G5(B5-2·方案A 第 2 项)拍板,判据升级为两阶段定位(业界 scroll_to_index /
  /// super_sliver_list 同构):每轮先查锚行是否物化(_rowContexts 注册表 /
  /// _streamingRowKey → RenderBox.hasSize 且顶缘 dy ∈ [−50, viewport+50]
  /// 带内)——物化则 RenderObject 实测钉位(彻底绕开前缀估计:r_head 结构性
  /// 不可观测,估计链"自洽收敛"≠视觉到位),|dy−16|<=0.5 收敛退出,否则
  /// jumpTo 一帧内到位 + 再等一帧复测一次(终验二轮,防 markdown 增高再漂),
  /// 两轮封顶后不再回估计链;未物化维持估计链 animateTo(140ms)。终验只发生
  /// 在 animateTo await 完成后的同一轮内(无在飞动画可被打断)。
  /// 实测对象语义:锚行顶缘 = 该行盒顶缘(turnwrap 锚 = 整组盒顶缘,与 R4
  /// 钉回一致);锚行高过视口维持顶对齐(escalation 4 拍板,真机验收后定)。
  /// 修正方向按 R4 钉回同族几何(reverse 轴 pixels+Δ ⇒ 顶缘 dy+Δ,fold
  /// §1.3 验算通过):拍板文本"jumpTo(pixels+delta)"的 delta=dy−16 是误差量,
  /// 修正取其相反数(pixels+(16−dy)),终值 = 锚行顶缘 16px(拍板验收判据
  /// 16px±0.5);clamp 两端后,跳底(px1<=epsilon)与最旧端物理不可达的修正
  /// 被 clamp 吸收为 no-op,不会把用户从语义落点拽走。
  /// indexWhere 找不到锚行 → 安静退出(不跳、无提示)。目标贴底(最新端/流式
  /// 行)视为回底(C3 转移:置回底部模式)。F4(B4-1):入口置 _jumpActive(流
  /// 式补偿让路、loadOlder 抑制),所有路径(含提前 return)经 finally 复位;
  /// 再次发起的新跳转/发送/回底/切会话/抓定位条(G6(a))用 _jumpSeq 作废旧循环。
  Future<void> _railJumpToTick(int tickIndex) async {
    if (!mounted || !_scroll.hasClients) return;
    if (tickIndex < 0 || tickIndex >= _railTickKeys.length) return;
    _jumpActive = true; // F4:跳转在飞
    try {
      final pos = _scroll.position;
      final seq = ++_jumpSeq; // 连续跳转/并发写点作废旧收敛循环
      final px1 = _railJumpTargetFor(tickIndex, pos);
      if (px1 == null) return; // F5:锚行不在 items → 安静退出(不跳、无提示)
      final landBottom = px1 <= kWorkBottomEpsilon;
      _bottomMode = landBottom; // 跳到视觉底 = 回底(C3 定标外第 6 转移点,已报备)
      // stream:跳底恢复跟随;跳中间刻度 = 浏览意图,冻结流式行(同一时刻
      // 快照 live 文本,落点估计与所见一致)。
      _setFollowing(landBottom);
      if (mounted) setState(() {});
      await pos.animateTo(
        px1,
        duration: const Duration(milliseconds: 280),
        curve: Curves.easeOutCubic,
      );
      // F5:postFrame 收敛循环(上限 3 轮)。每轮先等一帧(目标行物化 +
      // _MeasuredRow 帧后高度上报落缓存),再进入 G5 判据(物化→实测终验)或
      // 现估计链(F7:重新寻址/重估,items 换代后按 seq 寻址仍命中原锚行)。
      for (var round = 0; round < 3; round++) {
        if (!mounted || seq != _jumpSeq || !_scroll.hasClients) return;
        await _waitNextFrame();
        if (!mounted || seq != _jumpSeq || !_scroll.hasClients) return;
        // G5(B5-2·方案A 第 2 项):锚行物化带内 → 实测终验(见函数 doc)。
        final dy = _railMeasureAnchorDy(tickIndex, pos);
        if (dy != null) {
          final delta = dy - 16.0; // 顶缘误差(>0 = 锚行偏低)
          if (delta.abs() <= 0.5) return; // G5:终验收敛
          pos.jumpTo(
            (pos.pixels - delta).clamp(0.0, pos.maxScrollExtent),
          ); // G5:一帧内到位
          // G5:终验二轮——再等一帧复测一次,防 markdown 增高再漂。
          await _waitNextFrame();
          if (!mounted || seq != _jumpSeq || !_scroll.hasClients) return;
          final dy2 = _railMeasureAnchorDy(tickIndex, pos);
          if (dy2 != null && (dy2 - 16.0).abs() > 0.5) {
            pos.jumpTo(
              (pos.pixels - (dy2 - 16.0)).clamp(0.0, pos.maxScrollExtent),
            );
          }
          return; // G5:终验完成(两轮封顶),不再回估计链
        }
        // 未物化(或带外)→ 维持现估计链(F5)。
        final target = _railJumpTargetFor(tickIndex, pos);
        if (target == null) return; // 锚行被换代移出 items → 安静退出
        if ((target - pos.pixels).abs() <= 1.5) return; // 收敛到位
        await pos.animateTo(
          target,
          duration: const Duration(milliseconds: 140),
          curve: Curves.easeOut,
        );
      }
    } finally {
      _jumpActive = false; // F4:所有路径(含提前 return)复位
    }
  }

  /// F5:等待下一帧结束(收敛循环每轮重估前,给目标行物化与 _MeasuredRow 的
  /// postFrame 高度上报留一帧时间)。
  Future<void> _waitNextFrame() {
    final c = Completer<void>();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!c.isCompleted) c.complete();
    });
    return c.future;
  }

  /// G5(B5-2·方案A 第 2 项): 锚行物化实测——返回锚行盒顶缘相对视口盒顶缘的
  /// 视觉 dy;未物化/context 失效/未 layout/顶缘在带 [−50, viewport+50] 外
  /// (拍板的"物化"判据:滚出视口一带的行交回估计链)返回 null。
  /// 寻址与 _railJumpTargetFor 同源(seq 稳定键优先,key 兜底);流式锚
  /// ('__streaming__')走既有 _streamingRowKey GlobalKey 通道,WorkItem 锚按
  /// G6(c) 稳定键查 _rowContexts 注册表(_MeasuredRow onContext 登记)。
  double? _railMeasureAnchorDy(int tickIndex, ScrollPosition pos) {
    if (tickIndex < 0 || tickIndex >= _railTickAnchorKeys.length) return null;
    final anchorKey = _railTickAnchorKeys[tickIndex];
    BuildContext? ctx;
    if (anchorKey == '__streaming__') {
      ctx = _streamingRowKey.currentContext; // G5: 流式锚既有 GlobalKey 通道
    } else {
      final items = widget.work.items.value;
      final anchorSeq = tickIndex < _railTickKeys.length
          ? _railTickKeys[tickIndex]
          : -1;
      var k = -1;
      if (anchorSeq >= 0) {
        k = items.indexWhere((it) => (it.seq ?? -1) == anchorSeq);
      }
      if (k < 0) {
        k = items.indexWhere(
          (it) => it.key == anchorKey,
        ); // F7: seq<0/失配 → key 兜底
      }
      if (k < 0) return null;
      ctx = _rowContextFor(_rowHeightKey(items[k])); // G5+G6(c): 稳定键查注册表
    }
    if (ctx == null || !ctx.mounted) return null; // G5: 未物化/已失效 → 估计链
    final ro = ctx.findRenderObject();
    if (ro is! RenderBox || !ro.hasSize) return null;
    final vp = RenderAbstractViewport.maybeOf(ro);
    // RenderBox 与 RenderAbstractViewport 是兄弟分支,`vp is RenderBox` 不构成
    // 流提升(同 _runAnchoredToggle 写法),需先 as 收窄再判空。
    final vpBox = vp is RenderBox ? vp as RenderBox : null;
    if (vpBox == null || !vpBox.hasSize) return null;
    final dy =
        ro.localToGlobal(Offset.zero).dy - vpBox.localToGlobal(Offset.zero).dy;
    if (dy < -50 || dy > pos.viewportDimension + 50) return null; // G5: 物化带(拍板)
    return dy;
  }

  /// F5+F7:刻度 → 目标 pixels 估计(顶对齐 16px 边距;F6 的 includeHistoryEnd
  /// 与双侧 padding 修正在此生效)。返回 null = 锚行不在 items 内(F5 安静
  /// 退出)。每次调用都走完整寻址+估计链(不缓存任何中间量)。
  double? _railJumpTargetFor(int tickIndex, ScrollPosition pos) {
    final items = widget.work.items.value;
    // stream:冻结态用快照——刻度/跳转估计与用户所见一致(冻结期间 live 已
    // 增长的部分不在视口里,按 live 估会把落点算偏)。
    final streaming = _visibleStreamingText;
    final est = workRailHeightsEstimate(_itemHeights); // G6(b):剔流式行与 >3× 离群行
    // F7(B4-1):锚行寻址——seq>=0(durable 稳定键)优先按 seq 匹配;seq<0
    // (pending/echo 合并行/头部遗留段段首行/纯流式特例)或 seq 失配(items
    // 换代后该 seq 已不在窗内)回退 key 寻址兜底;两路都找不到 → null。
    final anchorSeq = tickIndex < _railTickKeys.length
        ? _railTickKeys[tickIndex]
        : -1;
    final anchorKey = tickIndex < _railTickAnchorKeys.length
        ? _railTickAnchorKeys[tickIndex]
        : '';
    final isStreamingTarget = anchorKey == '__streaming__';
    var k = -1;
    if (!isStreamingTarget) {
      if (anchorSeq >= 0) {
        k = items.indexWhere((it) => (it.seq ?? -1) == anchorSeq);
      }
      if (k < 0) {
        k = items.indexWhere((it) => it.key == anchorKey);
      }
      if (k < 0) return null;
    }
    final streamingFirst = streaming.isNotEmpty ? 1 : 0;
    final targetBuilder = isStreamingTarget
        ? 0
        : streamingFirst + (items.length - 1 - k);
    return estimateJumpPixels(
      builderHeights: _builderHeights(
        items,
        streaming,
        est,
        // F6(a):hasMoreHistory==false 时最旧端 'history-end' 行计入估计
        includeHistoryEnd: items.isNotEmpty && !widget.work.hasMoreHistory,
      ),
      targetBuilderIndex: targetBuilder,
      viewportExtent: pos.viewportDimension,
      maxScrollExtent: pos.maxScrollExtent,
    );
  }

  /// R3/D5 + F3/B2a:拖动停顿(800ms)后的摘要气泡文案——回合级:优先锚
  /// user/command 行文本首行(workRailClampSummary 约 80 字截断);锚行无文本
  /// 退本回合 wrapper 摘要(workRailSummaryFor 的 turnGroup 分支,到下一个
  /// 起点 user/command 行为止,不跨回合);锚行是头部遗留段 turnGroup / 兜底
  /// 均走 workRailSummaryFor 自身分支(含 command 的 commandName 兜底)。流式
  /// 行(纯流式首帧特例锚)= streamingText 首行。F7:寻址与 _railJumpTargetFor
  /// 同源(seq 稳定键优先,key 兜底),保证气泡显示的回合与松手跳转落点一致。
  String _railBubbleTextFor(int tickIndex) {
    if (tickIndex < 0 || tickIndex >= _railTickKeys.length) return '';
    final anchorKey = tickIndex < _railTickAnchorKeys.length
        ? _railTickAnchorKeys[tickIndex]
        : '';
    if (anchorKey == '__streaming__') {
      return workRailStreamingSummary(_visibleStreamingText);
    }
    final items = widget.work.items.value;
    final anchorSeq = _railTickKeys[tickIndex]; // F7:同源 seq 寻址
    var k = -1;
    if (anchorSeq >= 0) {
      k = items.indexWhere((it) => (it.seq ?? -1) == anchorSeq);
    }
    if (k < 0) {
      k = items.indexWhere((it) => it.key == anchorKey); // seq<0/失配 → key 兜底
    }
    if (k < 0) return '';
    final anchor = items[k];
    if ((anchor.kind == 'user' || anchor.kind == 'command') &&
        anchor.text.isNotEmpty) {
      return workRailClampSummary(anchor.text);
    }
    if (anchor.kind == 'turnGroup') return workRailSummaryFor(anchor);
    for (var i = k + 1; i < items.length; i++) {
      final it = items[i];
      if (it.kind == 'user' || it.kind == 'command') break; // 越过本回合边界
      if (it.kind == 'turnGroup') return workRailSummaryFor(it);
    }
    return workRailSummaryFor(anchor);
  }

  void _railHideBubble() {
    _railBubbleShown = false;
  }

  /// F2/B2c:可见条延迟隐藏(440ms:覆盖 _railJumpToTick 两跳 animateTo 的
  /// 指示期 280+140=420ms(work_screen.dart:1500/:1509)+20ms 余量,避免
  /// "松手 → 条瞬间消失 → 第二跳余段无指示"断档)。dragStart/tapDown 必须
  /// cancel 旧 Timer(防"按住时被上轮 Timer 隐藏"竞态)。
  void _railScheduleHide() {
    _railHideTimer?.cancel();
    _railHideTimer = Timer(const Duration(milliseconds: 440), () {
      _railHideTimer = null;
      if (!mounted) return;
      setState(() => _railVisible = false);
    });
  }

  // R3/B2c 手势(常驻透明命中层,behavior translucent 且只注册竖直 drag——
  // 轻点时 arena 里无 tap recognizer,tap 穿透给底下的按钮/列表控件,修复
  // "点贴边侧展开按钮被隐形条截走跳转";只有滑动超过 slop 才被命中层认领=
  // 激活定位条:条浮出+气泡立即出现,松手跳转后延迟隐藏。显隐纯手势驱动;
  // 命中层贴哪一侧由偏好决定(默认左,见 workRailOnLeft)。

  void _railOnDragStart(DragStartDetails d) {
    // stream:抓定位条 = 显式浏览意图——同一动作退出跟随(冻结流式行),
    // 否则拖动期间 50ms flush 仍在补偿视口,与手指互搏。
    _exitBottomMode();
    _railHideTimer?.cancel(); // F2:同帧浮出 + 作废上轮隐藏 Timer
    ++_jumpSeq; // G6(a)(B5-2): 用户抓住定位条 = 取消跳转意图——在飞收敛循环下一轮守卫即退出,不再抢回视口(design §2.6a)
    // 条隐藏期间 items/streaming 可能已换代,旧 _railTicks 会过期(命中层
    // 常驻,手势映射必须新鲜:B2c 关键陷阱)。这里用「上一帧列表区高度 +
    // 当前 items/_visibleStreamingText」重算,写入规则与 build 内 2864-2876
    // 同款(均匀刻度物理极限截断时保最新端,seq/key 两组同序截断)。
    final (raw, seqs, anchorKeys) = _railRawKeys(
      widget.work.items.value,
      _visibleStreamingText,
    );
    final ticks = layoutRailTicks(raw, _railLastHeight);
    _railTicks = ticks;
    if (seqs.length > ticks.length) {
      _railTickKeys = seqs.sublist(seqs.length - ticks.length);
      _railTickAnchorKeys = anchorKeys.sublist(
        anchorKeys.length - ticks.length,
      );
    } else {
      _railTickKeys = seqs;
      _railTickAnchorKeys = anchorKeys;
    }
    _railDragging = true;
    _railDragY = d.localPosition.dy;
    _railTargetTick = railTickIndexAtY(_railTicks, d.localPosition.dy);
    _railVisible = true; // slop 认领后与指示同帧浮出(开始滑动才出现)
    // F3/B2b:气泡立即出现(用户拍板:不要延时)——认领瞬间即出,随拖动跟随。
    _railBubbleShown = true;
    _railBubbleText = _railBubbleTextFor(_railTargetTick);
    if (mounted) setState(() {});
  }

  void _railOnDragUpdate(DragUpdateDetails d) {
    if (!_railDragging) return;
    _railDragY = d.localPosition.dy;
    _railTargetTick = railTickIndexAtY(_railTicks, _railDragY!);
    // 气泡 tooltip 跟随:更新目标刻度与文本(已经显示中,无计时逻辑)。
    _railBubbleText = _railBubbleTextFor(_railTargetTick);
    if (mounted) setState(() {});
  }

  void _railOnDragEnd(DragEndDetails d) {
    _railDragging = false;
    _railDragY = null;
    _railHideBubble();
    if (mounted) setState(() {});
    _railScheduleHide(); // F2:延迟隐藏,覆盖两跳 animateTo 指示期
    _railJumpToTick(_railTargetTick); // 松手才跳(D5)
  }

  void _railOnDragCancel() {
    // 认领后被系统抢走(来电/切后台)的收尾:_railVisible 已浮出,必须调度
    // 隐藏防残留。
    _railDragging = false;
    _railDragY = null;
    _railHideBubble();
    if (mounted) setState(() {});
    _railScheduleHide();
  }

  /// R4(brief-1 R4.2/C6):通用锚点补偿——点击前测被点击行相对视口顶的视觉
  /// dy,toggle 后 postFrame 复测,把被点击行钉回原视口位置(其余内容在下方
  /// 推开/收回)。headContext 就是被点击行自身(_ToolRow/_TurnGroupRow 组头/
  /// _FileEditsCard 按钮各传各的 context,fold 报告 §2.3 已核);测量不跨帧
  /// 持 RenderObject 实例(帧后重新 findRenderObject,context 失效则放弃)。
  ///
  /// F10(B4-4 拍板):旧实现三分支(视口内钉回/最小露出/贴顶)收敛为单分支
  /// "钉回点击行"。用户预期 = "点击行固定、下方推开/收回";dyBefore/dyAfter
  /// 实测差天然等于内容变化量,无需预知 ΔH;reverse delta 公式勘测已验算
  /// 通过(fold §1.3,方向没算反)。目标 pixels 计算抽纯函数
  /// workAnchoredJumpTarget(单测消费)。
  ///
  /// 一帧闪烁口径(G8/B5-3 拍板,替代旧"默认位置先上屏一帧再修正"):toggle()
  /// 前做预补偿——预排/缓存展开区高度 H_est,先 jumpTo(pixels ± H_est) 再
  /// toggle(),F+1 帧即"钉回后"画面(残差 = H_est−H_real);postFrame 公式
  /// 数学自动收敛 p2 = pixels0 + H_real(fold2 §2.2 验算,预补偿与否终值
  /// 恒等),故 postFrame 校正逻辑零改动。H_est 来源:缓存(上次展开实测,
  /// 收起向直接命中)优先,未命中 TextPainter 预排(_anchoredPreEstimate,
  /// 预排失败退化为现状一帧)。
  ///
  /// 收起 clamp 触底口径(G7(a)/B5-4 拍板,替代旧"贴底是唯一正确解"的无条件
  /// 贴边):clamp 截断量 ≤ 视口高时保留 F10 贴边语义;截断量 > 视口高 =
  /// maxScrollExtent 估计失真或补偿量虚增,物理上钉不回——放弃 jumpTo 保留
  /// 默认行为,优于瞬移最旧端(SliverList index 0 起全量 walk 白屏 +
  /// loadOlder 误触,fold2 §1.4-§1.5)。判定抽纯函数 workAnchoredJumpAbandon。
  ///
  /// 甩底防护三件(G7/B5-4):(a) 上述阈值放弃;(b) 预补偿与补偿两处 jumpTo
  /// 均围 _jumpActive——jumpTo 同步发 didEndScroll,围栏期间 loadOlder 判定
  /// (!_jumpActive 护栏)自动生效,甩底不再误触 loadOlder 头插历史;(c) 同帧
  /// 多点防护 _anchoredPending——pending 期间新点击只 toggle 不补偿,第一次
  /// 点击的 postFrame 以 S0→S2 全量差一次补齐,防路径 B 叠加虚增。
  void _runAnchoredToggle(BuildContext headContext, VoidCallback toggle) {
    // G7(c): 同帧多点防护——pending 期间新点击只 toggle 不补偿。
    if (_anchoredPending) {
      toggle();
      return;
    }
    // stream+G7(c): 新的一次锚定动作开启新帧窗口——上一帧的"已写"标志作废。
    _anchoredWroteThisFrame = false;
    final pos = _scroll.hasClients ? _scroll.position : null;
    double? dyBefore;
    double? headWidth;
    if (pos != null && headContext.mounted) {
      final headBox = headContext.findRenderObject();
      final vp = headBox == null
          ? null
          : RenderAbstractViewport.maybeOf(headBox);
      // RenderBox 与 RenderAbstractViewport 是 RenderObject 下的兄弟分支，`vp is RenderBox`
      // 不构成流提升（目标类型不是当前类型的子类型），需先 as 收窄再判空。
      final vpBox = vp is RenderBox ? vp as RenderBox : null;
      if (headBox is RenderBox &&
          headBox.hasSize &&
          vpBox != null &&
          vpBox.hasSize) {
        dyBefore =
            headBox.localToGlobal(Offset.zero).dy -
            vpBox.localToGlobal(Offset.zero).dy;
        headWidth = headBox.size.width; // G8: 预排宽度来源(行盒宽)
      }
    }
    // G8: 预补偿——toggle 前把视口先滚到"钉回后"位(F+1 帧即正确画面)。缓存
    // 命中(上次展开实测)优先,未命中 TextPainter 预排;方向:展开 +H_est /
    // 收起 −H_est(reverse 几何,pixels+Δ ⇒ 顶缘 dy+Δ)。rail 跳转在飞让路
    // (F4 联防同款,不打断 animateTo)。
    final pre = (pos != null && dyBefore != null && !_jumpActive)
        ? _anchoredPreEstimate(headContext, headWidth)
        : null;
    final pixels0 =
        pos?.pixels ??
        0.0; // G8: 缓存写入基准(postFrame 读,恒等式 p2Target−pixels0 = 实测 ΔH)
    if (pre != null && pos != null) {
      // fold:展开向预补偿的上界需要「展开前内容总高」——短会话(maxScrollExtent
      // ==0)旧实现一律 clamp 到旧 max,预补偿整段作废,首帧残差 = 整段 ΔH。
      // 内容总高 = builder 序全部行高估计和 + ListView padding(vertical 8×2)。
      final contentEst =
          _builderHeights(
            widget.work.items.value,
            _visibleStreamingText,
            workRailHeightsEstimate(_itemHeights),
            includeHistoryEnd:
                widget.work.items.value.isNotEmpty &&
                !widget.work.hasMoreHistory,
          ).fold<double>(0.0, (a, b) => a + b) +
          16.0;
      final target = pre.$1 ? pos.pixels + pre.$2 : pos.pixels - pre.$2;
      // fold(复核修正,verdict fold correction 1):先显式算「展开后可滚量」估计
      // newMaxEst = 内容估计 + ΔH − 视口。newMaxEst == 0 = 展开后仍不足视口,
      // 任何正 pixels 都会被下一帧 applyContentDimensions 拉回(一帧白区 +
      // 回弹),此时直接跳过预跳、不写视口——短会话高估(未物化行按均值 80)
      // 也不会再制造越界帧。
      final newMaxEst = pre.$1
          ? math.max(0.0, contentEst + pre.$2 - pos.viewportDimension)
          : pos.maxScrollExtent;
      final skipPreJump = pre.$1 && newMaxEst <= 0.5;
      final upper = workAnchoredPreCompUpper(
        expanding: pre.$1,
        maxScrollExtent: pos.maxScrollExtent,
        hEst: pre.$2,
        estimatedContentHeight: contentEst,
        viewportDimension: pos.viewportDimension,
      );
      final clamped = target.clamp(0.0, math.max(0.0, upper)).toDouble();
      // G8: 预补偿自身的 clamp 截断量超视口 → 放弃预补偿(与 G7(a) 同判据),
      // toggle 后 postFrame 校正兜底。
      if (!skipPreJump && (target - clamped).abs() <= pos.viewportDimension) {
        // G7(b): 预补偿 jumpTo 同围 _jumpActive——didEndScroll 的 loadOlder
        // 判定(!_jumpActive 护栏)自动生效。
        _jumpActive = true;
        try {
          pos.jumpTo(clamped);
          _anchorWriteCount++; // fold 观测:预跳写点
          // fold:预跳越过「展开前」的 max(短会话/旧端展开放开上界的代价)时,
          // jumpTo 会顺手起一个"回到旧 max"的 ballistic——下一帧布局把 max
          // 抬高后它仍会把 pixels 拖回旧值(视觉回弹),并在结束时多发一次
          // ScrollEnd(贴旧端时命中 loadOlder 判定)。goIdle 终止该 activity,
          // pixels 原地保留,新 max 生效后即为目标位。
          if (clamped > pos.maxScrollExtent + 0.5) {
            final delegate = pos is ScrollActivityDelegate
                ? pos as ScrollActivityDelegate
                : null;
            delegate?.goIdle();
          }
        } finally {
          _jumpActive = false;
        }
      }
    }
    _anchoredPending = true; // G7(c): 补偿在途(postFrame 开头清;无补偿路径立即清)
    toggle();
    if (pos == null || dyBefore == null) {
      _anchoredPending = false; // G7(c): 未注册 postFrame,立即清防标志卡死
      return;
    }
    final dyBeforePx = dyBefore; // 可变捕获变量的提升不进闭包，快照成 final 再用
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _anchoredPending = false; // G7(c): 补偿回调开头清(任何 return 之前)
      // F4(B4-1)联防(fold 报告 escalation 2):跳转动画在飞时锚定补偿让路
      // ——它的 jumpTo 会拦腰打断 animateTo(用户看到"先顿一下"),概率窗口
      // 极小但代价确定,直接放弃本次补偿。
      if (_jumpActive) return;
      if (!mounted || !_scroll.hasClients || !headContext.mounted) return;
      final headBox2 = headContext.findRenderObject();
      final vp2 = headBox2 == null
          ? null
          : RenderAbstractViewport.maybeOf(headBox2);
      final vpBox2 = vp2 is RenderBox
          ? vp2 as RenderBox
          : null; // 兄弟分支 is 不提升，同上
      if (headBox2 is! RenderBox ||
          !headBox2.hasSize ||
          vpBox2 == null ||
          !vpBox2.hasSize) {
        return;
      }
      final dyAfter =
          headBox2.localToGlobal(Offset.zero).dy -
          vpBox2.localToGlobal(Offset.zero).dy;
      // F10(B4-4):单分支钉回——p2 = pixels + (dyBefore − dyAfter),被点击
      // 行钉回原视口位置,其余内容在下方推开/收回;clamp 上界 = 收起时更新端
      // 内容不足以填满视口,物理上钉不回(贴底是唯一正确解),下界 = 0。
      final p2Target =
          pos.pixels + (dyBeforePx - dyAfter); // G7(a): 未 clamp 理想钉回位(缓存写入基准)
      final p2 = workAnchoredJumpTarget(
        pixels: pos.pixels,
        dyBefore: dyBeforePx,
        dyAfter: dyAfter,
        maxScrollExtent: pos.maxScrollExtent,
      );
      // G8: 实测 ΔH 写展开缓存(恒等式 p2Target − pixels0 = 本次 toggle 真实
      // 高度变化;预补偿平移同时进 dyAfter 与 pixels,不影响该恒等式。收起为
      // 负值,取绝对值统一存"展开增量")。第二次展开/收起预排零 TextPainter。
      // 指纹同步落盘:缓存只对生成它的内容(notes/toolRows/文件/宽度/字号)有效。
      final cacheKey = pre?.$3;
      final cacheSig = pre?.$4;
      if (cacheKey != null && cacheSig != null) {
        final dh = p2Target - pixels0;
        if (dh.abs() > 0.5) {
          _expandHeightCache[cacheKey] = dh.abs();
          _expandHeightSig[cacheKey] = cacheSig;
        }
      }
      // G7(a)(B5-4): 阈值放弃——clamp 截断量超视口高 = maxScrollExtent 估计
      // 失真或补偿量虚增,物理上钉不回;放弃 jumpTo 保留默认行为,优于瞬移
      // 最旧端白屏 + loadOlder 误触(fold2 §1.5)。放弃时 pixels 未动,无底部
      // 模式同步(下方 F10 段语义不变)。
      if (workAnchoredJumpAbandon(
        p2Target: p2Target,
        p2Clamped: p2,
        viewportDimension: pos.viewportDimension,
      )) {
        return;
      }
      // fold:1.0px 死区——亚像素差二次写点会在末帧产生可感微跳;判定抽纯函数
      // workAnchorNeedsCorrection(单测直测)。
      if (workAnchorNeedsCorrection(p2: p2, pixels: pos.pixels)) {
        // G7(b): 折叠补偿 jumpTo 围 _jumpActive——jumpTo 同步发 didEndScroll,
        // 围栏期间 loadOlder 判定(!_jumpActive 护栏)自动生效,甩底不再误触
        // loadOlder 头插历史(用户只是展开折叠行,没有滚动意图)。
        _jumpActive = true;
        try {
          pos.jumpTo(p2);
          _anchorWriteCount++; // fold 观测:校正写点
          // stream:写点标记——同帧后续的流式补偿让路(双 postFrame 竞争)。
          _anchoredWroteThisFrame = true;
          // 帧作用域:微任务在 postFrame 队列之后、下一帧之前跑,标志不会滞留
          // 到后续帧误吞流式补偿(不同帧就不存在同帧竞争)。
          scheduleMicrotask(() {
            _anchoredWroteThisFrame = false;
          });
        } finally {
          _jumpActive = false;
        }
      }
      // F10:贴底时点折叠,补偿会离底(pixels 进 epsilon 之上),同步退出底部
      // 模式让回底按钮出现——jumpTo 无 dragDetails 不触发退出判定(R2 禁
      // pixels 阈值判退出),必须显式同步;先例 = _railJumpToTick 跳底置回
      // (C3 定标外转移点,已报备)。stream:走 _exitBottomMode() 同一动作冻结
      // 流式行(离底 = 浏览意图,不允许 50ms flush 再把锚定结果顶走)。
      if (mounted && _bottomMode && pos.pixels > kWorkBottomEpsilon) {
        _exitBottomMode();
      }
    });
  }

  /// G8(B5-3): 预排/取缓——返回 (expanding, H_est, cacheKey, 内容指纹) 或
  /// null(退化现状一帧,postFrame 校正兜底)。识别三类折叠行(同库私有类型
  /// 直读):_TurnGroupRow(组头,headContext = 组 element)、_ToolRow
  /// (StatefulElement.state 读 _open)、_FileEditsCard(按钮 Builder context
  /// 经 findAncestorStateOfType 找卡片 State)。方向 = toggle 前状态取反。
  ///
  /// fold 修订(展开首帧抖动根因):旧实现只让「收起向」吃缓存,展开向每次
  /// 都重新估算,首帧残差 = |H_est − H_real| 直接上屏,postFrame 再补 → 一帧
  /// 错位+一帧回弹。现在两个方向都先试缓存,但缓存必须同时命中「内容指纹」
  /// (notes 文本 / 组内工具行高度键 / 文件列表 / 宽度 / 字号缩放)——内容
  /// 变了就按未命中处理,重新估算(宁可估算也不拿过期实测值预跳)。
  /// **但估算只服务展开向**:收起向(toggle 前已 expanded)缓存缺失/指纹不符
  /// 一律返回 null 放弃预补偿——估算公式描述的是展开增量,把它用在收起点上
  /// 等于把「收起」误判成「展开」,预跳 pixels+H 越界后会被折叠收缩的新
  /// maxScrollExtent clamp 到最旧端(会话最上头)。
  ///
  /// 估算用「真实生效样式」:TextPainter 预排传入 DefaultTextStyle.merge 后
  /// 的 style(含 theme 的 height 1.43 等),与真实 Text 同源,消掉历史
  /// ~3-5px/行的系统性少算。任何异常捕获返回 null(拍板:预排失败退化为现状)。
  (bool, double, String, Object)? _anchoredPreEstimate(
    BuildContext headContext,
    double? headWidth,
  ) {
    try {
      final w = headContext.widget;
      final scaler =
          MediaQuery.maybeTextScalerOf(headContext) ?? TextScaler.noScaling;
      // fold:真实生效样式(base = 该行的 DefaultTextStyle,Material 的
      // bodyMedium 带 height 1.43;TextStyle.merge 保留 base.height)。
      final base = DefaultTextStyle.of(headContext).style;
      TextStyle eff(TextStyle s) => base.merge(s);
      final wRound = (headWidth ?? 0).round();
      if (w is _TurnGroupRow) {
        final key = w.group.key;
        // 指纹:任何影响展开区高度的内容变化都会换 sig(见 doc)。复核修正:
        // 组内 tool 行从不被 _MeasuredRow 上报(_itemHeights 恒缺 → 旧指纹恒
        // '-1'),工具名/状态(运行中→完成/出错)变化不进指纹,收起向会拿旧
        // 实测 H 预跳 → 补上 toolName + 状态标记。
        final sig = Object.hash(
          wRound,
          scaler.scale(11.0),
          scaler.scale(12.0),
          scaler.scale(24.0),
          // 需求3:思考段进指纹——reasoningRows 变化(落段/清空)不换 sig 会
          // 让收起向拿到旧实测 H 预跳,破坏折叠锚定补偿。
          w.group.reasoningRows.map((r) => r.text).join('\u0000'),
          w.group.notes.map((n) => n.text).join('\u0000'),
          w.group.toolRows
              .map((t) {
                final k = _rowHeightKey(t);
                final state = t.toolOk == null
                    ? 'r'
                    : (t.toolOk == true ? 'ok' : 'err');
                return '$k:${_itemHeights[k] ?? -1}:${t.toolName ?? ''}:$state';
              })
              .join('|'),
          w.group.fileEdits.map((f) => '${f.path}\u0001${f.display}').join('|'),
        );
        final cached = _expandHeightCache[key];
        final expanded = w.work.isGroupExpanded(w.group);
        if (cached != null && cached > 0 && _expandHeightSig[key] == sig) {
          // 缓存命中:方向仍按 toggle 前状态(展开/收起共用同一实测 H)。
          return (!expanded, cached, key, sig);
        }
        if (expanded) {
          // 收起向:cached==null(本次展开从未成功实测——live 组流式 rebuild
          // 常让 postFrame 的 headContext 失配,缓存写不进来)或指纹不符
          // (展开期间内容变了)都不可信,一律放弃预补偿,交给 postFrame 校正。
          // 绝不能落到下面的估算分支:那里方向是「展开向」的,而实际在收起,
          // 预跳 pixels+H 会越过当前 max;下一帧折叠把 max 收缩,越界 pixels
          // 被 clamp 到新 max = 瞬移会话最上头(本 bug 的根因)。
          return null;
        }
        if (headWidth == null || headWidth <= 0) return null;
        _estimateCalls++; // fold 观测:实际走 TextPainter 估算
        final h = workTurnGroupExpandHeight(
          noteTexts: [for (final n in w.group.notes) n.text],
          reasoningTexts: [
            for (final r in w.group.reasoningRows) r.text,
          ], // 需求3:思考小节进预排
          fileEditCount: w.group.fileEdits.length,
          toolRowCount: w.group.toolRows.length,
          colWidth: headWidth - 2, // 组容器 border 1×2
          textScaler: scaler,
          // fold:组内工具行不再吃常数 30——_itemHeights 只由列表顶层
          // _MeasuredRow 上报,组内行从不被测量;这里按真实样式预排折叠态高。
          toolRowHeight: (i) {
            final t = w.group.toolRows[i];
            final measured = _itemHeights[_rowHeightKey(t)];
            if (measured != null) return measured; // G6(c) 稳定键实测优先
            return workToolRowCollapsedHeight(
                  toolName: t.toolName ?? '',
                  stateLabel: t.toolOk == null
                      ? '运行中'
                      : t.toolOk == true
                      ? '完成'
                      : '出错',
                  nameStyle: eff(
                    const TextStyle(fontSize: 13, fontFamily: 'monospace'),
                  ),
                  stateStyle: eff(const TextStyle(fontSize: 11)),
                  textScaler: scaler,
                ) ??
                kWorkToolRowCollapsedEst;
          },
          noteStyle: eff(const TextStyle(fontSize: 12, height: 1.4)),
          labelStyle: eff(const TextStyle(fontSize: 11)), // 需求3:小节标签行样式
          headerStyle: eff(const TextStyle(fontSize: 12)),
          fileRowStyle: eff(
            const TextStyle(fontSize: 12, fontFamily: 'monospace'),
          ),
          buttonStyle: eff(const TextStyle(fontSize: 11)),
        );
        if (h == null || h <= 0) return null;
        return (true, h, key, sig);
      }
      if (w is _ToolRow) {
        if (headContext is! StatefulElement) return null;
        final st = headContext.state as _ToolRowState;
        final key = _rowHeightKey(w.item);
        final sig = Object.hash(
          wRound,
          scaler.scale(12.0),
          scaler.scale(11.0),
          w.item.argsText ?? '',
          w.item.resultText ?? '',
        );
        final cached = _expandHeightCache[key];
        if (cached != null && cached > 0 && _expandHeightSig[key] == sig) {
          return (!st._open, cached, key, sig);
        }
        if (st._open) return null; // 收起向:cached 缺失/指纹不符一律放弃(估算分支方向是展开向)
        if (headWidth == null || headWidth <= 0) return null;
        _estimateCalls++; // fold 观测
        final h = workToolRowExpandHeight(
          argsText: w.item.argsText,
          resultText: w.item.resultText,
          // fold:SelectableText 排版宽 = 可见宽 − 24 − caret 3(RenderEditable)。
          textWidth: headWidth - 24 - kWorkSelectableTextCaretMargin,
          textScaler: scaler,
          labelStyle: eff(const TextStyle(fontSize: 11)),
          bodyStyle: eff(
            const TextStyle(
              fontSize: 12,
              fontFamily: 'monospace',
              height: 1.35,
            ),
          ),
        );
        if (h == null || h <= 0) return null;
        return (true, h, key, sig);
      }
      // _FileEditsCard 二级展开:headContext 是按钮 Builder 的 context(其
      // widget 是 Builder 而非卡片 widget,w is _FileEditsCard 不命中)——经
      // findAncestorStateOfType 定位卡片 State(祖先链向上第一个命中,不跨组;
      // _ToolRow/_TurnGroupRow 的 context 祖先链不含 _FileEditsCardState,
      // 无误命中),故检测置于 widget is 判定之外。
      //
      // fold(复核修正):这里刻意【不做预补偿】。锚是卡片底部的二级按钮,而
      // `_allOpen` 只改「按钮之前」的文件行数——reverse 列表里卡片底缘挂在
      // 固定 offset 上,卡高 +42 是向上长,按钮自身屏幕位置不变(实测
      // dyBefore==dyAfter,prePx 预跳多少就被 postFrame 拉回多少)。旧实现按
      // 「卡高变化」估 extra×(rowH+4) 先推按钮一拍再拉回 = 一帧 42px 抖动。
      // 二级展开的位移对「内容在上方」的行是正常增长,不需要钉住按钮。
      if (headContext.findAncestorStateOfType<_FileEditsCardState>() != null) {
        return null; // postFrame 仍会实测 dyBefore/dyAfter(≈0)兜底
      }
      return null;
    } catch (_) {
      return null; // G8: 预排失败(异常/类型不符)退化为现状
    }
  }

  /// R2 回底按钮(C3:animateTo(0) + 置回底部模式)。新增 UI 用 PLColors
  /// 深色档等价现值(C10/契约 1),禁硬编码色。
  ///
  /// 1.2.3：按钮本体拆到 [_ScrollToBottomButton]，它在「回答正在生成」时
  /// 于边缘画一圈旋转的亮弧（只订阅 busy 翻转，不牵动整列表重建）。
  Widget _scrollToBottomButton(BuildContext context) =>
      _ScrollToBottomButton(work: widget.work, onTap: _enterBottomMode);

  void _leaveSession() {
    dismissKeyboard(); // 退回列表前收键盘(composer 可能仍持有焦点)
    // leaves ALSO tell the host (empty session_subscribe normalizes to null
    // there): without the frame the host keeps us subscribed to the old chat
    // forever and the devices sheet's "who is watching" tiers rot (lane-08 §7)
    widget.work.leaveSession();
  }

  // ── suggestion triggers ──────────────────────────────────────────────────

  static bool _isWs(int c) => c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D;

  /// Detect a `/` or `@` token under the caret and raise the matching panel.
  /// Mirrors the desktop composer's trigger rules: `/` only at the very start
  /// of the draft, `@` anywhere but only as a standalone token start (an @
  /// glued to letters, like an email, can never begin a whitespace-bounded
  /// token so it naturally never triggers).
  void _onTextChanged() {
    final value = _controller.value;
    final text = value.text;
    final sel = value.selection;
    if (!sel.isValid || !sel.isCollapsed || sel.baseOffset > text.length) {
      _hideSuggest();
      return;
    }
    final pos = sel.baseOffset;
    var start = pos;
    while (start > 0 && !_isWs(text.codeUnitAt(start - 1))) {
      start--;
    }
    final token = text.substring(start, pos);
    if (token.startsWith('/') && start == 0) {
      // 1.2.1:命令/技能 chip 已在前时不再弹面板——两者都唯一且必须留在消息
      // 最前,换一个先点掉旧 chip(再输 / 即可重新选)。
      if (_tokens.any((t) => t.isDirective)) {
        _hideSuggest();
        return;
      }
      _showSuggest(_SuggestKind.command, token.substring(1), start);
    } else if (token.startsWith('@')) {
      var q = token.substring(1);
      if (q.startsWith('"')) q = q.substring(1); // @"path with spaces
      _showSuggest(_SuggestKind.mention, q, start);
    } else {
      _hideSuggest();
    }
  }

  void _showSuggest(_SuggestKind kind, String query, int triggerStart) {
    final changed = _suggestKind != kind || _suggestQuery != query;
    _suggestKind = kind;
    _suggestQuery = query;
    _triggerStart = triggerStart;
    if (!changed) {
      // 1.2.0:同一个 query 重新打开时,若上次拿回的是空/失败结果(冷会话刚
      // 激活的窗口、旧 host 超时),必须重试——不能把一次失败永久复用。
      if (kind == _SuggestKind.mention && _mentions == null) {
        _runMentionQuery(query);
      }
      return;
    }
    if (mounted) setState(() {});
    if (kind == _SuggestKind.command) {
      _loadCommandList();
    } else {
      _runMentionQuery(query);
    }
  }

  void _hideSuggest() {
    if (_suggestKind == null) return;
    _suggestKind = null;
    _suggestQuery = '';
    _mentionDebounce?.cancel();
    if (mounted) setState(() {});
  }

  /// 1.2.0:每次打开命令面板都向 host 重取目录(WorkStore 60s 缓存,成本近似
  /// 零)。旧实现的 `if (_commandList != null) return` 会把一次残缺结果钉死到
  /// 会话结束——实测冷会话 / fork 出来的会话里 /compact 会整个消失;host 侧
  /// 另外加了 commands/change 广播,这里再兜一层内置命令合并。
  Future<void> _loadCommandList() async {
    final list = await widget.work.loadCommands();
    if (!mounted || _suggestKind != _SuggestKind.command) return;
    setState(
      () => _commandList = _mergeBuiltinCommands(
        list ?? _commandList ?? const <WorkCommandInfo>[],
      ),
    );
  }

  /// host 列表优先;缺的内置命令补上,按 (kind, name) 排序(命令组在前、
  /// 技能组在后,与桌面两个 `/` source 的 order 0/2 一致)。
  static List<WorkCommandInfo> _mergeBuiltinCommands(
    List<WorkCommandInfo> host,
  ) {
    final out = List<WorkCommandInfo>.from(host);
    // 只对内建命令去重/补齐——技能不受影响。
    final commandNames = {
      for (final c in host.where((c) => !c.isSkill)) c.name.toLowerCase(),
    };
    final skillNames = {
      for (final c in host.where((c) => c.isSkill)) c.name.toLowerCase(),
    };
    for (final builtin in _builtinCommands) {
      // 同名 skill 优先保留命令(host 侧同样命令优先),这里跳过重复技能。
      if (!commandNames.contains(builtin.name)) {
        out.add(builtin);
        commandNames.add(builtin.name);
      }
    }
    out.removeWhere(
      (c) =>
          c.isSkill &&
          skillNames.contains(c.name.toLowerCase()) &&
          commandNames.contains(c.name.toLowerCase()),
    );
    out.sort((a, b) {
      final byKind = (a.isSkill ? 1 : 0).compareTo(b.isSkill ? 1 : 0);
      return byKind != 0 ? byKind : a.name.compareTo(b.name);
    });
    return out;
  }

  /// 与 host 的 BUILTIN_COMMAND_TOKENS 同步(dsh-commands 的一等公民)。
  static final List<WorkCommandInfo> _builtinCommands = [
    WorkCommandInfo(name: 'compact', aliases: const ['compact', '压缩']),
    WorkCommandInfo(name: 'export', aliases: const ['export', '导出']),
    WorkCommandInfo(name: 'feedback', aliases: const ['feedback', '反馈']),
    WorkCommandInfo(name: 'goal', aliases: const ['goal', '目标']),
    WorkCommandInfo(name: 'permission', aliases: const ['permission', '权限']),
    WorkCommandInfo(name: 'plan', aliases: const ['plan', '计划']),
  ];

  void _runMentionQuery(String query) {
    _mentionDebounce?.cancel();
    final seq = ++_mentionSeq;
    _suggestLoading = true;
    if (mounted) setState(() {});
    _mentionDebounce = Timer(const Duration(milliseconds: 200), () async {
      final res = await widget.work.mentionQuery(query);
      if (seq != _mentionSeq || !mounted) return; // stale reply — drop
      _suggestLoading = false;
      _mentions = res;
      if (_suggestKind == _SuggestKind.mention) setState(() {});
    });
  }

  /// Replace the triggering token with the picked suggestion, keeping the
  /// caret right after the insertion (a trailing space for terminal picks;
  /// directory mentions stay "open" so typing continues to drill down).
  void _replaceTrigger(String insert, {required bool trailingSpace}) {
    final text = _controller.text;
    final sel = _controller.selection;
    var pos = sel.isValid && sel.isCollapsed ? sel.baseOffset : text.length;
    if (pos > text.length) pos = text.length;
    var start = _triggerStart;
    if (start < 0) start = 0;
    if (start > pos) start = pos;
    final patched = text.replaceRange(
      start,
      pos,
      trailingSpace ? '$insert ' : insert,
    );
    final cursor = start + insert.length + (trailingSpace ? 1 : 0);
    _controller.value = _controller.value.copyWith(
      text: patched,
      selection: TextSelection.collapsed(offset: cursor),
    );
  }

  /// 1.2.1:删掉正文里触发弹层的那段 token(`/com` / `@pa`),由 chip 接管
  /// 展示。区间定义与 [_replaceTrigger] 一致(只删到光标),光标贴回起点。
  void _removeTriggerText() {
    final text = _controller.text;
    final sel = _controller.selection;
    var pos = sel.isValid && sel.isCollapsed ? sel.baseOffset : text.length;
    if (pos > text.length) pos = text.length;
    var start = _triggerStart;
    if (start < 0) start = 0;
    if (start > pos) start = pos;
    _controller.value = _controller.value.copyWith(
      text: text.replaceRange(start, pos, ''),
      selection: TextSelection.collapsed(offset: start),
    );
  }

  /// 命令/技能选中 → 唯一指令 chip 插到最前(旧的命令/技能被替换);正文保留
  /// 作为参数/说明。技能与命令互斥:选中技能后旧命令 chip 一并移除,反之亦然。
  /// 技能不再是「只插 /name 文本」——它必须是一个独立的绿色 chip,发送时才能
  /// 稳定带上 `asPrompt:true` + `slashKind:'skill'`(正文仍留在输入框)。
  void _applyCommandPick(WorkCommandInfo cmd) {
    _removeTriggerText();
    final kind = cmd.isSkill
        ? _ComposerTokenKind.skill
        : _ComposerTokenKind.command;
    setState(() {
      _tokens.removeWhere((t) => t.isDirective);
      _tokens.insert(
        0,
        _ComposerToken(
          kind: kind,
          // 识别成指令 chip 后展示层不再带前导 `/`；payload 仍保留 host
          // 协议要求的 `/name`，两者刻意分离。
          label: cmd.name,
          payload: '/${cmd.name}',
          commandName: cmd.name,
          inputMode: cmd.inputMode,
        ),
      );
    });
    _hideSuggest();
    _focus.requestFocus();
  }

  void _applyFilePick(WorkMentionFile f) {
    final quoted = f.path.contains(RegExp(r'\s'));
    final insert = f.isDirectory
        ? (quoted ? '@"${f.path}/"' : '@${f.path}/')
        : (quoted ? '@"${f.path}"' : '@${f.path}');
    if (f.isDirectory) {
      // 目录只是补全中间态:继续用正文文本下钻(变 chip 后就没法接着输)
      _replaceTrigger(insert, trailingSpace: false);
      _onTextChanged(); // panel stays up with the drilled query
      return;
    }
    _removeTriggerText();
    setState(() {
      _tokens.add(
        _ComposerToken(
          kind: _ComposerTokenKind.mention,
          label: insert,
          payload: insert,
        ),
      );
    });
    _hideSuggest();
    _focus.requestFocus();
  }

  void _applySessionPick(WorkMentionSession s) {
    _removeTriggerText();
    setState(() {
      // label 只做展示(会话标题);payload 必须用 host 的 canonical mention
      _tokens.add(
        _ComposerToken(
          kind: _ComposerTokenKind.mention,
          label: '@${s.label}',
          payload: s.mention,
        ),
      );
    });
    _hideSuggest();
    _focus.requestFocus();
  }

  // ── attachments ───────────────────────────────────────────────────────────

  /// 「+」菜单第一层：添加文件 / 添加图片。图片再进第二层（相册 / 取景），
  /// 这样输入框左下角只留一个入口，而两类附件的来源不会混在一张列表里。
  Future<void> _pickAttachmentSource() async {
    dismissKeyboard();
    // R6:去掉硬编码深底——弹层底色走 ambient Theme 双档。
    await showModalBottomSheet<void>(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (sheetCtx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 8),
            ListTile(
              leading: Icon(
                Icons.image_outlined,
                color: PLColors.of(sheetCtx).warning,
              ),
              title: const Text('添加图片'),
              subtitle: Text(
                '相册选图或取景拍一张,最多 $_maxAttachments 张',
                style: TextStyle(
                  fontSize: 11,
                  color: PLColors.of(sheetCtx).textTertiary,
                ),
              ),
              onTap: () {
                Navigator.pop(sheetCtx);
                _pickImageSource();
              },
            ),
            ListTile(
              leading: Icon(
                Icons.attach_file,
                color: PLColors.of(sheetCtx).warning,
              ),
              title: const Text('添加文件'),
              subtitle: Text(
                '任意文件直接传给电脑上的会话,最多 $_maxFiles 个',
                style: TextStyle(
                  fontSize: 11,
                  color: PLColors.of(sheetCtx).textTertiary,
                ),
              ),
              onTap: () {
                Navigator.pop(sheetCtx);
                _pickFiles();
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  /// 「+ → 添加图片」第二层：来源选择（相册 / 取景拍一张）。
  Future<void> _pickImageSource() async {
    await showModalBottomSheet<void>(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (sheetCtx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 8),
            ListTile(
              leading: Icon(
                Icons.photo_library_outlined,
                color: PLColors.of(sheetCtx).warning,
              ),
              title: const Text('从相册选图'),
              subtitle: Text(
                '最多 $_maxAttachments 张,自动压缩',
                style: TextStyle(
                  fontSize: 11,
                  color: PLColors.of(sheetCtx).textTertiary,
                ),
              ),
              onTap: () {
                Navigator.pop(sheetCtx);
                _pickFromGallery();
              },
            ),
            ListTile(
              leading: Icon(
                Icons.photo_camera_outlined,
                color: PLColors.of(sheetCtx).warning,
              ),
              title: const Text('取景拍一张'),
              subtitle: Text(
                '切到取景页拍摄,拍完自动回来',
                style: TextStyle(
                  fontSize: 11,
                  color: PLColors.of(sheetCtx).textTertiary,
                ),
              ),
              onTap: () {
                Navigator.pop(sheetCtx);
                _armViewfinderCapture();
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  /// 1.2.0:任意文件选择。字节原样上送，由 host 的 fileUploads 服务落成
  /// durable 附件——手机端不留副本（它不是这个文件的归属者）。
  ///
  /// 走自家 MethodChannel 的 SAF 选择器，不引入 file_picker：本工程是
  /// AGP 9 + `android.builtInKotlin=false`，任何版本的 file_picker 都会因为
  /// 编不出自己的 Kotlin 源码而让构建失败（见 core/file_pick.dart 的说明）。
  Future<void> _pickFiles() async {
    final remaining = _maxFiles - _draftFiles.length;
    if (remaining <= 0) {
      _toast('最多 $_maxFiles 个文件');
      return;
    }
    List<PickedLocalFile> picked;
    try {
      picked = await pickFilesNative();
    } on MissingPluginException {
      _toast('当前版本不支持选择文件');
      return;
    } on PlatformException catch (e) {
      if (e.code == 'BUSY') {
        _toast('文件选择器已打开');
      } else {
        _toast('文件选择失败: ${e.message ?? e.code}');
      }
      return;
    } catch (e) {
      _toast('文件选择器打开失败: $e');
      return;
    }
    if (picked.isEmpty) return;
    var added = 0;
    for (final f in picked) {
      if (!mounted) return;
      if (added >= remaining) {
        _toast('最多 $_maxFiles 个文件');
        break;
      }
      if (f.length > _maxFileBytes) {
        _toast('${f.name}: 超过 ${_maxFileBytes ~/ (1024 * 1024)}MB 上限');
        continue;
      }
      setState(
        () => _draftFiles.add(WorkSendFile(bytes: f.bytes, name: f.name)),
      );
      added++;
    }
    if (added > 0) HapticFeedback.selectionClick();
  }

  Future<void> _pickFromGallery() async {
    final remaining = _maxAttachments - _attachments.length;
    if (remaining <= 0) {
      _toast('最多 $_maxAttachments 张');
      return;
    }
    final files = await ImagePicker().pickMultiImage(limit: remaining);
    if (files.isEmpty) return;
    for (final f in files) {
      if (!mounted) return;
      var bytes = await f.readAsBytes();
      bytes = await compute(_fitWorkImage, _WorkImgArgs(bytes));
      if (!mounted) return;
      final mediaType = _sniffMediaType(bytes);
      if (mediaType == null) {
        _toast('${f.name}: 仅支持 JPEG/PNG 图片');
        continue;
      }
      setState(
        () => _attachments.add(
          WorkSendAttachment(bytes: bytes, name: f.name, mediaType: mediaType),
        ),
      );
    }
  }

  /// 「取景拍一张」联动: arm the one-shot handshake, flip to the viewfinder
  /// (its banner shows where the next local shutter goes); the shot lands
  /// back here as a compressed draft attachment and the tab bounces back.
  void _armViewfinderCapture() {
    if (_maxAttachments - _attachments.length <= 0) {
      _toast('最多 $_maxAttachments 张');
      return;
    }
    pendingWorkCapture.value = (bytes, name) {
      _handleWorkCapture(bytes, name);
    };
    homeTab.value = 0; // over to the viewfinder
  }

  Future<void> _handleWorkCapture(Uint8List bytes, String name) async {
    final fitted = await compute(_fitWorkImage, _WorkImgArgs(bytes));
    if (!mounted) {
      // the chat died during compression (user left the session / beta off):
      // the shutter already consumed the armed callback, so returning here
      // would lose the photo entirely — fall back to the upload queue
      try {
        await UploadQueue.instance.enqueue(bytes: fitted, name: name);
      } catch (_) {}
      return;
    }
    final mediaType = _sniffMediaType(fitted);
    if (mediaType == null) {
      _toast('仅支持 JPEG/PNG 图片');
      return;
    }
    setState(
      () => _attachments.add(
        WorkSendAttachment(bytes: fitted, name: name, mediaType: mediaType),
      ),
    );
    HapticFeedback.selectionClick();
    homeTab.value = workTabIndex; // bounce back to this tab
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(seconds: 2)),
    );
  }

  // ── send ──────────────────────────────────────────────────────────────────

  _ComposerToken? _firstTokenOfKind(_ComposerTokenKind kind) {
    for (final t in _tokens) {
      if (t.kind == kind) return t;
    }
    return null;
  }

  /// Resolve a typed/picked command token to the host catalog's canonical name
  /// (zh aliases included). Falls back to the token itself when the catalog is
  /// not loaded, so a hand-typed `/permission` still matches without the panel.
  String? _canonicalCommandName(String token) {
    if (token.isEmpty) return null;
    final lower = token.toLowerCase();
    for (final c in _commandList ?? const <WorkCommandInfo>[]) {
      if (c.isSkill) continue;
      if (c.name.toLowerCase() == lower ||
          c.aliases.any((a) => a.toLowerCase() == lower)) {
        return c.name;
      }
    }
    return token;
  }

  /// Host catalog first, then the conservative builtin fallback. Typing
  /// `/compact 正文` by hand creates no _ComposerToken, so reading only
  /// `commandToken?.inputMode` left the old host path in charge: it executed
  /// `/compact 正文` and answered Usage. Only compact/export have a local
  /// standalone rule; unknown third-party commands still keep their text as
  /// arguments.
  String? _inputModeForCommand(String? commandName) {
    if (commandName == null || commandName.isEmpty) return null;
    final lower = commandName.toLowerCase();
    for (final c in _commandList ?? const <WorkCommandInfo>[]) {
      if (c.isSkill || c.name.toLowerCase() != lower) continue;
      if (c.inputMode != null && c.inputMode!.isNotEmpty) return c.inputMode;
      break;
    }
    return switch (workBuiltinInputModeFor(commandName)) {
      WorkBuiltinInputMode.standalone => 'standalone',
      WorkBuiltinInputMode.parameter => 'parameter',
      WorkBuiltinInputMode.commandText => 'commandText',
      WorkBuiltinInputMode.commandWithPrompt => 'commandWithPrompt',
      WorkBuiltinInputMode.clientAction => 'clientAction',
      null => null,
    };
  }

  Future<void> _send() async {
    final body = _controller.text.trim();
    final hasImages = _attachments.isNotEmpty;
    final hasFiles = _draftFiles.isNotEmpty;
    // 1.2.1:chips 是消息的固定前缀(命令永远第 0 位),正文跟在后面。
    // 空判/命令+附件互斥都必须把 chip 计入,否则「只选命令直接发」会被挡。
    final payload = <String>[
      ..._tokens.map((t) => t.payload),
      if (body.isNotEmpty) body,
    ].join(' ');
    if (payload.isEmpty && !hasImages && !hasFiles) return;
    // 技能 = 目录里 kind 是 skill 的条目(现在是独立的绿色 chip):它必须按
    // 普通 prompt 发送(host 侧 dsh-tool-skill 负责注入正文),不能走命令执行,
    // 也不受「命令消息不能附带附件」限制。
    final skillToken = _firstTokenOfKind(_ComposerTokenKind.skill);
    final commandToken = _firstTokenOfKind(_ComposerTokenKind.command);
    final leadToken = payload.startsWith('/')
        ? payload.substring(1).split(RegExp(r'\s+')).first
        : '';
    final isSkillPrompt =
        skillToken != null ||
        (leadToken.isNotEmpty &&
            (_commandList ?? const <WorkCommandInfo>[]).any(
              (c) => c.isSkill && c.name == leadToken,
            ));
    final isCommand =
        !isSkillPrompt && (commandToken != null || payload.startsWith('/'));
    if (isCommand && (hasImages || hasFiles)) {
      _toast('命令消息不能附带附件');
      return;
    }
    // 发送期最终仲裁(命令):inputMode 决定正文归属。
    // - standalone 才拆正文(见下);
    // - parameter 默认整条发送(正文就是命令参数,如 `/permission auto`);
    // - 唯一例外:canonical name == permission 且目录已加载时,用已知档位
    //   集合校验正文——未知 preset 就地拦下并保留草稿;目录未加载/为空时
    //   不盲拦,交给宿主权威校验。
    final commandName =
        commandToken?.commandName ?? _canonicalCommandName(leadToken);
    final inputMode =
        commandToken?.inputMode ?? _inputModeForCommand(commandName);
    // Typed commands have no chip: the controller still holds `/name <body>`,
    // while a picked command keeps only the real body in the text field.
    final bareCommand =
        commandToken?.payload ?? payload.split(RegExp(r'\s+')).first;
    final commandBody = commandToken == null && isCommand
        ? payload.substring(bareCommand.length).trim()
        : body;
    if (isCommand && commandBody.isNotEmpty && commandName == 'permission') {
      final options =
          widget.work.permissionState.value?.options ??
          const <WorkPermissionOption>[];
      if (options.isNotEmpty) {
        final known = {for (final o in options) o.value};
        if (!known.contains(commandBody)) {
          _toast('未知权限档位:$commandBody');
          return;
        }
      }
    }
    // 命令拆分时,正文 = 非指令 chip(@引用)+ 输入框文本。手输命令没有
    // chip，必须用剥掉 `/name` 的 commandBody，否则第二条正文会把原命令
    // 再发一遍。
    final bodyPayload = commandToken == null && isCommand
        ? commandBody
        : <String>[
            for (final t in _tokens)
              if (!t.isDirective) t.payload,
            if (body.isNotEmpty) body,
          ].join(' ');
    final images = List<WorkSendAttachment>.from(_attachments);
    final files = List<WorkSendFile>.from(_draftFiles);
    // 拆分/拦截失败要把用户写的东西还回去:先留一份草稿快照。
    final draftText = _controller.text;
    final draftTokens = List<_ComposerToken>.from(_tokens);
    final draftAttachments = List<WorkSendAttachment>.from(_attachments);
    final draftFiles = List<WorkSendFile>.from(_draftFiles);
    _controller.clear();
    _attachments.clear();
    _draftFiles.clear();
    _tokens.clear();
    _hideSuggest();
    // R2/C3:发送强制回底——置回底部模式 + jumpTo(0)(reverse 列表 offset 0 =
    // 视觉底部,乐观行当帧进 offset 0 端)。验收口径"视口贴底且键盘保持弹出"
    // (不收键盘,TextField newline);发送失败保留乐观行时仍按需求字面强制回底。
    // jumpTo 发出的通知无 dragDetails,不会误触 R2 退出判定。
    // F4(B4-1):作废在飞跳转(发送 = 最后意图优先,其 jumpTo(0) 会拦腰打断
    // 跳转动画,必须同步作废 seq 让跳转协程退出,避免第二跳从被拉走的
    // pixels 重新起飞)。
    _bottomMode = true;
    // stream:发送 = 跟随态(冻结快照作废,新回合的流式增量继续跟随)
    _setFollowing(true);
    ++_jumpSeq;
    if (_scroll.hasClients) _scroll.jumpTo(0);
    setState(() {});

    if (isSkillPrompt) {
      // 技能:完整 payload 一次发送,作为普通 user 行,但带 slashKind 让
      // UI/重连/重试都能认出绿色技能气泡(asPrompt 之外的第二身份)。
      final err = await widget.work.send(
        payload,
        images: images,
        files: files,
        asPrompt: true,
        slashKind: 'skill',
      );
      if (err != null && mounted) _toast(err);
      return;
    }
    if (!isCommand) {
      // on failure the optimistic row keeps text+images+files and offers 重发 —
      // restoring the draft as well would duplicate it
      final err = await widget.work.send(payload, images: images, files: files);
      if (err != null && mounted) _toast(err);
      return;
    }
    // 命令:standalone + 正文 = 本地拆分(裸命令先成功,再正文普通 prompt,
    // 同一 clientGroupId,ordinal 0/1)。
    if (commandBody.isNotEmpty && inputMode == 'standalone') {
      await _sendCommandSplit(
        bareCommand: bareCommand,
        bodyPayload: bodyPayload,
        draftText: draftText,
        draftTokens: draftTokens,
        draftAttachments: draftAttachments,
        draftFiles: draftFiles,
      );
      return;
    }
    // 其余(parameter/commandText/commandWithPrompt/clientAction/旧 host 无
    // inputMode):整条发送。旧 host 对 standalone+正文会拒绝并回 commandPlan
    // ——失败后读 store 的 lastCommandPlan,按计划拆分重发(正文不丢)。
    final rid = const Uuid().v4();
    final err = await widget.work.send(
      payload,
      requestId: rid,
      slashKind: 'command',
    );
    if (err == null) return;
    final plan = widget.work.lastCommandPlan;
    if (plan != null && plan['action'] == 'split') {
      final plannedCommand = (plan['command'] ?? '').toString().trim();
      final plannedPrompt = (plan['prompt'] ?? '').toString().trim();
      if (plannedCommand.isNotEmpty && plannedPrompt.isNotEmpty) {
        // 被拒绝的整条命令乐观行不能留下(否则重发会双份);草稿快照仍在,
        // 拆分失败时整份还原。
        _abandonPending(rid);
        await _sendCommandSplit(
          bareCommand: plannedCommand.startsWith('/')
              ? plannedCommand
              : '/$plannedCommand',
          bodyPayload: plannedPrompt,
          draftText: draftText,
          draftTokens: draftTokens,
          draftAttachments: draftAttachments,
          draftFiles: draftFiles,
        );
        return;
      }
    }
    if (mounted) _toast(err);
  }

  /// 先发裸命令,成功后再发正文(同一 [clientGroupId],ordinal 0/1)。
  /// 裸命令失败 = 用户写的东西原样回到草稿(并撤掉失败乐观行,防重复);
  /// 正文失败则保留带重发的正文行(命令已经执行,不能把正文再塞回草稿)。
  Future<void> _sendCommandSplit({
    required String bareCommand,
    required String bodyPayload,
    required String draftText,
    required List<_ComposerToken> draftTokens,
    required List<WorkSendAttachment> draftAttachments,
    required List<WorkSendFile> draftFiles,
  }) async {
    final groupId = const Uuid().v4();
    final cmdRid = const Uuid().v4();
    final err = await widget.work.send(
      bareCommand,
      requestId: cmdRid,
      slashKind: 'command',
      clientGroupId: groupId,
      clientOrdinal: 0,
    );
    if (err != null) {
      if (!mounted) return;
      _abandonPending(cmdRid);
      _restoreDraft(draftText, draftTokens, draftAttachments, draftFiles);
      _toast(err);
      return;
    }
    if (bodyPayload.isEmpty) return;
    final bodyRid = const Uuid().v4();
    final bodyErr = await widget.work.send(
      bodyPayload,
      requestId: bodyRid,
      clientGroupId: groupId,
      clientOrdinal: 1,
    );
    if (bodyErr != null && mounted) _toast(bodyErr);
  }

  /// Drop one optimistic row by requestId (used when a rejected combined send
  /// is retried through the host's split plan; the original failed row must
  /// not linger or the retry would show the command twice).
  void _abandonPending(String requestId) {
    for (final it in widget.work.items.value) {
      if (it.requestId == requestId) {
        widget.work.abandonSend(it);
        return;
      }
    }
  }

  /// Put a cleared draft back exactly as the user wrote it (split failure).
  /// Tokens are restored before the text so the controller listener already
  /// sees the directive chip and never re-opens the `/` panel.
  void _restoreDraft(
    String text,
    List<_ComposerToken> tokens,
    List<WorkSendAttachment> attachments,
    List<WorkSendFile> files,
  ) {
    setState(() {
      _tokens
        ..clear()
        ..addAll(tokens);
      _attachments
        ..clear()
        ..addAll(attachments);
      _draftFiles
        ..clear()
        ..addAll(files);
    });
    _controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _hideSuggest();
    _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _leaveSession();
      },
      child: Scaffold(
        backgroundColor: PLColors.of(context).scaffoldBg,
        appBar: AppBar(
          backgroundColor: PLColors.of(context).scaffoldBg,
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: _leaveSession,
          ),
          title: _Title(work: widget.work),
          actions: [
            // 在线设备（多设备轻方案，lane-08 §4.2a）：数字 = 在线台数（含本机）
            ValueListenableBuilder<List<WorkDeviceRow>>(
              valueListenable: widget.work.devices,
              builder: (context, rows, _) {
                final onlineCount = rows.where((d) => d.online).length;
                return IconButton(
                  tooltip: '在线设备',
                  icon: Badge(
                    isLabelVisible: onlineCount > 0,
                    label: Text('$onlineCount'),
                    child: const Icon(Icons.smartphone),
                  ),
                  onPressed: () => showDevicesSheet(context, widget.work),
                );
              },
            ),
            IconButton(
              tooltip: '会话设置',
              icon: const Icon(Icons.tune),
              onPressed: () => showSessionEntrySheet(context, widget.work),
            ),
            // 1.2.2: 下载中在文件图标右下角挂一个小下载角标——下载任务活在
            // app 级管理器里，弹卡关掉/切 tab 也继续，角标直到队列清空才消失。
            ValueListenableBuilder<int>(
              valueListenable: WorkDownloadManager.instance.version,
              builder: (context, _, __) {
                final active = WorkDownloadManager.instance.activeCount;
                final c = PLColors.of(context);
                return IconButton(
                  tooltip: '文件',
                  icon: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      const Icon(Icons.folder_open),
                      if (active > 0)
                        Positioned(
                          right: -3,
                          bottom: -3,
                          child: Container(
                            padding: const EdgeInsets.all(1.5),
                            decoration: BoxDecoration(
                              color: c.accent,
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(
                              Icons.download_rounded,
                              size: 10,
                              color: Colors.white,
                            ),
                          ),
                        ),
                    ],
                  ),
                  onPressed: () =>
                      showFileSheet(context, widget.work, widget.store),
                );
              },
            ),
          ],
        ),
        body: SafeArea(
          child: Column(
            children: [
              Expanded(
                child: ValueListenableBuilder<List<WorkItem>>(
                  valueListenable: widget.work.items,
                  // stream P1:内层不再监听 streamingText——旧实现每次 50ms
                  // flush 重建整个 ListView.builder 子树(可见 markdown 行全部
                  // 重排),是"剧烈抖动"的放大器。正文增量交给 _StreamingRow
                  // 行内 VLB;行存在性(空↔非空)翻转由 _onStreamingChanged
                  // setState 触发一次整列表重建。Builder 只保留原嵌套层级。
                  builder: (context, items, _) => Builder(
                    builder: (context) {
                      _listBuilds++; // stream 观测:整列表 build 次数
                      // stream:跟随态读 live,冻结态读快照(见 _visibleStreamingText)
                      final streaming = _visibleStreamingText;
                      // R3/C4:高度缓存失效检查(会话切换/字号档/实例换新)
                      _invalidateHeightsIfNeeded(
                        items,
                        widget.store.workFontSizeScale,
                      );
                      // 需求3:流式行出现条件只看正文——白块(_ReasoningSection)
                      // 已整条拔除,纯思维链 step 由折叠头「思考中」提示承载,
                      // 流式行不再因 reasoning 出现/消失。
                      // stream:冻结态用快照判存在性(不许用 live——浏览态新流开始
                      // 会渲染空行;end 交接清空 live 时冻结行必须继续存在)。
                      final total =
                          items.length +
                          ((_following.value
                                  ? streaming.isNotEmpty
                                  : _frozenStreamText.isNotEmpty)
                              ? 1
                              : 0);
                      if (total == 0) {
                        return ValueListenableBuilder<bool>(
                          valueListenable: widget.work.loadingSnapshot,
                          builder: (context, loading, _) => ValueListenableBuilder<String?>(
                            valueListenable: widget.work.snapshotError,
                            builder: (context, err, _) => ValueListenableBuilder<WorkSnapshotPhase>(
                              valueListenable: widget.work.snapshotPhase,
                              builder: (context, phase, _) =>
                                  ValueListenableBuilder<WorkSnapshotProgress>(
                                    valueListenable:
                                        widget.work.snapshotProgress,
                                    builder: (context, progress, _) =>
                                        ValueListenableBuilder<String?>(
                                          valueListenable:
                                              widget.work.snapshotSlowHint,
                                          builder: (context, slowHint, _) {
                                            // 需求6:加载中的判定不再只看 loading——full 首帧
                                            // 已撤 loading 转圈改走进度文案,begin 帧(readingHost)
                                            // 与增量阶段同样要显示加载区。
                                            final showLoading =
                                                err == null &&
                                                (loading ||
                                                    phase ==
                                                        WorkSnapshotPhase
                                                            .readingHost ||
                                                    phase ==
                                                        WorkSnapshotPhase
                                                            .downloadingFull ||
                                                    phase ==
                                                        WorkSnapshotPhase
                                                            .applyingDelta);
                                            if (showLoading) {
                                              // 超 20 秒兜底文案 → 附加「重试/返回列表」按钮
                                              final stuck =
                                                  slowHint ==
                                                  kWorkSnapshotSlowFinalHint;
                                              return Column(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  WorkLoadingIndicator(
                                                    label:
                                                        workSnapshotLoadingLabel(
                                                          phase,
                                                          progress,
                                                        ),
                                                    slowHint: slowHint,
                                                  ),
                                                  if (stuck) ...[
                                                    Row(
                                                      mainAxisSize:
                                                          MainAxisSize.min,
                                                      children: [
                                                        OutlinedButton.icon(
                                                          icon: const Icon(
                                                            Icons.refresh,
                                                            size: 16,
                                                          ),
                                                          label: const Text(
                                                            '重新加载',
                                                          ),
                                                          onPressed: () => widget
                                                              .work
                                                              .resyncSession(),
                                                        ),
                                                        const SizedBox(
                                                          width: 12,
                                                        ),
                                                        TextButton(
                                                          onPressed:
                                                              _leaveSession,
                                                          child: const Text(
                                                            '返回列表',
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                    const SizedBox(height: 12),
                                                  ],
                                                ],
                                              );
                                            }
                                            if (err != null) {
                                              return Center(
                                                child: Padding(
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                        horizontal: 24,
                                                      ),
                                                  child: Column(
                                                    mainAxisSize:
                                                        MainAxisSize.min,
                                                    children: [
                                                      Icon(
                                                        Icons.cloud_off,
                                                        size: 40,
                                                        color: PLColors.of(
                                                          context,
                                                        ).textTertiary,
                                                      ),
                                                      const SizedBox(
                                                        height: 12,
                                                      ),
                                                      Text(
                                                        err,
                                                        textAlign:
                                                            TextAlign.center,
                                                        style: TextStyle(
                                                          color: PLColors.of(
                                                            context,
                                                          ).textTertiary,
                                                          fontSize: 13,
                                                        ),
                                                      ),
                                                      const SizedBox(
                                                        height: 16,
                                                      ),
                                                      Row(
                                                        mainAxisSize:
                                                            MainAxisSize.min,
                                                        children: [
                                                          OutlinedButton.icon(
                                                            icon: const Icon(
                                                              Icons.refresh,
                                                              size: 16,
                                                            ),
                                                            label: const Text(
                                                              '重新加载',
                                                            ),
                                                            onPressed: () => widget
                                                                .work
                                                                .resyncSession(),
                                                          ),
                                                          const SizedBox(
                                                            width: 12,
                                                          ),
                                                          TextButton(
                                                            onPressed:
                                                                _leaveSession,
                                                            child: const Text(
                                                              '返回列表',
                                                            ),
                                                          ),
                                                        ],
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                              );
                                            }
                                            return Center(
                                              child: Text(
                                                '暂无对话消息，在下方输入开始',
                                                style: TextStyle(
                                                  color: PLColors.of(context)
                                                      .textDisabled,
                                                  fontSize: 13,
                                                ),
                                              ),
                                            );
                                          },
                                        ),
                                  ),
                            ),
                          ),
                        );
                      }
                      // R2/R3 共用列表区 Stack(全新挂层,integration-A V10;
                      // 一律走列表区 Stack 不用 MaterialApp 级 Overlay)。
                      // R1 补偿挂点:items 换代/setState 重建时在帧后做一次流式
                      // 行高度差补偿;50ms flush 的逐 tick 注册已移到
                      // _onStreamingChanged 监听器(不再靠重建整列表触发)。
                      WidgetsBinding.instance.addPostFrameCallback(
                        (_) => _compensateStreamingAfterFrame(),
                      );
                      // R3/D4 刻度序列(build 时重算;写 State 字段供手势回调取用,
                      // 不触发 rebuild)。F7:三组同序(高度/锚行 seq/锚行 key)。
                      // stream:冻结态用快照(与用户所见一致)。
                      final (railRawHeights, railSeqs, railAnchorKeys) =
                          _railRawKeys(items, streaming);
                      // R3 定位条贴边侧(默认左,设置页可选右):命中层内缩/带宽/
                      // 刻度绘制方向/气泡锚点全部由这一个侧别 + 系统手势带推导,
                      // 四处几何同源(见 workRailOnLeft/InsetFor/HitWidthFor/
                      // BubbleAnchorFor)。左侧带宽 36 + 内缩 32:正文左缘
                      // [列表左缘, 命中带左缘) 仍是纯滚动区。
                      final railOnLeft = workRailOnLeft(
                        widget.store.workRailSide,
                      );
                      final railInset = workRailInsetFor(
                        onLeft: railOnLeft,
                        systemGestureInsets: MediaQuery.systemGestureInsetsOf(
                          context,
                        ),
                      );
                      final railHitWidth = workRailHitWidthFor(railOnLeft);
                      final bubbleAnchor = workRailBubbleAnchorFor(
                        railInset,
                        hitWidth: railHitWidth,
                      );
                      // F9(B4-3):列表区 Stack 外包 LayoutBuilder 取列表区可用
                      // 高——气泡防裁切的 top 上限需要它(见气泡块 F9 注释)。
                      return LayoutBuilder(
                        builder: (context, listCons) => Stack(
                          children: [
                            NotificationListener<ScrollMetricsNotification>(
                              onNotification: _onRailMetrics,
                              child: NotificationListener<ScrollNotification>(
                                onNotification: _onScrollNotification,
                                child: ListView.builder(
                                  reverse: true, // newest at offset 0 — keyboard adds ZERO drift
                                  controller: _scroll,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 8,
                                  ),
                                  // one extra slot at the OLDEST end when no older history
                                  // remains (snapshot end, or the 2000-row cap tripped —
                                  // loadOlder flips hasMoreHistory there)
                                  itemCount:
                                      total +
                                      (items.isNotEmpty &&
                                              !widget.work.hasMoreHistory
                                          ? 1
                                          : 0),
                                  itemBuilder: (context, i) {
                                    final flipped = total - 1 - i;
                                    if (flipped < 0) {
                                      return Padding(
                                        key: const ValueKey('history-end'),
                                        padding: const EdgeInsets.symmetric(
                                          vertical: 10,
                                        ),
                                        child: Center(
                                          child: Text(
                                            '已到最早记录',
                                            style: TextStyle(
                                              fontSize: 11,
                                              color: PLColors.of(context)
                                                  .textDisabled,
                                            ),
                                          ),
                                        ),
                                      );
                                    }
                                    if (flipped >= items.length) {
                                      // 流式行恒 builder index 0;GlobalKey 供 R1
                                      // 补偿 postFrame 现测高度(非 WorkItem 行,
                                      // 不适用 ValueKey 契约)。
                                      // stream:正文改行内 VLB;冻结期只渲染快照
                                      // (frozenText,不订阅 live),快照挂 State 防回收后跳变。
                                      // 需求3:思维链参数随白块拔除——行只渲染正文。
                                      return _StreamingRow(
                                        key: _streamingRowKey,
                                        text: widget.work.streamingText,
                                        frozenText: _frozenStreamText,
                                        following: _following,
                                      );
                                    }
                                    final it = items[flipped];
                                    return _MeasuredRow(
                                      // C4:R1/R3/R4 共用。G6(c):列表 Element 键维持
                                      // it.key 不变(改动面外溢,零 commit 纪律),高度
                                      // 缓存/终验注册表改走稳定高度键。
                                      key: ValueKey(it.key),
                                      itemKey: _rowHeightKey(
                                        it,
                                      ), // G6(c):稳定高度键(kN 连号键移除,治 E1)
                                      onHeight: _onRowHeight,
                                      onContext: _onRowContext, // G5:锚行 context 注册表(终验实测寻址)
                                      child: _ItemRow(
                                        item: it,
                                        work: widget.work,
                                        anchoredToggle: _runAnchoredToggle,
                                      ),
                                    );
                                  },
                                ),
                              ),
                            ),
                            // ── R3 贴边定位条(默认左,设置页可切右;F2/B2c 纯手势
                            // 驱动显隐):常驻命中层(仅竖直 drag 手势) + 可见条
                            // (纯渲染,_railVisible 控制)。命中区从贴边侧内缩
                            // (右 20 / 左 max(32, 系统手势带+8);带宽左 36 / 右 44,
                            // 防系统侧滑返回截走,integration-A V11;左侧收窄 +
                            // 内移让出正文左缘纯滚动区)。命中层 translucent 且
                            // 不注册 tap 手势——轻点贴边侧时 arena 里无本层 tap
                            // recognizer,事件穿透给底下的按钮/列表控件(修复
                            // "点贴边侧展开按钮被隐形条截走跳转");只有滑动超过
                            // slop 才被命中层认领=激活(条浮出+气泡立即出现)。
                            // 短对话由 _railCanScroll 隐藏(命中层一并摘除)。
                            // LayoutBuilder+刻度计算+State 写入无条件执行——条
                            // 隐藏期间手势映射仍需新鲜刻度(B2c 关键陷阱),
                            // _railVisible 只控制可见 child 是否渲染。
                            // 设置里的总开关关闭时整块不渲染——命中层是
                            // Positioned.fill + translucent 的竖直 drag 认领层,
                            // 只藏可见条会把整列纵向滚动从列表手里抢走。
                            if (_railCanScroll && widget.store.workRailEnabled)
                              Positioned(
                                top: 8,
                                bottom: 8,
                                // 物理 left/right 二选一(必须恰给一个):用户选的是
                                // 屏幕左/右,不能用 PositionedDirectional(RTL 会互换)。
                                left: railOnLeft ? railInset : null,
                                right: railOnLeft ? null : railInset,
                                width: railHitWidth,
                                child: LayoutBuilder(
                                  builder: (context, cons) {
                                    // 列表区可用高(手势重算刻度用;每帧刷新)
                                    _railLastHeight = cons.maxHeight;
                                    final ticks = layoutRailTicks(
                                      railRawHeights,
                                      cons.maxHeight,
                                    );
                                    // F8(B4-1)拍板:拖动期间冻结刻度映射写回(松手跳 =
                                    // 拖动时看到的回合;拖动中 items 换代/流式交接改变
                                    // 组数时,_railTargetTick 与气泡保持拖动开始时的
                                    // 语义)。但 _railTicks 为空时必写——B2c 关键陷阱
                                    // 约束"条隐藏期间手势映射仍需新鲜"要求首次拖动前
                                    // 必须有过至少一次写入,冻结不得拦住从空到非空的
                                    // 首写;两个约束共存:冻结只作用于"非空→换代"。
                                    if (!_railDragging || _railTicks.isEmpty) {
                                      _railTicks = ticks;
                                      // 均匀刻度物理极限截断(保最新端可达):tick 数
                                      // < 组数时丢弃最旧端对应组,映射与绘制共用
                                      // 同一子序列(F7:seq 与 key 两组同序同步截断)
                                      if (railSeqs.length > ticks.length) {
                                        _railTickKeys = railSeqs.sublist(
                                          railSeqs.length - ticks.length,
                                        );
                                        _railTickAnchorKeys = railAnchorKeys
                                            .sublist(
                                              railAnchorKeys.length -
                                                  ticks.length,
                                            );
                                      } else {
                                        _railTickKeys = railSeqs;
                                        _railTickAnchorKeys = railAnchorKeys;
                                      }
                                    }
                                    final c = PLColors.of(context);
                                    return Stack(
                                      children: [
                                        // 常驻命中层(仅竖直 drag;translucent:tap
                                        // 穿透给底下控件,滑动才认领激活)。
                                        Positioned.fill(
                                          child: GestureDetector(
                                            behavior:
                                                HitTestBehavior.translucent,
                                            onVerticalDragStart:
                                                _railOnDragStart,
                                            onVerticalDragUpdate:
                                                _railOnDragUpdate,
                                            onVerticalDragEnd: _railOnDragEnd,
                                            onVerticalDragCancel:
                                                _railOnDragCancel,
                                          ),
                                        ),
                                        // 可见条(纯渲染,IgnorePointer 不拦截——手势
                                        // 由命中层接管;按下/拖动浮出,松手延迟隐藏)
                                        // F8:painter 同样画冻结值 _railTicks(非拖动时
                                        // 与本地 ticks 相同;拖动中 items 换代后两者
                                        // 分叉)——高亮指示/气泡/松手寻址与拖动中所见
                                        // 全部同源,零分叉。
                                        if (_railVisible)
                                          Positioned.fill(
                                            child: IgnorePointer(
                                              child: CustomPaint(
                                                painter: _RailPainter(
                                                  ticks: _railTicks,
                                                  highlight: _railDragging
                                                      ? _railTargetTick
                                                      : -1,
                                                  base: c.textDisabled,
                                                  active: c.accent,
                                                  onLeft: railOnLeft,
                                                ),
                                                child: const SizedBox.expand(),
                                              ),
                                            ),
                                          ),
                                      ],
                                    );
                                  },
                                ),
                              ),
                            // ── R2 回底按钮:非底部模式才显示;右下(输入框上方
                            // 右侧,对齐取景页 Positioned 惯例)、向下箭头;空态/
                            // loading 分支(上方 total==0)天然不渲染。定位条在左
                            // 时无需让开右缘(right:20);在右时维持旧避让 right:76
                            // 让开命中区(20..64),二者不打架。
                            if (!_bottomMode)
                              Positioned(
                                // 外框 52(按钮 40 + 每侧 6 的亮弧余量),各边减 6
                                // 保持 40×40 按钮的视觉位置不变。
                                right: (railOnLeft ? 20.0 : 76.0) - 6,
                                bottom: 8,
                                child: _scrollToBottomButton(context),
                              ),
                            // ── R3 拖动即时摘要气泡(F3:认领瞬间立即出现,无延时;
                            // PLColors 双档;浮在定位条内侧,垂直对齐当前拖动位置)
                            // F9(B4-3)置顶:整体移到回底按钮块之后 = Stack 最后
                            // 一个 child,z 序最高——旧实现排在按钮之前,Stack 绘制
                            // 正序/命中逆序,按钮画在气泡之上且先吃事件,"拖到下半
                            // 区时气泡被按钮遮挡"根因。配套 IgnorePointer:置顶后
                            // 不拦截任何命中(回底按钮在气泡覆盖区仍可点,多点触摸
                            // 场景也安全);气泡只在拖动中显示,松手即隐藏。不换
                            // Overlay(本 Stack 上方既定定标:一律列表区 Stack)。
                            if (_railBubbleShown && _railDragY != null)
                              Positioned(
                                // 物理 left/right 二选一(同命中层,不随 RTL 互换)
                                left: railOnLeft ? bubbleAnchor : null,
                                right: railOnLeft ? null : bubbleAnchor,
                                // F9(B4-3)防裁切:top 上限 = 列表区可用高 − 60px
                                // 保守常数。常数依据:maxLines:3 + fontSize 11×
                                // height 1.3 → 文本最高 3×14.3≈43px,加 vertical
                                // padding 12 + 边框 2 ≈ 57px,取 60。拖到最底刻度
                                // 时原 top(dragY+8−18)会让气泡下缘超出 Stack 底缘
                                // 0~44px 被默认 Clip.hardEdge 裁掉(jump 报告 B4-3
                                // 根因 2);选常数而非 postFrame 测高 clamp——气泡
                                // 每帧 setState 跟随拖动,测高补偿滞后一帧必抖动,
                                // 常数无此问题(拍板允许两者选一)。可用高 <60px 的
                                // 极端矮视口下限取 0(气泡高于视口时裁切物理无解)。
                                top: math.min(
                                  math.max(0.0, _railDragY! + 8 - 18),
                                  math.max(0.0, listCons.maxHeight - 60),
                                ),
                                child: IgnorePointer(
                                  child: Container(
                                    // 单边 Positioned 的子约束宽无界,只靠 240 自限
                                    // 时窄屏(<312dp)会被 Stack 的 Clip.hardEdge 硬
                                    // 裁;上限再按列表区可用宽收敛(左右两侧同病)。
                                    constraints: BoxConstraints(
                                      maxWidth: workRailBubbleMaxWidth(
                                        listCons.maxWidth,
                                        bubbleAnchor,
                                      ),
                                    ),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                      vertical: 6,
                                    ),
                                    decoration: BoxDecoration(
                                      color: PLColors.of(context).containerBg,
                                      borderRadius: BorderRadius.circular(10),
                                      border: Border.all(
                                        color: PLColors.of(context).divider,
                                      ),
                                    ),
                                    child: Text(
                                      _railBubbleText,
                                      // F9(B4-3):maxLines:3 + ellipsis 限制气泡最大
                                      // 高(上方 60px 保守常数的依据);超 3 行的 80 字
                                      // 摘要截断(拍板明确该口径)。
                                      maxLines: 3,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: PLColors.of(context)
                                            .textSecondary,
                                        height: 1.3,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ),
              _InlineStatusStrip(work: widget.work),
              // ⚠卡区绝不能挂 Flexible:它默认 flex:1,会和气泡列表的 Expanded
              // 平分剩余空间——卡是空/矮的(旧黄条只有一行)时,timeline 的一半
              // 份额没人用,composer 底下就多出一条"神秘空白"(真机实测,答题
              // 输出完毕黄条撤掉的窗口期精确复现)。固定 dp 上限+内部滚动:
              // 键盘弹出时 220+composer 仍小于任何机型的剩余高度,不溢出。
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 220),
                child: _ApprovalBar(work: widget.work),
              ),
              if (_suggestKind != null)
                Flexible(
                  fit: FlexFit.loose,
                  child: _SuggestPanel(
                    kind: _suggestKind!,
                    query: _suggestQuery,
                    commands: _commandList,
                    mentions: _mentions,
                    loading: _suggestLoading,
                    onCommand: _applyCommandPick,
                    onFile: _applyFilePick,
                    onSession: _applySessionPick,
                  ),
                ),
              if (_attachments.isNotEmpty || _draftFiles.isNotEmpty)
                _AttachmentBar(
                  attachments: _attachments,
                  files: _draftFiles,
                  onRemove: (i) => setState(() => _attachments.removeAt(i)),
                  onRemoveFile: (i) => setState(() => _draftFiles.removeAt(i)),
                ),
              // chip 条在输入框外(附件缩略图之下、输入框之上):正文独占输入框
              // 整行宽度,不再被前置 chip 挤成右侧一小条;chip 多到溢出时本条
              // 整条横向滑动。
              if (_tokens.isNotEmpty)
                _ComposerTokenBar(
                  tokens: _tokens,
                  onRemove: (i) => setState(() => _tokens.removeAt(i)),
                ),
              _Composer(
                work: widget.work,
                controller: _controller,
                focus: _focus,
                hasTokens: _tokens.isNotEmpty,
                hasAttachments:
                    _attachments.isNotEmpty || _draftFiles.isNotEmpty,
                onSend: _send,
                onAttach: _pickAttachmentSource,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Title extends StatelessWidget {
  final WorkStore work;
  const _Title({required this.work});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<List<WorkSessionRow>>(
      valueListenable: work.sessions,
      builder: (context, rows, _) {
        final sid = work.subscribedId.value ?? '';
        WorkSessionRow? row;
        for (final r in rows) {
          if (r.sessionId == sid) {
            row = r;
            break;
          }
        }
        // blank = create 后尚未 turn/start 的暂存会话(与列表行 1461/1497 的
        // "(新会话)"同判据;桌面也本地化成 New Session)——列表页不渲染它,
        // 但加号后的聊天页正停在这个会话上,标题不能显示成"未命名会话"。
        final title = (row?.title?.isNotEmpty ?? false)
            ? row!.title!
            : (row?.blank == true ? '新会话' : '未命名会话');
        return Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 16),
        );
      },
    );
  }
}

// ── rows ──────────────────────────────────────────────────────────────────────

class _ItemRow extends StatelessWidget {
  final WorkItem item;
  final WorkStore work;
  // R4:锚定开关(_ChatViewState._runAnchoredToggle),透传给自绘折叠三件套
  // (C6:_TurnGroupRow/_ToolRow/_FileEditsCard;L0 会话列表组折叠不在列)。
  final WorkAnchoredToggle? anchoredToggle;
  const _ItemRow({required this.item, required this.work, this.anchoredToggle});

  @override
  Widget build(BuildContext context) {
    switch (item.kind) {
      case 'user':
        // 技能行是 kind=user + asPrompt/slashKind=skill:渲染成绿色独立技能
        // 气泡(正文在标题下方),不是普通灰蓝 user 气泡。
        if (item.slashKind == 'skill' ||
            (item.slashKind == null && item.asPrompt)) {
          return _SkillBubble(item: item, work: work);
        }
        return _UserBubble(item: item, work: work);
      case 'assistant':
        return _AssistantBubble(item: item, work: work);
      case 'tool':
        return _ToolRow(item: item, anchoredToggle: anchoredToggle);
      case 'command':
        return _CommandBubble(item: item, work: work);
      case 'turnGroup':
        final g = item.group;
        if (g != null) {
          return _TurnGroupRow(
            group: g,
            work: work,
            anchoredToggle: anchoredToggle,
          );
        }
    }
    return const SizedBox.shrink();
  }
}

/// 投递四态脚标: sending=时钟 · sent(排队)=一勾 · delivered=双勾 · failed=红标重试。
class _UserBubble extends StatelessWidget {
  final WorkItem item;
  final WorkStore work;
  const _UserBubble({required this.item, required this.work});

  @override
  Widget build(BuildContext context) {
    final queued =
        item.sendState == 'sent'; // accepted by the host, not yet read
    final failed = item.sendState == 'failed';
    return Align(
      alignment: Alignment.centerRight,
      child: Opacity(
        opacity: queued ? 0.55 : 1.0, // 排队中的消息变淡,被读取后恢复
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 3),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          constraints: BoxConstraints(
            maxWidth: MediaQuery.of(context).size.width * 0.82,
          ),
          decoration: BoxDecoration(
            // R6:用户气泡 userBubbleBg(深色档=现值 2C4A66);失败底浅色档换
            // danger 淡红 tint(深色档保留现值 5A2A2A——token 无对应槽位)。
            color: failed
                ? (Theme.of(context).brightness == Brightness.dark
                      ? const Color(0xFF5A2A2A)
                      : PLColors.of(context).danger.withValues(alpha: 0.12))
                : PLColors.of(context).userBubbleBg,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              if (item.images.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    alignment: WrapAlignment.end,
                    children: [
                      for (final img in item.images)
                        _BubbleImage(image: img, work: work),
                    ],
                  ),
                ),
              if (item.files.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    alignment: WrapAlignment.end,
                    children: [
                      for (final f in item.files) _BubbleFile(file: f),
                    ],
                  ),
                ),
              if (item.text.isNotEmpty)
                Text(
                  item.text,
                  style: const TextStyle(fontSize: 15, height: 1.35),
                ),
              const SizedBox(height: 3),
              failed
                  ? Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        InkWell(
                          onTap: () => work.retry(item),
                          child: Text(
                            '失败 · 重发',
                            style: TextStyle(
                              fontSize: 11,
                              color: PLColors.of(context).danger,
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        InkWell(
                          // 放弃：丢弃失败的乐观行并释放其钉住的图片字节
                          // （每张 ≤1.2MB，此前只有切走会话/detach 才释放）
                          onTap: () => work.abandonSend(item),
                          child: Text(
                            '放弃',
                            style: TextStyle(
                              fontSize: 11,
                              color: PLColors.of(context).textTertiary,
                            ),
                          ),
                        ),
                      ],
                    )
                  : Icon(
                      item.sendState == 'sending'
                          ? Icons
                                .schedule // 时钟:还在路上
                          : item.sendState == 'delivered'
                          ? Icons
                                .done_all // 双勾:已纳入对话
                          : Icons.done, // 一勾:电脑已收到
                      size: 13,
                      color: PLColors.of(context).textTertiary,
                    ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Skill row: 技能是普通 prompt(`asPrompt`),但类型上和命令一样是「消息开头
/// 的指令」,所以用独立的绿色气泡,并把正文留在气泡下方——识别触发后正文仍
/// 完整可见,不是一条普通灰蓝 user 气泡。
///
/// 类型判定见 [_ItemRow]:`slashKind == 'skill'`(发送/重试/乐观行由 store
/// 标记)或旧数据的 `asPrompt`。错误态底色转红,但绿色描边 + 图标保留,类型
/// 色仍可辨。
class _SkillBubble extends StatelessWidget {
  final WorkItem item;
  final WorkStore work;
  const _SkillBubble({required this.item, required this.work});

  /// `'/code-review 看下改动'` → (`'code-review'`, `'看下改动'`)。只剥一个
  /// 前导 `/`;没有正文时第二项为空串。
  static (String, String) splitText(String text) {
    final t = text.trimLeft();
    if (!t.startsWith('/')) return ('', text.trim());
    var i = 1;
    while (i < t.length && !_isWhitespace(t.codeUnitAt(i))) {
      i++;
    }
    return (t.substring(1, i), t.substring(i).trim());
  }

  static bool _isWhitespace(int c) =>
      c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D;

  @override
  Widget build(BuildContext context) {
    final c = PLColors.of(context);
    final queued = item.sendState == 'sent';
    final failed = item.sendState == 'failed';
    final (name, body) = splitText(item.text);
    final title = name.isEmpty ? '技能' : name;
    return Align(
      alignment: Alignment.centerRight,
      child: Opacity(
        opacity: queued ? 0.55 : 1.0,
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 3),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          constraints: BoxConstraints(
            maxWidth: MediaQuery.of(context).size.width * 0.82,
          ),
          decoration: BoxDecoration(
            color: failed
                ? (Theme.of(context).brightness == Brightness.dark
                      ? const Color(0xFF5A2A2A)
                      : c.danger.withValues(alpha: 0.12))
                : c.success.withValues(
                    alpha: Theme.of(context).brightness == Brightness.dark
                        ? 0.14
                        : 0.10,
                  ),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: c.success.withValues(alpha: 0.45),
              width: 0.8,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.auto_awesome, size: 14, color: c.success),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        fontFamily: 'monospace',
                        color: c.success,
                      ),
                    ),
                  ),
                ],
              ),
              if (item.images.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    alignment: WrapAlignment.end,
                    children: [
                      for (final img in item.images)
                        _BubbleImage(image: img, work: work),
                    ],
                  ),
                ),
              if (item.files.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    alignment: WrapAlignment.end,
                    children: [
                      for (final f in item.files) _BubbleFile(file: f),
                    ],
                  ),
                ),
              if (body.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    body,
                    style: const TextStyle(fontSize: 15, height: 1.35),
                  ),
                ),
              const SizedBox(height: 3),
              failed
                  ? Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        InkWell(
                          onTap: () => work.retry(item),
                          child: Text(
                            '失败 · 重发',
                            style: TextStyle(fontSize: 11, color: c.danger),
                          ),
                        ),
                        const SizedBox(width: 10),
                        InkWell(
                          onTap: () => work.abandonSend(item),
                          child: Text(
                            '放弃',
                            style: TextStyle(
                              fontSize: 11,
                              color: c.textTertiary,
                            ),
                          ),
                        ),
                      ],
                    )
                  : Icon(
                      item.sendState == 'sending'
                          ? Icons.schedule
                          : item.sendState == 'delivered'
                          ? Icons.done_all
                          : Icons.done,
                      size: 13,
                      color: c.textTertiary,
                    ),
            ],
          ),
        ),
      ),
    );
  }
}

/// One image inside a user bubble.
///
/// Rows sent from this phone already hold [WorkImage.bytes] and render the
/// thumbnail immediately (tappable fullscreen). Rows rebuilt from the journal
/// carry only a durable ref; they resolve their pixels on first display —
/// asset directory first, host `attachment_read` second — and fall back to the
/// name-only card only when neither has the bytes. That last case is now a
/// genuine "this device cannot obtain it" state rather than the default for
/// all history.
class _BubbleImage extends StatefulWidget {
  final WorkImage image;
  final WorkStore work;
  const _BubbleImage({required this.image, required this.work});

  @override
  State<_BubbleImage> createState() => _BubbleImageState();
}

class _BubbleImageState extends State<_BubbleImage> {
  Uint8List? _bytes;
  bool _loading = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _bytes = widget.image.bytes;
    if (_bytes == null) _load();
  }

  @override
  void didUpdateWidget(_BubbleImage old) {
    super.didUpdateWidget(old);
    // The row object is rebuilt on every refold; only re-resolve when this is
    // a different attachment or bytes just arrived on the new instance.
    final incoming = widget.image.bytes;
    if (incoming != null && incoming.isNotEmpty) {
      if (!identical(_bytes, incoming)) setState(() => _bytes = incoming);
      return;
    }
    if (old.image.attachmentId != widget.image.attachmentId &&
        _bytes == null &&
        !_loading) {
      _load();
    }
  }

  Future<void> _load() async {
    if (_loading) return;
    if (widget.image.attachmentId == null) {
      if (mounted) setState(() => _failed = true);
      return;
    }
    setState(() {
      _loading = true;
      _failed = false;
    });
    final bytes = await widget.work.resolveImageBytes(widget.image);
    if (!mounted) return;
    setState(() {
      _bytes = bytes;
      _loading = false;
      _failed = bytes == null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final bytes = _bytes;
    if (bytes != null) {
      return GestureDetector(
        onTap: () {
          dismissKeyboard();
          Navigator.of(context).push(
            MaterialPageRoute<void>(
              fullscreenDialog: true,
              builder: (_) =>
                  WorkImageViewerPage(bytes: bytes, title: widget.image.name),
            ),
          );
        },
        child: ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: Image.memory(
            bytes,
            width: 96,
            height: 96,
            fit: BoxFit.cover,
            gaplessPlayback: true,
          ),
        ),
      );
    }
    return InkWell(
      // tap retries a failed resolve (host may have been offline for the first
      // attempt); loading needs no affordance
      onTap: _failed ? _load : null,
      child: Container(
        width: 96,
        height: 52,
        decoration: BoxDecoration(
          // R6:占位卡浅色档用 containerBg(叠淡蓝气泡底仍有形),深色档保留现值。
          color: Theme.of(context).brightness == Brightness.dark
              ? const Color(0xFF22364A)
              : PLColors.of(context).containerBg,
          borderRadius: BorderRadius.circular(8),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(
          children: [
            if (_loading)
              SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: PLColors.of(context).textTertiary,
                ),
              )
            else
              Icon(
                _failed
                    ? Icons.image_not_supported_outlined
                    : Icons.image_outlined,
                size: 18,
                color: PLColors.of(context).textTertiary,
              ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                widget.image.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10,
                  color: PLColors.of(context).textTertiary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// One arbitrary file inside a user bubble. Files are host-side objects: the
/// phone keeps only the durable ref (name + size + id), so the card is always
/// a name/size chip rather than a preview.
class _BubbleFile extends StatelessWidget {
  final WorkFileAttachment file;
  const _BubbleFile({required this.file});

  @override
  Widget build(BuildContext context) {
    final size = file.sizeLabel;
    return Container(
      constraints: const BoxConstraints(maxWidth: 220),
      decoration: BoxDecoration(
        color: Theme.of(context).brightness == Brightness.dark
            ? const Color(0xFF22364A)
            : PLColors.of(context).containerBg,
        borderRadius: BorderRadius.circular(8),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            _fileIcon(file.ext),
            size: 17,
            color: PLColors.of(context).textSecondary,
          ),
          const SizedBox(width: 7),
          Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  file.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12, height: 1.2),
                ),
                if (size.isNotEmpty)
                  Text(
                    size,
                    style: TextStyle(
                      fontSize: 10,
                      height: 1.2,
                      color: PLColors.of(context).textTertiary,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  static IconData _fileIcon(String ext) {
    switch (ext) {
      case 'pdf':
        return Icons.picture_as_pdf_outlined;
      case 'png':
      case 'jpg':
      case 'jpeg':
      case 'gif':
      case 'webp':
        return Icons.image_outlined;
      case 'zip':
      case 'rar':
      case '7z':
      case 'tar':
      case 'gz':
        return Icons.folder_zip_outlined;
      case 'mp4':
      case 'mov':
      case 'mkv':
      case 'avi':
        return Icons.movie_outlined;
      case 'mp3':
      case 'wav':
      case 'flac':
      case 'm4a':
        return Icons.audiotrack_outlined;
      case 'doc':
      case 'docx':
      case 'rtf':
        return Icons.description_outlined;
      case 'xls':
      case 'xlsx':
      case 'csv':
        return Icons.table_chart_outlined;
      case 'ppt':
      case 'pptx':
        return Icons.slideshow_outlined;
      case 'md':
      case 'txt':
      case 'log':
        return Icons.notes_outlined;
      case 'json':
      case 'yaml':
      case 'yml':
      case 'toml':
      case 'xml':
        return Icons.data_object_outlined;
      case 'dart':
      case 'ts':
      case 'tsx':
      case 'js':
      case 'jsx':
      case 'py':
      case 'go':
      case 'rs':
      case 'java':
      case 'kt':
      case 'c':
      case 'cpp':
      case 'h':
      case 'sh':
        return Icons.code_outlined;
      default:
        return Icons.insert_drive_file_outlined;
    }
  }
}

/// Slash-command card: `/name args` + execution outcome. Running rows show a
/// spinner; success/error text comes back on the send ack (the host's
/// command/run|command/done journal events settle snapshot rebuilds).
///
/// 标题只展示命令名、去掉前导 `/`(只规范化一次,防 `//name`),参数另起一行
/// 保留。类型色(黄色 terminal 图标 + warning 描边)在错误态也不让位给红底:
/// 失败仍可红,但必须一眼看出这是命令气泡。
class _CommandBubble extends StatelessWidget {
  final WorkItem item;
  final WorkStore work;
  const _CommandBubble({required this.item, required this.work});

  /// 去掉且只去掉一个前导 `/`:命令名本身可能由旧数据带 `/`,不能反复剥。
  static String _stripOneSlash(String s) =>
      s.startsWith('/') ? s.substring(1) : s;

  String get _displayName {
    final name = (item.commandName ?? '').trim();
    if (name.isNotEmpty) return _stripOneSlash(name);
    final first = item.text.trim().split(RegExp(r'\s+')).first;
    final stripped = _stripOneSlash(first);
    return stripped.isEmpty ? '命令' : stripped;
  }

  /// 乐观命令行还没有 durable `args`(host 的 command/run 才带),但它的 text
  /// 就是 `/name args`——这里把正文原样留在参数行,不能因为 ack 未到就丢掉。
  String? get _displayArgs {
    final args = (item.commandArgs ?? '').trim();
    if (args.isNotEmpty) return item.commandArgs;
    final text = item.text.trim();
    final first = text.split(RegExp(r'\s+')).first;
    if (text.length <= first.length) return null;
    final rest = text.substring(first.length).trim();
    return rest.isEmpty ? null : rest;
  }

  @override
  Widget build(BuildContext context) {
    final running = item.sendState == 'sending';
    final failedSend = item.sendState == 'failed';
    final err = item.commandKind == 'error' || failedSend;
    return Align(
      alignment: Alignment.centerRight,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 3),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        constraints: BoxConstraints(
          maxWidth: MediaQuery.of(context).size.width * 0.82,
        ),
        decoration: BoxDecoration(
          // R6:命令气泡浅色档 toolCardBg+warning 边(深色档保留现值 3A3A52/
          // 0x33FFB74D——token 无对应深色槽位)。错误态换红底,但描边保持
          // warning:类型色仍可辨。
          color: err
              ? (Theme.of(context).brightness == Brightness.dark
                    ? const Color(0xFF5A2A2A)
                    : PLColors.of(context).danger.withValues(alpha: 0.12))
              : (Theme.of(context).brightness == Brightness.dark
                    ? const Color(0xFF3A3A52)
                    : PLColors.of(context).toolCardBg),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: Theme.of(context).brightness == Brightness.dark
                ? const Color(0x33FFB74D)
                : PLColors.of(context).warning.withValues(alpha: 0.33),
            width: 0.8,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.terminal,
                  size: 14,
                  color: PLColors.of(context).warning,
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    _displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      fontFamily: 'monospace',
                      color: PLColors.of(context).gold,
                    ),
                  ),
                ),
              ],
            ),
            if ((_displayArgs ?? '').isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  _displayArgs!,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    color: PLColors.of(context).textTertiary,
                    fontFamily: 'monospace',
                  ),
                ),
              ),
            const SizedBox(height: 4),
            if (running)
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 10,
                    height: 10,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.6,
                      color: PLColors.of(context).textTertiary,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '执行中…',
                    style: TextStyle(
                      fontSize: 11,
                      color: PLColors.of(context).textTertiary,
                    ),
                  ),
                ],
              )
            else if (err)
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  InkWell(
                    onTap: failedSend ? () => work.retry(item) : null,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.error_outline,
                          size: 12,
                          color: PLColors.of(context).danger,
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            failedSend
                                ? '失败 · 重发'
                                : (item.commandText ?? '执行失败'),
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              color: PLColors.of(context).danger,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (failedSend) ...[
                    const SizedBox(width: 10),
                    InkWell(
                      onTap: () => work.abandonSend(item),
                      child: Text(
                        '放弃',
                        style: TextStyle(
                          fontSize: 11,
                          color: PLColors.of(context).textTertiary,
                        ),
                      ),
                    ),
                  ],
                ],
              )
            else
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.check_circle_outline,
                    size: 12,
                    color: PLColors.of(context).success,
                  ),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      (item.commandText != null && item.commandText!.isNotEmpty)
                          ? item.commandText!
                          : '已执行',
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: PLColors.of(context).textTertiary,
                      ),
                    ),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

class _AssistantBubble extends StatefulWidget {
  final WorkItem item;
  final WorkStore work;
  const _AssistantBubble({required this.item, required this.work});

  @override
  State<_AssistantBubble> createState() => _AssistantBubbleState();
}

class _AssistantBubbleState extends State<_AssistantBubble> {
  bool _forking = false;

  /// 气泡尾部动作行（对标桌面 MessageIconActions）：复制原文 + 分叉。
  /// fork 只在 durable 行（seq>0）显示——live/无主行没有可靠的分叉切点。
  Widget _actionsRow() {
    final durable = (widget.item.seq ?? -1) > 0;
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          IconButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: widget.item.text));
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('已复制原文'),
                    duration: Duration(seconds: 1),
                  ),
                );
              }
            },
            icon: Icon(
              Icons.copy_outlined,
              size: 14,
              color: PLColors.of(context).textDisabled,
            ),
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints(minWidth: 28, minHeight: 24),
            padding: EdgeInsets.zero,
            tooltip: '复制原文',
          ),
          if (durable)
            IconButton(
              onPressed: _forking
                  ? null
                  : () async {
                      final sid = widget.work.subscribedId.value;
                      if (sid == null || _forking) return;
                      setState(() => _forking = true);
                      try {
                        String? sourceTitle;
                        for (final s in widget.work.sessions.value) {
                          if (s.sessionId == sid) {
                            sourceTitle = s.title;
                            break;
                          }
                        }
                        final (child, err) = await widget.work.forkSession(
                          sid,
                          atSeq: widget.item.seq,
                          sourceTitle: sourceTitle,
                        );
                        if (!mounted) return;
                        if (child != null) {
                          widget.work.subscribe(child); // 直跳分叉出的新会话
                        } else {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(err ?? '无法分叉会话，请重试'),
                              duration: const Duration(seconds: 3),
                            ),
                          );
                        }
                      } finally {
                        if (mounted) setState(() => _forking = false);
                      }
                    },
              icon: _forking
                  ? SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(
                        strokeWidth: 1.6,
                        color: PLColors.of(context).textDisabled,
                      ),
                    )
                  : Icon(
                      Icons.call_split,
                      size: 14,
                      color: PLColors.of(context).textDisabled,
                    ),
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints(minWidth: 28, minHeight: 24),
              padding: EdgeInsets.zero,
              tooltip: '以此回复为终点分叉新会话',
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 3),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        constraints: BoxConstraints(
          maxWidth: MediaQuery.of(context).size.width * 0.90,
        ),
        decoration: BoxDecoration(
          color: PLColors.of(context).bubbleBg,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SelectionArea(child: _workMarkdown(context, widget.item.text)),
            if (widget.item.interrupted)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '已中断',
                  style: TextStyle(
                    fontSize: 11,
                    color: PLColors.of(context).warning,
                  ),
                ),
              ),
            if (widget.item.usage != null)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  'token ${widget.item.usage}',
                  style: TextStyle(
                    fontSize: 11,
                    color: PLColors.of(context).textDisabled,
                  ),
                ),
              ),
            _actionsRow(),
          ],
        ),
      ),
    );
  }
}

/// 工具调用折叠行: 状态图标 + 可读名 + 参数摘要;点开看完整参数与结果。
class _ToolRow extends StatefulWidget {
  final WorkItem item;
  // R4:锚定开关(C6 纳入对象;本地态展开)
  final WorkAnchoredToggle? anchoredToggle;
  const _ToolRow({required this.item, this.anchoredToggle});

  @override
  State<_ToolRow> createState() => _ToolRowState();
}

class _ToolRowState extends State<_ToolRow> {
  bool _open = false;

  void _toggleOpen() {
    void toggle() => setState(() => _open = !_open);
    // R4:走通用锚点补偿(头部在视口内保持像素位/下方最小露出/上方贴顶);
    // onAnchor 为空(直连单测等)退化为裸切换。
    final anchor = widget.anchoredToggle;
    if (anchor != null) {
      anchor(context, toggle);
    } else {
      toggle();
    }
  }

  IconData get _icon {
    final n = widget.item.toolName ?? '';
    if (n.contains('edit') || n.contains('write')) return Icons.edit_note;
    if (n.contains('read')) return Icons.read_more;
    if (n.contains('search') || n.contains('grep') || n.contains('find')) {
      return Icons.search;
    }
    if (n.contains('bash') || n.contains('exec') || n.contains('command')) {
      return Icons.terminal;
    }
    return Icons.build_circle_outlined;
  }

  String get _stateLabel {
    if (widget.item.toolOk == null) return '运行中';
    return widget.item.toolOk! ? '完成' : '出错';
  }

  /// 一行摘要:从 args JSON 里挑最有信息量的值(path/file/command/query 优先),
  /// 兜底首行——完整 JSON 点开可见。
  String get _oneLineSummary {
    final raw = widget.item.argsText;
    if (raw == null || raw.isEmpty) return '';
    try {
      final m = const JsonDecoder().convert(raw);
      if (m is Map) {
        for (final k in [
          'path',
          'file',
          'file_path',
          'command',
          'cmd',
          'query',
          'pattern',
          'url',
        ]) {
          final v = m[k];
          if (v is String && v.isNotEmpty) return v;
        }
        final vals = m.values
            .whereType<String>()
            .where((s) => s.isNotEmpty)
            .toList();
        if (vals.isNotEmpty) return vals.first;
      }
    } catch (_) {}
    return raw.split('\n').first;
  }

  @override
  Widget build(BuildContext context) {
    final c = PLColors.of(context);
    final running = widget.item.toolOk == null;
    final ok = widget.item.toolOk == true;
    // R6:状态色上 token——running 中性灰用 textTertiary(深色档 white54,与原
    // B0BEC5 蓝灰同明度)、ok=success、fail=danger。
    final color = running
        ? c.textTertiary
        : ok
        ? c.success
        : c.danger;
    final args = widget.item.argsText;
    final oneLine = _oneLineSummary;
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 1),
      decoration: BoxDecoration(
        color: c.toolCardBg,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: _toggleOpen,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              child: Row(
                children: [
                  if (running)
                    SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: c.textTertiary,
                      ),
                    )
                  else
                    Icon(
                      ok ? Icons.check_circle : Icons.error_outline,
                      size: 15,
                      color: color,
                    ),
                  const SizedBox(width: 8),
                  Icon(_icon, size: 14, color: c.textTertiary),
                  const SizedBox(width: 6),
                  Text(
                    widget.item.toolName ?? '',
                    style: TextStyle(
                      fontSize: 13,
                      color: color,
                      fontFamily: 'monospace',
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      oneLine,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: c.textTertiary,
                        fontFamily: 'monospace',
                      ),
                    ),
                  ),
                  Text(
                    _stateLabel,
                    style: TextStyle(fontSize: 11, color: color),
                  ),
                ],
              ),
            ),
          ),
          if (_open)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (args != null && args.isNotEmpty) ...[
                    Text(
                      '参数',
                      style: TextStyle(fontSize: 11, color: c.textTertiary),
                    ),
                    SelectableText(
                      args,
                      style: TextStyle(
                        fontSize: 12,
                        color: c.textSecondary,
                        fontFamily: 'monospace',
                        height: 1.35,
                      ),
                    ),
                  ],
                  if (widget.item.resultText != null &&
                      widget.item.resultText!.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      '结果',
                      style: TextStyle(fontSize: 11, color: c.textTertiary),
                    ),
                    SelectableText(
                      widget.item.resultText!,
                      style: TextStyle(
                        fontSize: 12,
                        color: ok ? c.textSecondary : c.danger,
                        fontFamily: 'monospace',
                        height: 1.35,
                      ),
                    ),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// 一整个回合的过程折叠行(桌面端同款)。执行中:进行中图标+「执行中…」+
/// 分类计数,一律折叠——展开看实时明细;完成后:绿勾/红叉/灰停+「已完成,
/// 用时 X」等,同样默认折叠。两种状态都没有自动展开规则,唯一例外是用户的
/// 点击 override(存 store,跨 refold 存活)。展开后:中间叙述 + 工具明细行 +
/// 已编辑文件卡片;最终答案在 turn/end 提升为组外气泡,折叠不吞答案。
class _TurnGroupRow extends StatelessWidget {
  final WorkTurnGroup group;
  final WorkStore work;
  // R4:锚定开关(C6 主对象;store 态 setTurnExpanded 链路不动)
  final WorkAnchoredToggle? anchoredToggle;
  const _TurnGroupRow({
    required this.group,
    required this.work,
    this.anchoredToggle,
  });

  /// 折叠行主文案(桌面 TurnProcessNodeView 语义):执行中不带耗时,完成/
  /// 截断带耗时,中止/失败不带。本地发送占位在 host 首帧前显示「等待回复…」,
  /// 避免空白气泡或首个思考流裸奔。
  String get _headline {
    if (group.placeholder) return '等待回复…';
    if (group.endReason == null) return '执行中…'; // open group: still running
    switch (group.endReason) {
      case 'aborted':
      case 'interrupted':
        return '已停止';
      case 'error':
        return '处理失败';
      case 'forked':
        return '已分叉';
    }
    return '已完成，用时 ${_formatDuration(_elapsedMs)}';
  }

  bool get _hasDetails =>
      group.reasoningRows.isNotEmpty ||
      group.notes.isNotEmpty ||
      group.toolRows.isNotEmpty ||
      group.fileEdits.isNotEmpty;

  int get _elapsedMs {
    final s = group.startTime;
    final e = group.endTime;
    if (s == null || e == null) return 0;
    return (e - s < 1000 ? 1000 : e - s); // 桌面端同款:下限 1 秒
  }

  static String _formatDuration(int ms) {
    final total = (ms / 1000).round();
    if (total < 60) return '$total 秒';
    final m = total ~/ 60;
    final s = total % 60;
    if (m < 60) return s == 0 ? '$m 分钟' : '$m 分 $s 秒';
    final h = m ~/ 60;
    return '$h 小时 ${m % 60} 分';
  }

  /// 分类摘要(桌面 processTitle 语义:前 3 类,"X并Y"或逗号+"…等")。
  String? get _categorySummary {
    final counts = group.categoryCounts;
    if (counts.isEmpty) return null;
    final order = counts.keys.toList()
      ..sort((a, b) => counts[b]!.compareTo(counts[a]!));
    final parts = [for (final k in order.take(3)) '$k ${counts[k]}次'];
    return parts.join('、') + (order.length > 3 ? '…等' : '');
  }

  /// 需求3:纯思考反馈——open 组折叠头的思考提示行。live 思维链流入优先
  /// (「思考中」,此刻 reasoningRows 可能还没落 durable 行);否则已有段数时
  /// 显示「思考 N 段」。closed 组不提示(turn/end 后摘要行/答案已承载)。
  /// 刷新时机:streamingReasoning 空↔非空翻转由 _ChatViewState 的翻转监听
  /// setState 驱动整列表重建;reasoningRows 变化随 _refold → items 重发布。
  String? get _thinkingHint {
    if (!group.open || group.placeholder) return null;
    if (work.streamingReasoning.value.isNotEmpty) return '思考中';
    final n = group.reasoningRows.length;
    return n > 0 ? '思考 $n 段' : null;
  }

  @override
  Widget build(BuildContext context) {
    final c = PLColors.of(context);
    final reason = group.endReason;
    final running = reason == null; // open group: still executing
    final failed = reason == 'error' || reason == 'max-tokens';
    final stopped = reason == 'aborted' || reason == 'interrupted';
    // running falls through to a neutral color — the old logic let an open
    // group land in the green "done" check_circle branch
    // R6:状态色上 token(running/stopped 中性=textTertiary、failed=danger、
    // done=success)。
    final stateColor = running
        ? c.textTertiary
        : failed
        ? c.danger
        : stopped
        ? c.textTertiary
        : c.success;
    final stateIcon = running
        ? Icons.autorenew
        : failed
        ? Icons.error_outline
        : stopped
        ? Icons.stop_circle_outlined
        : Icons.check_circle;
    final expanded = _hasDetails && work.isGroupExpanded(group);
    final summary = _categorySummary;
    final latest = work.latestClosedGroupKey() == group.key || group.open;
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 2),
      decoration: BoxDecoration(
        color: c.toolCardBg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: latest ? c.divider : c.divider.withValues(alpha: 0.45),
        ),
      ),
      child: Column(
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: _hasDetails
                ? () {
                    // R4:锚定展开/收起——测头部视觉 dy → 切换 → postFrame 三分支
                    // 补偿(store 的 setTurnExpanded→_publishItems 链路零改动)。
                    void toggle() =>
                        work.setTurnExpanded(group.key, !expanded);
                    final anchor = anchoredToggle;
                    if (anchor != null) {
                      anchor(context, toggle);
                    } else {
                      toggle();
                    }
                  }
                : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              child: Row(
                children: [
                  Icon(stateIcon, size: 15, color: stateColor),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _headline,
                          style: TextStyle(
                            fontSize: 13,
                            color: c.textSecondary,
                          ),
                        ),
                        // 需求3:纯思考反馈(改动点 11)——open 组折叠头提示,
                        // 纯思考阶段正文缺席时这里是唯一反馈位。
                        if (_thinkingHint != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 1),
                            child: Text(
                              _thinkingHint!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11,
                                color: c.textTertiary,
                              ),
                            ),
                          ),
                        if (summary != null)
                          Padding(
                            padding: const EdgeInsets.only(top: 1),
                            child: Text(
                              summary,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11,
                                color: c.textTertiary,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (group.fileEdits.isNotEmpty)
                    Container(
                      margin: const EdgeInsets.only(left: 6),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: c.accent.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        '改 ${group.fileEdits.length} 文件',
                        style: TextStyle(fontSize: 10, color: c.accent),
                      ),
                    ),
                  const SizedBox(width: 4),
                  if (_hasDetails)
                    AnimatedRotation(
                      turns: expanded ? 0.5 : 0,
                      duration: const Duration(milliseconds: 150),
                      child: Icon(
                        Icons.keyboard_arrow_down,
                        size: 18,
                        color: c.textTertiary,
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (expanded) ...[
            if (group.fileEdits.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 0, 8, 4),
                child: _FileEditsCard(
                  group: group,
                  work: work,
                  anchoredToggle: anchoredToggle,
                ),
              ),
            // 需求3:「思考 N 段」小节——reasoningRows 逐条纯文本(思维链不是
            // markdown),12px textSecondary 与 notes(textTertiary)区分;展开态
            // 放宽到 maxLines:200 保留省略号(性能护栏:极端超长思维链不至于
            // 把列表排版卡死,用户仍能看到绝大部分内容)。组的
            // ValueKey('turnwrap-*') 不变,展开区结构变化不影响跨 refold 稳定。
            if (group.reasoningRows.isNotEmpty) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    '思考 ${group.reasoningRows.length} 段',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: c.textTertiary),
                  ),
                ),
              ),
              for (final r in group.reasoningRows)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 2, 12, 2),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      r.text,
                      maxLines: 200,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.4,
                        color: c.textSecondary,
                      ),
                    ),
                  ),
                ),
            ],
            // 展开态:notes(正文)不限行、不省略——展开就是用户主动要看全文,
            // 6 行上限只该服务折叠摘要(折叠态本就不渲染 notes)。预排公式
            // (workTurnGroupExpandHeight)必须同款 maxLines: null。
            for (final n in group.notes)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 2, 12, 2),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    n.text,
                    style: TextStyle(
                      fontSize: 12,
                      height: 1.4,
                      color: c.textTertiary,
                    ),
                  ),
                ),
              ),
            // 需求3:「工具调用 N 次」小节标签——仅 toolRows 非空,与
            // workTurnGroupExpandHeight 的公式分支一致。
            if (group.toolRows.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    '工具调用 ${group.toolRows.length} 次',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: c.textTertiary),
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
              child: Column(
                children: [
                  for (final t in group.toolRows)
                    _ToolRow(item: t, anchoredToggle: anchoredToggle),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 「已编辑 N 个文件 +X -Y」卡片(桌面 ChangedFiles 同款语义):头卡 + 文件行
/// (默认前 4 行)+「全部 N 个文件」二级展开。行数来自宿主 workspace-changes
/// 摘要(git numstat 口径,与桌面一致);摘要未就绪时只显示文件数。
class _FileEditsCard extends StatefulWidget {
  final WorkTurnGroup group;
  final WorkStore work;
  // R4:锚定开关(C6 纳入对象;本地态二级展开)。锚定对象是"全部 N 个文件"
  // 按钮自身(展开增高发生在按钮上方),用按钮级 Builder context 测量。
  final WorkAnchoredToggle? anchoredToggle;
  const _FileEditsCard({
    required this.group,
    required this.work,
    this.anchoredToggle,
  });

  @override
  State<_FileEditsCard> createState() => _FileEditsCardState();
}

class _FileEditsCardState extends State<_FileEditsCard> {
  bool _allOpen = false;
  bool _kickedFetch = false;
  static const _collapsedRows = 4;

  /// R4/fold(复核修正):二级按钮的锚点 context 必须跨 toggle 重建存活——按钮
  /// 上方的文件行数从 4 变 6(children 位置漂移),无 key 的 Builder 元素会被
  /// 就地重建,捕获的 headContext 立刻 unmounted → 折叠 postFrame 校正整段
  /// 放弃(实测:预跳生效但实测 ΔH 从不入缓存,估计有误差时无二次校正)。
  /// GlobalKey 让元素跨重建移动而非重建(mounted 保持 true)。
  final GlobalKey _toggleButtonKey = GlobalKey();

  Map<String, dynamic>? get _summary {
    final seq = widget.group.changesSeq;
    if (seq == null) return null;
    return widget.work.changesSummary(
      widget.work.subscribedId.value ?? '',
      seq,
    );
  }

  @override
  Widget build(BuildContext context) {
    final seq = widget.group.changesSeq;
    // 摘要未取:build 后异步拉一次(不阻塞构建,落库后 _publishItems 触发重绘)
    if (seq != null && _summary == null && !_kickedFetch) {
      _kickedFetch = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          widget.work.ensureChangesSummary(
            widget.work.subscribedId.value ?? '',
            seq,
          );
        }
      });
    }
    final files = widget.group.fileEdits;
    final sm = _summary;
    int? totalAdded;
    int? totalDeleted;
    final byPath = <String, Map<String, dynamic>>{};
    if (sm != null) {
      final a = sm['added'];
      final d = sm['deleted'];
      if (a is num) totalAdded = a.toInt();
      if (d is num) totalDeleted = d.toInt();
      final fs = sm['files'];
      if (fs is List) {
        for (final f in fs) {
          if (f is Map<String, dynamic>) {
            final p = f['path']?.toString() ?? f['display']?.toString() ?? '';
            if (p.isNotEmpty) byPath[p] = f;
          }
        }
      }
    }
    final shown = _allOpen ? files : files.take(_collapsedRows);
    final c = PLColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: c.fileCardBg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: c.divider.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.edit_note, size: 14, color: c.accent),
              const SizedBox(width: 6),
              Text(
                '已编辑 ${files.length} 个文件',
                style: TextStyle(fontSize: 12, color: c.textSecondary),
              ),
              const SizedBox(width: 8),
              if (totalAdded != null || totalDeleted != null) ...[
                Text(
                  '+${totalAdded ?? 0}',
                  style: TextStyle(
                    fontSize: 11,
                    color: c.success,
                    fontFamily: 'monospace',
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  '-${totalDeleted ?? 0}',
                  style: TextStyle(
                    fontSize: 11,
                    color: c.danger,
                    fontFamily: 'monospace',
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 4),
          for (final f in shown)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                children: [
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      f.display,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: c.textSecondary,
                        fontFamily: 'monospace',
                      ),
                    ),
                  ),
                  _fileDelta(byPath[f.path]),
                ],
              ),
            ),
          if (files.length > _collapsedRows)
            Builder(
              // 稳定 key:文件行 4↔6 变化时元素被移动而非重建,锚点 context 不失效
              key: _toggleButtonKey,
              builder: (btnCtx) => InkWell(
                onTap: () {
                  // R4:锚定按钮自身(展开行插在按钮上方,按钮会被下推)
                  void toggle() => setState(() => _allOpen = !_allOpen);
                  final anchor = widget.anchoredToggle;
                  if (anchor != null) {
                    anchor(btnCtx, toggle);
                  } else {
                    toggle();
                  }
                },
                child: Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _allOpen ? '收起' : '全部 ${files.length} 个文件',
                        style: TextStyle(
                          fontSize: 11,
                          color: PLColors.of(btnCtx).accent,
                        ),
                      ),
                      Icon(
                        _allOpen
                            ? Icons.keyboard_arrow_up
                            : Icons.keyboard_arrow_down,
                        size: 14,
                        color: PLColors.of(btnCtx).accent,
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _fileDelta(Map<String, dynamic>? f) {
    if (f == null) return const SizedBox.shrink();
    final a = f['added'];
    final d = f['deleted'];
    if (a is! num && d is! num) return const SizedBox.shrink();
    return Builder(
      builder: (context) {
        final c = PLColors.of(context);
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '+${a is num ? a.toInt() : 0}',
              style: TextStyle(
                fontSize: 11,
                color: c.success,
                fontFamily: 'monospace',
              ),
            ),
            const SizedBox(width: 4),
            Text(
              '-${d is num ? d.toInt() : 0}',
              style: TextStyle(
                fontSize: 11,
                color: c.danger,
                fontFamily: 'monospace',
              ),
            ),
          ],
        );
      },
    );
  }
}

/// stream P1/P2:流式行——正文改行内 VLB(跟随态)或常量快照(冻结态)渲染。
/// 冻结期不订阅任何 live notifier:50ms flush 既不重建整列表,也不改变本行
/// 高度(高度稳定 = 视口零写入的前提)。快照由 _ChatViewState 持有并经构造
/// 传入——行持 GlobalKey 且滚出 cacheExtent 会被回收(F2),快照放行内会在
/// 再物化首帧渲染 live 文本 → 整行高跳变。
/// 需求3:思维链分区(_ReasoningSection「思考中」占位白块)已整条拔除——
/// 纯思考阶段本行根本不出现(total 公式只看正文),思考流出口在折叠头提示
/// 与折叠组展开区「思考 N 段」小节。
class _StreamingRow extends StatelessWidget {
  final ValueListenable<String> text;
  final String frozenText;

  /// stream:跟随开关(false = 冻结,只渲染快照)。
  final ValueListenable<bool> following;
  const _StreamingRow({
    super.key,
    required this.text,
    required this.frozenText,
    required this.following,
  });

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: following,
      builder: (context, follow, _) => Align(
        alignment: Alignment.centerLeft,
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 3),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          constraints: BoxConstraints(
            maxWidth: MediaQuery.of(context).size.width * 0.90,
          ),
          decoration: BoxDecoration(
            color: PLColors.of(context).bubbleBg,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (follow)
                _LiveStreamingBody(text: text)
              else ...[
                // 冻结分支:常量快照,结构/间距与跟随分支逐项对齐(高度不变)
                if (frozenText.isNotEmpty) ...[
                  SelectionArea(child: _workMarkdown(context, frozenText)),
                  const SizedBox(height: 2),
                ],
                // 光标保留同高占位(静态半透明,不再闪) —— 移除会少 16px,
                // 冻结瞬间即整行高跳变。
                const _Cursor(frozen: true),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// stream:跟随态的流式行内部——正文行内 VLB,只重建本行内部。
/// 需求3:思维链分区删除;正文空时本行不渲染(total 公式只看正文),不会
/// 出现「只有光标」的空行。
class _LiveStreamingBody extends StatelessWidget {
  final ValueListenable<String> text;
  const _LiveStreamingBody({required this.text});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String>(
      valueListenable: text,
      builder: (context, t, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 正文段(G1 分道后 streamingText 只含正文,不再混思维链)
          if (t.isNotEmpty) ...[
            SelectionArea(child: _workMarkdown(context, t)),
            const SizedBox(height: 2),
          ],
          const _Cursor(),
        ],
      ),
    );
  }
}

class _Cursor extends StatefulWidget {
  const _Cursor({this.frozen = false});

  /// stream:冻结态光标——同尺寸静态半透明占位(不跑动画,高度与跟随态一致)。
  final bool frozen;

  @override
  State<_Cursor> createState() => _CursorState();
}

class _CursorState extends State<_Cursor> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 600),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // initState 阶段禁 dependOnInheritedWidget;didChangeDependencies 保证
    // 首帧必调一次,读 MediaQuery 只在这里做。
    _applyAnimation();
  }

  @override
  void didUpdateWidget(_Cursor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.frozen != widget.frozen) _applyAnimation();
  }

  // 无障碍"减少动态效果"(disableAnimations) → 光标常显不闪;同时是 widget
  // 测试的降速口(flutter_test 里无限 repeat 动画会让 pumpAndSettle 永不
  // 收敛,流式补偿用例需依赖 settle 等布局稳定)。冻结态同款常显(静态)。
  void _applyAnimation() {
    final enabled =
        MediaQuery.maybeDisableAnimationsOf(context) != true && !widget.frozen;
    if (enabled) {
      if (!_c.isAnimating) _c.repeat(reverse: true);
    } else {
      if (_c.isAnimating) _c.stop();
      _c.value = 1.0; // 常显
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final opacity = widget.frozen
        ? const AlwaysStoppedAnimation<double>(0.35) // stream:冻结 = 半透明静态占位
        : Tween(begin: 0.1, end: 1.0).animate(_c);
    return FadeTransition(
      opacity: opacity,
      child: Container(
        width: 7,
        height: 16,
        margin: const EdgeInsets.only(left: 2),
        color: PLColors.of(context).accent,
      ),
    );
  }
}

// ── approval bar (Beta phase 1: read-only visibility) ────────────────────────

class _ApprovalBar extends StatelessWidget {
  final WorkStore work;
  const _ApprovalBar({required this.work});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<List<WorkInteraction>>(
      valueListenable: work.pendingRequests,
      builder: (context, cards, _) {
        // 需求4改动4渲染顺序:真卡片(pendingRequests,可操作) → 只读镜像
        // (informationalPending,answerable:false / 无真 payload 的条目) →
        // 空则不渲染。informationalPending 是 approvals × pendingRequests
        // 的派生(work_store._rederiveInformational):cards 为空时 approvals
        // 非空 ⟺ informationalPending 非空,旧 kind-only 黄条不再单独走。
        if (cards.isNotEmpty) {
          // 结构性防溢出:外层 Flexible(loose) 给了有界高度,这里整体滚动,
          // 卡再多/键盘再高也只会滚,绝不撑爆 Column。
          return SingleChildScrollView(
            child: Column(
              children: [
                for (final card in cards)
                  _InteractionCard(card: card, work: work),
              ],
            ),
          );
        }
        return ValueListenableBuilder<List<WorkApproval>>(
          valueListenable: work.informationalPending,
          builder: (context, readonly, _) {
            if (readonly.isEmpty) return const SizedBox.shrink();
            return SingleChildScrollView(
              child: Column(
                children: [
                  for (final a in readonly)
                    _ReadonlyInteractionCard(card: a, work: work),
                ],
              ),
            );
          },
        );
      },
    );
  }
}

/// 需求4:只读镜像卡 —— 手机腿已超时(answerable:false,终态文案)或没有
/// 真 payload 卡(「正在同步待办详情…」,pending_interactions_req 12 秒超时
/// 后切「插件可能版本过旧」文案)。显示 kind/toolName/displayReason/
/// questionCount;本机不可代答,只有刷新按钮(触发一次 pending_interactions_req)。
class _ReadonlyInteractionCard extends StatefulWidget {
  final WorkApproval card;
  final WorkStore work;
  const _ReadonlyInteractionCard({required this.card, required this.work});

  @override
  State<_ReadonlyInteractionCard> createState() =>
      _ReadonlyInteractionCardState();
}

class _ReadonlyInteractionCardState extends State<_ReadonlyInteractionCard> {
  bool _refreshing = false;

  /// answerable 未知时:pending_interactions_req 超时(旧 host 不回 ack)→
  /// 切「未能获取待办内容…」终态文案。
  bool _fetchTimedOut = false;

  Future<void> _refresh() async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    final ok = await widget.work.requestPendingInteractions();
    if (mounted) {
      setState(() {
        _refreshing = false;
        // 超时 → 终态文案;成功时 host 会重推富化 approval_state(重建本卡
        // 或升格真卡片),本卡随 notifier 更新,无需就地改文案
        if (!ok) _fetchTimedOut = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.card;
    // 三分状态:answerable==false = 手机腿超时(终态文案);answerable 未知
    // 且未拉取超时 = 同步中;pending_interactions_req 12 秒无 ack = 插件过旧。
    final timedOut = c.answerable == false;
    final kind = c.kind;
    final isQuestion = kind == 'question';
    final String fallbackTitle;
    if (isQuestion) {
      fallbackTitle = '模型请求你的输入';
    } else if (kind == null) {
      fallbackTitle = '待办详情同步中';
    } else {
      fallbackTitle = '工具 ${c.toolName ?? ""} 请求越权执行';
    }
    final title = c.displayReason ?? c.reason ?? fallbackTitle;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(10, 6, 10, 0),
      decoration: BoxDecoration(
        color: const Color(0xFF332B18),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFF8A6D3B)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 状态条:kind 徽标 + toolName chip + 刷新
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 9, 12, 0),
            child: Row(
              children: [
                const Icon(
                  Icons.shield_outlined,
                  size: 15,
                  color: Color(0xFFFFD54F),
                ),
                const SizedBox(width: 7),
                Text(
                  isQuestion
                      ? '模型提问'
                      : kind == null
                      ? '待办'
                      : '等待审批',
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: Color(0xFFFFD54F),
                  ),
                ),
                const Spacer(),
                if (c.toolName != null)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0x29FFD54F),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      c.toolName!,
                      style: const TextStyle(
                        fontSize: 11,
                        color: Color(0xFFFFD54F),
                        fontFamily: 'monospace',
                      ),
                    ),
                  ),
                SizedBox(
                  width: 30,
                  height: 30,
                  child: IconButton(
                    padding: EdgeInsets.zero,
                    iconSize: 16,
                    tooltip: '刷新待办',
                    onPressed: _refreshing ? null : _refresh,
                    icon: _refreshing
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Color(0xFFFFD54F),
                            ),
                          )
                        : const Icon(Icons.refresh, color: Color(0xFFFFD54F)),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 5, 12, 0),
            child: Text(
              title,
              style: const TextStyle(fontSize: 13, color: Colors.white70),
            ),
          ),
          // 需求4改动4三分文案:answerable==false → 终态;未知 → 同步中,
          // pending_interactions_req 超时后切「插件可能版本过旧」
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Text(
                    timedOut
                        ? '电脑端正在等待你处理这条提问/审批（手机端已超过可接管时限）'
                        : _fetchTimedOut
                        ? '未能获取待办内容，电脑端插件可能版本过旧——可到电脑端处理或更新插件'
                        : '正在同步待办详情…',
                    style: TextStyle(
                      fontSize: 12,
                      color: timedOut
                          ? const Color(0xFFFFD54F)
                          : Colors.white38,
                    ),
                  ),
                ),
              ],
            ),
          ),
          // questionCount 需求4改动4:只读镜像标注问题数(host 富化字段)
          if (isQuestion && (c.questionCount ?? 0) > 0)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
              child: Text(
                '共 ${c.questionCount} 个问题',
                style: const TextStyle(fontSize: 11.5, color: Colors.white38),
              ),
            ),
          const SizedBox(height: 12),
        ],
      ),
    );
  }
}

/// 可操作的审批/提问卡（桌面 dsh-client-ui-approval 同款语义）：黄色警示条 +
/// 标题 + 主体。审批卡=「拒绝 / 允许一次」两个按钮；提问卡=每个问题的选项列表
/// （单选/多选）+ 可选自定义输入 + 提交。先答先生效：另一端答了本卡被
/// approval_resolved 撤掉；本端发送后按钮置灰等 resolved。
/// 需求4改动5:answerable==false(手机腿超时,真卡就地降级)为只读态 —— 隐藏
/// 操作按钮,状态条改「等待电脑端处理，本机不可代答」+刷新。
class _InteractionCard extends StatefulWidget {
  final WorkInteraction card;
  final WorkStore work;
  const _InteractionCard({required this.card, required this.work});

  @override
  State<_InteractionCard> createState() => _InteractionCardState();
}

class _InteractionCardState extends State<_InteractionCard> {
  /// per-question selection (question kind only)
  final Map<String, Set<String>> _selected = {};
  final Map<String, TextEditingController> _custom = {};
  bool _sending = false;
  String? _error;

  /// 只读态刷新按钮的防抖标志(触发一次 pending_interactions_req)
  bool _refreshing = false;

  Future<void> _refresh() async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    await widget.work.requestPendingInteractions();
    if (mounted) setState(() => _refreshing = false);
  }

  @override
  void dispose() {
    for (final c in _custom.values) {
      c.dispose();
    }
    super.dispose();
  }

  Set<String> _selOf(WorkQuestion q) =>
      _selected.putIfAbsent(q.id, () => <String>{});

  Future<void> _sendApproval(bool allow) async {
    if (_sending || widget.card.answered) return;
    setState(() {
      _sending = true;
      _error = null;
    });
    final outcome = await widget.work.answerApproval(widget.card, allow);
    if (!mounted) return;
    // 需求4改动7:gone = host 报「该请求已结束(可能在电脑端已处理)」,卡已
    // 从 pendingRequests 移除(store 侧 _answerFailureOutcome),本卡即将随
    // notifier 消失 —— snackbar 提示后不再 setState(避免操作已卸载的卡)。
    if (outcome.gone) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('该请求已在电脑端处理完成')));
      return;
    }
    setState(() {
      _sending = false;
      _error = outcome.error;
    });
  }

  Future<void> _sendAnswers() async {
    if (_sending || widget.card.answered) return;
    final answers = <Map<String, dynamic>>[];
    for (final q in widget.card.questions) {
      final custom = _custom[q.id]?.text.trim() ?? '';
      final sel = _selOf(q).toList();
      if (sel.isEmpty && custom.isEmpty) {
        setState(() => _error = '「${q.header ?? q.question}」还没有选择');
        return;
      }
      answers.add({
        'id': q.id,
        'selected': sel,
        if (custom.isNotEmpty) 'custom': custom,
      });
    }
    setState(() {
      _sending = true;
      _error = null;
    });
    final outcome = await widget.work.answerQuestion(widget.card, answers);
    if (!mounted) return;
    // 需求4改动7:gone 语义同 _sendApproval(snackbar 提示,卡随 notifier 消失)
    if (outcome.gone) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('该请求已在电脑端处理完成')));
      return;
    }
    setState(() {
      _sending = false;
      _error = outcome.error;
    });
  }

  String get _title {
    final c = widget.card;
    if (c.kind == 'question') return c.displayReason ?? '模型请求你的输入';
    return c.displayReason ?? c.reason ?? '工具 ${c.toolName ?? ""} 请求越权执行';
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.card;
    final answered = c.answered;
    // 需求4改动5:answerable==false = 手机腿已超时,真卡降级只读态
    final readonly = c.answerable == false;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(10, 6, 10, 0),
      decoration: BoxDecoration(
        color: const Color(0xFF332B18),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: answered ? const Color(0xFF5A5140) : const Color(0xFF8A6D3B),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 警示 strip（桌面 pendingInteraction 卡同款）
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 9, 12, 0),
            child: Row(
              children: [
                Icon(
                  readonly || answered
                      ? Icons.hourglass_bottom
                      : Icons.shield_outlined,
                  size: 15,
                  color: const Color(0xFFFFD54F),
                ),
                const SizedBox(width: 7),
                Text(
                  readonly
                      ? '等待电脑端处理，本机不可代答'
                      : answered
                      ? '已在本机处理，等待电脑确认…'
                      : (c.kind == 'question' ? '模型提问' : '等待审批'),
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: Color(0xFFFFD54F),
                  ),
                ),
                const Spacer(),
                if (c.toolName != null)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0x29FFD54F),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      c.toolName!,
                      style: const TextStyle(
                        fontSize: 11,
                        color: Color(0xFFFFD54F),
                        fontFamily: 'monospace',
                      ),
                    ),
                  ),
                // 只读态刷新:拉一次最新待办状态(host settle 后 approval_state
                // 的 interactionIds 对账会把本卡撤掉)
                if (readonly)
                  SizedBox(
                    width: 30,
                    height: 30,
                    child: IconButton(
                      padding: EdgeInsets.zero,
                      iconSize: 16,
                      tooltip: '刷新待办',
                      onPressed: _refreshing ? null : _refresh,
                      icon: _refreshing
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Color(0xFFFFD54F),
                              ),
                            )
                          : const Icon(Icons.refresh, color: Color(0xFFFFD54F)),
                    ),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 5, 12, 0),
            child: Text(
              _title,
              style: const TextStyle(fontSize: 13, color: Colors.white70),
            ),
          ),
          if (c.kind == 'approval') ...[
            // 只读态:隐藏「拒绝/允许一次」(需求4改动5)
            if (!readonly)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
                child: Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: answered || _sending
                            ? null
                            : () => _sendApproval(false),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: const Color(0xFFE57373),
                          side: const BorderSide(color: Color(0xFF8A5A5A)),
                          minimumSize: const Size(0, 38),
                        ),
                        child: Text(
                          answered ? '已发送' : '拒绝',
                          style: const TextStyle(fontSize: 13),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton(
                        onPressed: answered || _sending
                            ? null
                            : () => _sendApproval(true),
                        style: FilledButton.styleFrom(
                          backgroundColor: const Color(0xFF4E7FA8),
                          minimumSize: const Size(0, 38),
                        ),
                        child: _sending
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white70,
                                ),
                              )
                            : const Text(
                                '允许一次',
                                style: TextStyle(fontSize: 13),
                              ),
                      ),
                    ),
                  ],
                ),
              ),
          ] else ...[
            // 高度兜底在 _ApprovalBar 外层(Flexible+滚动):这里不再自行设限
            // ——按屏高/viewInsets 算约束在 Scaffold body 内都拿不到真值。
            // 只读态问题列表保留展示详情,但选项禁点(answered || readonly)。
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final q in c.questions)
                    _questionBlock(q, answered || readonly),
                ],
              ),
            ),
            // 只读态:隐藏「提交回答」(需求4改动5)
            if (!readonly)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                child: SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: answered || _sending ? null : _sendAnswers,
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF4E7FA8),
                      minimumSize: const Size(0, 38),
                    ),
                    child: _sending
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white70,
                            ),
                          )
                        : Text(
                            answered ? '已提交' : '提交回答',
                            style: const TextStyle(fontSize: 13),
                          ),
                  ),
                ),
              ),
          ],
          if (_error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
              child: Text(
                _error!,
                style: const TextStyle(fontSize: 12, color: Color(0xFFE57373)),
              ),
            ),
        ],
      ),
    );
  }

  Widget _questionBlock(WorkQuestion q, bool answered) {
    final sel = _selOf(q);
    final title = q.header != null && q.header!.isNotEmpty
        ? '${q.header}：${q.question}'
        : q.question;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: const TextStyle(fontSize: 12.5, color: Colors.white70),
          ),
          if (q.detail != null && q.detail!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                q.detail!,
                style: const TextStyle(fontSize: 11.5, color: Colors.white38),
              ),
            ),
          for (final opt in q.options)
            InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: answered
                  ? null
                  : () => setState(() {
                      if (q.multiSelect) {
                        sel.contains(opt.label)
                            ? sel.remove(opt.label)
                            : sel.add(opt.label);
                      } else {
                        sel
                          ..clear()
                          ..add(opt.label);
                      }
                    }),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 5),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      q.multiSelect
                          ? (sel.contains(opt.label)
                                ? Icons.check_box
                                : Icons.check_box_outline_blank)
                          : (sel.contains(opt.label)
                                ? Icons.radio_button_checked
                                : Icons.radio_button_unchecked),
                      size: 16,
                      color: sel.contains(opt.label)
                          ? const Color(0xFFA5CCEE)
                          : Colors.white38,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            opt.label,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: sel.contains(opt.label)
                                  ? const Color(0xFFA5CCEE)
                                  : Colors.white70,
                            ),
                          ),
                          if (opt.description != null &&
                              opt.description!.isNotEmpty)
                            Text(
                              opt.description!,
                              style: const TextStyle(
                                fontSize: 11,
                                color: Colors.white38,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          // 自定义输入（无选项时的自由回答，或有选项时的补充说明）
          if (q.options.isEmpty || _custom.containsKey(q.id))
            Padding(
              padding: const EdgeInsets.only(top: 4, bottom: 2),
              child: TextField(
                controller: _custom.putIfAbsent(
                  q.id,
                  () => TextEditingController(),
                ),
                enabled: !answered,
                maxLines: 2,
                style: const TextStyle(fontSize: 12.5),
                decoration: InputDecoration(
                  hintText: q.options.isEmpty ? '输入你的回答…' : '补充说明（可选）',
                  isDense: true,
                  filled: true,
                  fillColor: const Color(0xFF242A32),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            )
          else if (q.options.isNotEmpty)
            TextButton(
              onPressed: answered
                  ? null
                  : () => setState(() {
                      // 展开自定义输入框
                      _custom.putIfAbsent(q.id, () => TextEditingController());
                    }),
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 0),
                minimumSize: const Size(0, 28),
              ),
              child: const Text(
                '+ 自定义回答',
                style: TextStyle(fontSize: 11.5, color: Colors.white38),
              ),
            ),
        ],
      ),
    );
  }
}

// ── inline status strips ─────────────────────────────────────────────────────

/// Inline banners between the timeline and the composer: the in-chat
/// "connection lost" strip (the link chip lives on the session list only, so
/// a dead link mid-chat used to read as a frozen model with a live stop
/// button) and the previous turn's end reason when it was not a clean
/// completion (error / max-tokens / interrupted — previously invisible).
class _InlineStatusStrip extends StatelessWidget {
  final WorkStore work;
  const _InlineStatusStrip({required this.work});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: work.linkDown,
      builder: (context, down, _) => ValueListenableBuilder<String?>(
        valueListenable: work.archivedBanner,
        builder: (context, archived, _) => ValueListenableBuilder<String?>(
          valueListenable: work.lastTurnEnd,
          builder: (context, reason, _) {
            final c = PLColors.of(context);
            final rows = <Widget>[];
            if (down) {
              rows.add(
                Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: 5,
                    horizontal: 14,
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.wifi_off, size: 13, color: c.danger),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '与电脑的连接已断开，正在等待恢复…',
                          style: TextStyle(fontSize: 11, color: c.danger),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            }
            if (archived != null) {
              rows.add(
                Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: 5,
                    horizontal: 14,
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.archive_outlined, size: 13, color: c.warning),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          archived,
                          style: TextStyle(fontSize: 11, color: c.warning),
                        ),
                      ),
                      TextButton(
                        onPressed: work.leaveSession,
                        style: TextButton.styleFrom(
                          minimumSize: const Size(0, 26),
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                        ),
                        child: Text(
                          '返回列表',
                          style: TextStyle(fontSize: 11, color: c.textTertiary),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            }
            const badReasons = {
              'error',
              'max-tokens',
              'interrupted',
              'aborted',
            };
            if (reason != null && badReasons.contains(reason)) {
              rows.add(
                Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: 5,
                    horizontal: 14,
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.info_outline, size: 13, color: c.warning),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          _turnEndLabel(reason),
                          style: TextStyle(fontSize: 11, color: c.warning),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            }
            if (rows.isEmpty) return const SizedBox.shrink();
            return Column(mainAxisSize: MainAxisSize.min, children: rows);
          },
        ),
      ),
    );
  }
}

String _turnEndLabel(String reason) {
  switch (reason) {
    case 'error':
      return '上一回合异常结束（模型/网络错误）';
    case 'max-tokens':
      return '上一回合因长度上限被截断';
    case 'interrupted':
      return '上一回合已被中断';
    case 'aborted':
      return '上一回合已中止';
    default:
      return '回合结束：$reason';
  }
}

// ── composer ──────────────────────────────────────────────────────────────────

class _Composer extends StatelessWidget {
  final WorkStore work;
  final TextEditingController controller;
  final FocusNode focus;

  /// chip 条已移到输入框外（`_ComposerTokenBar`），这里只关心「有没有」
  /// —— 决定提示语与发送按钮可用性。
  final bool hasTokens;

  /// Any draft attachment (images or files) — drives the "+" accent color and
  /// keeps the send button in send mode.
  final bool hasAttachments;
  final VoidCallback onSend;
  final VoidCallback onAttach;

  const _Composer({
    required this.work,
    required this.controller,
    required this.focus,
    required this.hasTokens,
    this.hasAttachments = false,
    required this.onSend,
    required this.onAttach,
  });

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: work.agentRunning,
      builder: (context, running, _) => ValueListenableBuilder<String>(
        valueListenable: work.streamingText,
        builder: (context, streaming, _) {
          final busy = running || streaming.isNotEmpty;
          return Container(
            padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                // 1.2.0:「+」入口 = 添加文件 / 添加图片(图片再分相册/取景)。
                // 图标常驻 + 号:草稿态由下方缩略图条表达,入口本身不承担状态。
                // 固定 44×44 盒(与发送按钮同规格):IconButton 在手机端默认撑到
                // 48×48 触控盒,贴底对齐时会比 44.5 高的输入框高出 1.75dp,再加
                // 原先的 bottom:4 内边距,圆心整体比输入框中线高 5.75dp。
                SizedBox(
                  width: 44,
                  height: 44,
                  child: IconButton(
                    icon: Icon(
                      Icons.add_circle_outline,
                      size: 24,
                      color: hasAttachments
                          ? PLColors.of(context).warning
                          : PLColors.of(context).textTertiary,
                    ),
                    tooltip: '添加附件',
                    onPressed: onAttach,
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  // 1.2.1:输入框 = 一个圆角胶囊壳，只装纯文本正文。命令/引用
                  // chip 不在壳内（见 `_ComposerTokenBar`）——早先把 chip 排进
                  // 同一行，选中一个命令后正文只剩右侧窄窄一列，真机排版不可
                  // 用；移出后正文独占整行，chip 仍然只能整块删、命令永远在前。
                  child: Container(
                    decoration: BoxDecoration(
                      color: PLColors.of(context).containerBg,
                      borderRadius: BorderRadius.circular(22),
                    ),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: TextField(
                      controller: controller,
                      focusNode: focus,
                      minLines: 1,
                      maxLines: 5,
                      style: const TextStyle(fontSize: 15),
                      textInputAction: TextInputAction.newline,
                      decoration: InputDecoration(
                        hintText: hasTokens
                            ? '补充说明（可留空）'
                            : (busy ? '模型运行中——发送将排队' : '输入消息… (/ 命令 · @ 引用)'),
                        hintStyle: TextStyle(
                          fontSize: 13,
                          color: PLColors.of(context).textDisabled,
                        ),
                        isDense: true,
                        border: InputBorder.none,
                        contentPadding: const EdgeInsets.symmetric(
                          vertical: 11,
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                // 发送/停止共用同一主按钮,只换图标:位置固定防误触,不用确认框。
                // 有草稿(文字或图片)时它永远是发送(运行中也只是入队)——点发送的
                // 位置永远不能变成停止(Happy 的 InputBar 铁律)。
                ValueListenableBuilder<TextEditingValue>(
                  valueListenable: controller,
                  builder: (context, tv, _) {
                    final hasDraft =
                        tv.text.trim().isNotEmpty ||
                        hasAttachments ||
                        hasTokens;
                    if (hasDraft || !busy) {
                      return _MainButton(
                        icon: Icons.arrow_upward,
                        onTap: hasDraft ? onSend : null,
                      );
                    }
                    return _MainButton(
                      icon: Icons.stop,
                      color: PLColors.of(context).danger,
                      onTap: () async {
                        // a dead link cannot reach the host: without this the
                        // stop spins 15s into a generic "停止失败"
                        if (work.linkDown.value) {
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text('连接已断开，等待恢复…'),
                                duration: Duration(seconds: 2),
                              ),
                            );
                          }
                          return;
                        }
                        HapticFeedback.mediumImpact();
                        final err = await work.cancel();
                        if (err != null && context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(err),
                              duration: const Duration(seconds: 2),
                            ),
                          );
                        }
                      },
                    );
                  },
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// 1.2.1:命令/引用 chip 的独立一条 —— 附件缩略图之下、输入框之上。不占
/// 正文宽度（正文独占输入框整行）；chip 再多也不挤压排版，整条横向滑动。
/// 列表顺序即发送顺序：命令由 `_applyCommandPick` 永远插到第 0 位。
class _ComposerTokenBar extends StatelessWidget {
  final List<_ComposerToken> tokens;
  final ValueChanged<int> onRemove;

  const _ComposerTokenBar({required this.tokens, required this.onRemove});

  @override
  Widget build(BuildContext context) {
    return Padding(
      // 左缘与附件缩略图条对齐（同为 10），右缘留 10 防贴边裁切阴影
      padding: const EdgeInsets.fromLTRB(10, 2, 10, 2),
      // 撑满整行：父级 Column 默认居中松约束，只缩到内容宽会让 chip 条
      // 在窄屏上飘到中间（真机排版 bug 的测试复现），这里强制占满左栏。
      child: SizedBox(
        width: double.infinity,
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (var i = 0; i < tokens.length; i++)
                Padding(
                  padding: EdgeInsets.only(
                    right: i == tokens.length - 1 ? 0 : 6,
                  ),
                  child: _ComposerTokenChip(
                    token: tokens[i],
                    onRemove: () => onRemove(i),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 1.2.1:输入框最前的原子 token 块。命令用强调色(accent)、引用用次要色,
/// 右侧 X 整块删除 —— 内部没有任何可编辑文本,自然满足「要么一起删」。
class _ComposerTokenChip extends StatelessWidget {
  final _ComposerToken token;
  final VoidCallback onRemove;

  const _ComposerTokenChip({required this.token, required this.onRemove});

  @override
  Widget build(BuildContext context) {
    final c = PLColors.of(context);
    final skill = token.kind == _ComposerTokenKind.skill;
    final command = token.kind == _ComposerTokenKind.command;
    // 命令黄、技能绿、引用次要色——与消息气泡的类型色同一套语义。
    final fg = skill ? c.success : (command ? c.warning : c.textSecondary);
    return Container(
      constraints: const BoxConstraints(maxWidth: 200),
      padding: const EdgeInsets.fromLTRB(8, 3, 2, 3),
      decoration: BoxDecoration(
        color: fg.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: fg.withValues(alpha: 0.22)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            skill
                ? Icons.auto_awesome
                : (command ? Icons.terminal : Icons.alternate_email),
            size: 13,
            color: fg,
          ),
          const SizedBox(width: 3),
          Flexible(
            child: Text(
              token.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: fg,
              ),
            ),
          ),
          InkWell(
            onTap: onRemove,
            customBorder: const CircleBorder(),
            child: Padding(
              padding: const EdgeInsets.all(3),
              child: Icon(
                Icons.close,
                size: 13,
                color: fg.withValues(alpha: 0.8),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Composer-suggestion panel: `/` shows the host command directory (zh/en
/// alias aware, locally filtered), `@` shows cwd file/dir candidates plus
/// referenced sessions. Sits directly above the input, mirrors the desktop
/// combobox semantics (focus never leaves the field).
class _SuggestPanel extends StatelessWidget {
  final _SuggestKind kind;
  final String query;
  final List<WorkCommandInfo>? commands;
  final WorkMentionResult? mentions;
  final bool loading;
  final ValueChanged<WorkCommandInfo> onCommand;
  final ValueChanged<WorkMentionFile> onFile;
  final ValueChanged<WorkMentionSession> onSession;

  const _SuggestPanel({
    required this.kind,
    required this.query,
    required this.commands,
    required this.mentions,
    required this.loading,
    required this.onCommand,
    required this.onFile,
    required this.onSession,
  });

  Widget _hint(String text) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
    child: Builder(
      builder: (context) {
        return Row(
          children: [
            if (loading) ...[
              SizedBox(
                width: 12,
                height: 12,
                child: CircularProgressIndicator(
                  strokeWidth: 1.6,
                  color: PLColors.of(context).textDisabled,
                ),
              ),
              const SizedBox(width: 8),
            ],
            Text(
              text,
              style: TextStyle(
                fontSize: 12,
                color: PLColors.of(context).textTertiary,
              ),
            ),
          ],
        );
      },
    ),
  );

  Widget _groupLabel(String text) => Padding(
    padding: const EdgeInsets.fromLTRB(14, 8, 14, 2),
    child: Builder(
      builder: (context) => Text(
        text,
        style: TextStyle(
          fontSize: 10,
          color: PLColors.of(context).textDisabled,
          letterSpacing: 1.2,
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final children = <Widget>[];
    if (kind == _SuggestKind.command) {
      final q = query.toLowerCase();
      final all = commands ?? const <WorkCommandInfo>[];
      bool hit(WorkCommandInfo c) => q.isEmpty
          ? true
          : c.name.toLowerCase().contains(q) ||
                c.aliases.any((a) => a.toLowerCase().contains(q)) ||
                (c.description?.toLowerCase().contains(q) ?? false);
      // 命令优先:同名 skill 不再单独列(Host 的裁决也是 command 优先)。
      final commandNames = {
        for (final c in all.where((c) => !c.isSkill)) c.name.toLowerCase(),
      };
      final cmdHits = all.where((c) => !c.isSkill && hit(c)).toList();
      final skillHits = all
          .where(
            (c) =>
                c.isSkill &&
                !commandNames.contains(c.name.toLowerCase()) &&
                hit(c),
          )
          .toList();
      if (commands == null && loading) {
        children.add(_hint('正在获取命令与技能…'));
      } else if (cmdHits.isEmpty && skillHits.isEmpty) {
        children.add(_hint('无匹配'));
      } else {
        if (cmdHits.isNotEmpty) {
          children.add(_groupLabel('命令'));
          for (final c in cmdHits) {
            final zh = c.aliases
                .where((a) => RegExp(r'[\u4e00-\u9fa5]').hasMatch(a))
                .toList();
            children.add(
              ListTile(
                dense: true,
                visualDensity: VisualDensity.compact,
                leading: Icon(
                  Icons.terminal,
                  size: 18,
                  color: PLColors.of(context).warning,
                ),
                title: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        '/${c.name}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 14,
                          fontFamily: 'monospace',
                        ),
                      ),
                    ),
                    if (zh.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 1,
                        ),
                        decoration: BoxDecoration(
                          color: PLColors.of(context).warning
                              .withValues(alpha: 0.13),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          '/${zh.first}',
                          style: TextStyle(
                            fontSize: 10,
                            color: PLColors.of(context).gold,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                subtitle: (c.description?.isNotEmpty ?? false)
                    ? Text(
                        c.description!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: PLColors.of(context).textTertiary,
                        ),
                      )
                    : null,
                onTap: () => onCommand(c),
              ),
            );
          }
        }
        if (skillHits.isNotEmpty) {
          children.add(_groupLabel('技能'));
          for (final c in skillHits) {
            children.add(
              ListTile(
                dense: true,
                visualDensity: VisualDensity.compact,
                leading: Icon(
                  Icons.auto_awesome,
                  size: 18,
                  color: PLColors.of(context).success,
                ),
                title: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        '/${c.name}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 14,
                          fontFamily: 'monospace',
                        ),
                      ),
                    ),
                    if (!c.modelInvocable) ...[
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 1,
                        ),
                        decoration: BoxDecoration(
                          color: PLColors.of(context).accent
                              .withValues(alpha: 0.13),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          '仅用户',
                          style: TextStyle(
                            fontSize: 10,
                            color: PLColors.of(context).accent,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                subtitle:
                    ((c.description?.isNotEmpty ?? false) ||
                        (c.whenToUse?.isNotEmpty ?? false))
                    ? Text(
                        (c.description?.isNotEmpty ?? false)
                            ? c.description!
                            : c.whenToUse!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: PLColors.of(context).textTertiary,
                        ),
                      )
                    : null,
                onTap: () => onCommand(c),
              ),
            );
          }
        }
      }
    } else {
      final m = mentions;
      if (loading && m == null) {
        children.add(_hint('搜索中…'));
      } else if (m == null) {
        // 1.2.0:ack 失败/超时(旧 host 或电脑端未就绪)不能伪装成「无匹配」
        children.add(_hint('候选读取失败，请稍后重试'));
      } else if (m.files.isEmpty && m.sessions.isEmpty) {
        children.add(
          _hint(m.degraded == 'no-agent' ? '电脑端尚未激活该会话，可先发一条消息再引用' : '无匹配'),
        );
      } else {
        if (m.degraded == 'no-agent') {
          children.add(_hint('电脑端尚未激活该会话，以下来自工作目录'));
        }
        if (m.sessions.isNotEmpty) {
          children.add(_groupLabel('会话'));
          for (final s in m.sessions) {
            children.add(
              ListTile(
                dense: true,
                visualDensity: VisualDensity.compact,
                leading: Icon(
                  Icons.forum_outlined,
                  size: 18,
                  color: PLColors.of(context).accent,
                ),
                title: Text(
                  s.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13),
                ),
                onTap: () => onSession(s),
              ),
            );
          }
        }
        if (m.files.isNotEmpty) {
          children.add(_groupLabel('文件'));
          for (final f in m.files) {
            children.add(
              ListTile(
                dense: true,
                visualDensity: VisualDensity.compact,
                leading: Icon(
                  f.isDirectory
                      ? Icons.folder_outlined
                      : Icons.insert_drive_file_outlined,
                  size: 18,
                  color: f.isDirectory
                      ? PLColors.of(context).warning
                      : PLColors.of(context).textTertiary,
                ),
                title: Text(
                  f.isDirectory ? '${f.path}/' : f.path,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontFamily: 'monospace',
                  ),
                ),
                trailing: f.isDirectory
                    ? Icon(
                        Icons.chevron_right,
                        size: 16,
                        color: PLColors.of(context).textDisabled,
                      )
                    : null,
                onTap: () => onFile(f),
              ),
            );
          }
        }
      }
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 0, 10, 4),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 244),
        // Material 而不是 Container(decoration):ListTile 会在最近的 Material
        // 祖先上画背景/水波纹,夹一层带底色的 DecoratedBox 会触发 debug 断言
        // 「ListTile background color or ink splashes may be invisible」(真机
        // debug 打开面板即红屏)。shape 保留原圆角 + 分隔线边框。
        child: Material(
          color: PLColors.of(context).containerBg,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: PLColors.of(context).divider),
          ),
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.symmetric(vertical: 4),
            children: children,
          ),
        ),
      ),
    );
  }
}

/// Draft image chips above the composer: thumbnail + per-item remove.
class _AttachmentBar extends StatelessWidget {
  final List<WorkSendAttachment> attachments;
  final List<WorkSendFile> files;
  final ValueChanged<int> onRemove;
  final ValueChanged<int> onRemoveFile;
  const _AttachmentBar({
    required this.attachments,
    this.files = const [],
    required this.onRemove,
    required this.onRemoveFile,
  });

  @override
  Widget build(BuildContext context) {
    final imageCount = attachments.length;
    final total = imageCount + files.length;
    return SizedBox(
      height: 78,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(10, 4, 10, 4),
        itemCount: total,
        separatorBuilder: (_, __) => const SizedBox(width: 8),
        itemBuilder: (context, i) {
          // 图片在前、文件在后:与发送顺序一致(图片走 dsh 图片准入,文件走
          // fileUploads 暂存,两边在 content 里各自成块,顺序不影响语义)。
          if (i >= imageCount) {
            final f = files[i - imageCount];
            return Stack(
              children: [
                Container(
                  width: 70,
                  height: 70,
                  decoration: BoxDecoration(
                    color: PLColors.of(context).containerBg,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  padding: const EdgeInsets.symmetric(horizontal: 5),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        _draftFileIcon(f.name),
                        size: 22,
                        color: PLColors.of(context).textSecondary,
                      ),
                      const SizedBox(height: 3),
                      Text(
                        f.name,
                        maxLines: 2,
                        textAlign: TextAlign.center,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 9,
                          height: 1.15,
                          color: PLColors.of(context).textTertiary,
                        ),
                      ),
                    ],
                  ),
                ),
                Positioned(
                  right: -2,
                  top: -2,
                  child: GestureDetector(
                    onTap: () => onRemoveFile(i - imageCount),
                    child: Container(
                      width: 20,
                      height: 20,
                      decoration: const BoxDecoration(
                        color: Colors.black87,
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(
                        Icons.close,
                        size: 14,
                        color: Colors.white70,
                      ),
                    ),
                  ),
                ),
              ],
            );
          }
          final a = attachments[i];
          return Stack(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Image.memory(
                  a.bytes,
                  width: 70,
                  height: 70,
                  fit: BoxFit.cover,
                  gaplessPlayback: true,
                ),
              ),
              Positioned(
                right: -2,
                top: -2,
                child: GestureDetector(
                  onTap: () => onRemove(i),
                  child: Container(
                    width: 20,
                    height: 20,
                    decoration: const BoxDecoration(
                      color: Colors.black87,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.close,
                      size: 14,
                      color: Colors.white70,
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  static IconData _draftFileIcon(String name) {
    final i = name.lastIndexOf('.');
    final ext = i > 0 && i < name.length - 1
        ? name.substring(i + 1).toLowerCase()
        : '';
    switch (ext) {
      case 'pdf':
        return Icons.picture_as_pdf_outlined;
      case 'zip':
      case 'rar':
      case '7z':
      case 'tar':
      case 'gz':
        return Icons.folder_zip_outlined;
      case 'mp4':
      case 'mov':
      case 'mkv':
        return Icons.movie_outlined;
      case 'mp3':
      case 'wav':
      case 'm4a':
        return Icons.audiotrack_outlined;
      case 'xls':
      case 'xlsx':
      case 'csv':
        return Icons.table_chart_outlined;
      case 'doc':
      case 'docx':
        return Icons.description_outlined;
      case 'ppt':
      case 'pptx':
        return Icons.slideshow_outlined;
      default:
        return Icons.insert_drive_file_outlined;
    }
  }
}

class _MainButton extends StatelessWidget {
  final IconData icon;
  final VoidCallback? onTap;
  final Color? color;
  const _MainButton({required this.icon, this.onTap, this.color});

  @override
  Widget build(BuildContext context) {
    final c = PLColors.of(context);
    return Material(
      // 品牌蓝 3B7CB5 两档通用(浅色档 accent 同值;深色档现值原样);禁用态
      // 底/图标走弱化 token。启用态图标恒白——蓝底前景,PLColors 20 槽位无
      // onAccent(接口冻结不新增),保留 Colors.white 语义常量。
      color: onTap == null
          ? c.divider.withValues(alpha: 0.45)
          : (color ?? const Color(0xFF3B7CB5)),
      borderRadius: BorderRadius.circular(22),
      child: InkWell(
        borderRadius: BorderRadius.circular(22),
        onTap: onTap,
        child: SizedBox(
          width: 44,
          height: 44,
          child: Icon(
            icon,
            size: 22,
            color: onTap == null ? c.textDisabled : Colors.white,
          ),
        ),
      ),
    );
  }
}

// ── session entry sheet(需求2:模型+权限多功能入口)─────────────────────────────

/// 入口 sheet 的目标子页。await [showSessionEntrySheet] 拿到 target 后用外层
/// page context 打开对应弹层——sheet 的 builder context 已随 pop dispose,
/// 绝不能用它再开下一层弹层。
enum _SessionEntryTarget { model, permission, context }

/// 1.2.3: 新建对话前的模式选择弹层。返回 dsh Agent preset id（standard /
/// ptc / minimal / cordis），取消返回 null。四种模式的 id 是 dsh 内置稳定
/// 值；说明文案与桌面模式菜单一致（见 work_presets.dart）。
/// [initialPreset] 仅用于高亮当前默认模式，仍须用户点击才返回。
Future<String?> showNewSessionModeSheet(
  BuildContext context, {
  String? initialPreset,
}) {
  dismissKeyboard(); // 开弹层前清焦点,关闭后输入法不回弹
  final c = PLColors.of(context);
  Color accentOf(String id) => switch (id) {
    'standard' => c.accent,
    'ptc' => c.warning,
    'minimal' => c.textSecondary,
    'cordis' => c.success,
    _ => c.accent,
  };
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    // R6: 弹层底色走 ambient Theme 双档。
    builder: (context) => SafeArea(
      child: Container(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.78,
        ),
        padding: const EdgeInsets.all(16),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.tune, size: 18, color: c.textTertiary),
                  const SizedBox(width: 6),
                  const Expanded(
                    child: Text(
                      '选择模式',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
              Padding(
                padding: const EdgeInsets.only(left: 24, top: 2),
                child: Text(
                  '模式在任务开始时确定，开始对话后不可更改',
                  style: TextStyle(fontSize: 11, color: c.textTertiary),
                ),
              ),
              const SizedBox(height: 12),
              for (final mode in workPresetModes) ...[
                _SessionEntryCard(
                  icon: mode.icon,
                  iconColor: accentOf(mode.id),
                  title: mode.name,
                  subtitle: mode.description,
                  subtitleMaxLines: 3,
                  selected: mode.id == initialPreset,
                  onTap: () => Navigator.pop(context, mode.id),
                ),
                const SizedBox(height: 10),
              ],
            ],
          ),
        ),
      ),
    ),
  );
}

/// 需求2:右上角模型按钮的入口层——先 unawaited 非阻塞预取模型目录+权限快照
/// (loadPermission 的 in-flight 去重让权限子页二次 await 直接复用),再展示
/// 三张子卡;选中即 pop 回外层,由外层 page context 打开对应弹层。
Future<void> showSessionEntrySheet(BuildContext context, WorkStore work) async {
  dismissKeyboard(); // 开弹层前清焦点,关闭后输入法不回弹
  unawaited(work.loadCatalog());
  unawaited(work.loadPermission());
  // 1.2.1:统计数据后台预取——旧 host 对未知类型静默丢弃,6s 超时后卡片显示
  // 「未获取」,绝不能挡住入口层(旧 host 不 ack 的兼容约束)。
  unawaited(work.loadSessionStats());
  // 1.2.3: the preset normally arrived with the subscribe push; this pull only
  // covers a lost push. Old hosts never ack — title stays plain, never blocks.
  if (work.sessionPreset.value == null) unawaited(work.loadSessionPreset());
  final target = await showModalBottomSheet<_SessionEntryTarget>(
    context: context,
    // R6:弹层底色走 ambient Theme 双档。
    isScrollControlled: true,
    builder: (context) => _SessionEntrySheet(work: work),
  );
  if (target == null || !context.mounted) return;
  switch (target) {
    case _SessionEntryTarget.model:
      await showModelSheet(context, work);
      break;
    case _SessionEntryTarget.permission:
      await showPermissionSheet(context, work);
      break;
    case _SessionEntryTarget.context:
      await showContextSheet(context, work);
      break;
  }
}

/// 速度读数:≥10 取整,<10 一位小数(桌面 formatTokensPerSecond 同口径)。
String _formatTps(double? tps) {
  if (tps == null || !tps.isFinite) return '—';
  final v = tps >= 10
      ? tps.round().toString()
      : ((tps * 10).round() / 10).toString();
  return '$v tok/s';
}

/// 毫秒墙钟:不足 1 分钟 45.2s,以上 2m42s(桌面 formatDuration 同口径)。
String _formatWallMs(int? ms) {
  if (ms == null || ms <= 0) return '—';
  final s = ms / 1000;
  if (s < 60) return '${(s * 10).round() / 10}s';
  final whole = s.round();
  return '${whole ~/ 60}m${whole % 60}s';
}

/// 紧凑 token 数:517 / 12.2K / 1.2M(桌面 formatTokens 同口径)。
String _formatTokensCompact(int? value) {
  if (value == null) return '—';
  String scaled(double v) {
    if (v >= 100) return v.round().toString();
    final tenth = (v * 10).round() / 10;
    return tenth == tenth.roundToDouble()
        ? tenth.round().toString()
        : tenth.toString();
  }

  if (value < 1000) return '$value';
  if (value < 1000000) return '${scaled(value / 1000)}K';
  return '${scaled(value / 1000000)}M';
}

/// 1.2.1:上下文卡副标题——三项紧凑读数(22% · 98% · 202 tok/s)。单项缺失
/// 用「—」占位,整份快照未到/旧 host 显示「未获取」。
String _contextCardSubtitle(WorkStore work) {
  final s = work.sessionStats.value;
  if (s == null || s.isEmpty) return '未获取';
  final pct = s.contextPercent;
  final hit = s.cacheHitPercent;
  return '${pct == null ? '—' : '$pct%'} · ${hit == null ? '—' : '$hit%'} · ${_formatTps(s.tokensPerSecond)}';
}

/// 权限档位键 → 本地 zh 标签(入口卡/权限弹层共用);未知键返回 null,由调用
/// 方回退 host option.name 或原值。
String? _permissionZhLabel(String value) => switch (value) {
  'read-only' => '仅可查看',
  'workspace-write' => '工作区内修改',
  'danger-full-access' => '完全权限',
  'auto' => '自动审查',
  'custom' => '自定义',
  _ => null,
};

/// 权限卡第二行当前值:zh 映射优先,未知档位回退 host option.name,再退原键。
String _permissionDisplayLabel(WorkStore work) {
  final state = work.permissionState.value;
  final v = state?.current ?? '';
  if (v.isEmpty) return '未获取';
  return _permissionZhLabel(v) ?? _hostPermissionName(state, v) ?? v;
}

String? _hostPermissionName(WorkPermissionState? state, String value) {
  for (final o in state?.options ?? const <WorkPermissionOption>[]) {
    if (o.value == value) return o.name;
  }
  return null;
}

class _SessionEntrySheet extends StatelessWidget {
  final WorkStore work;
  const _SessionEntrySheet({required this.work});

  String _currentModelLabel() {
    final cur = work.currentModel.value;
    final id = cur?['model'];
    final catalog = work.catalog.value;
    final model = (cur != null && catalog != null)
        ? catalog.find(cur['provider'] ?? '', id ?? '')
        : null;
    return model?.name ?? (id == null || id.isEmpty ? '未选择' : id);
  }

  @override
  Widget build(BuildContext context) {
    final c = PLColors.of(context);
    return SafeArea(
      child: Container(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.72,
        ),
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.tune, size: 18, color: c.textTertiary),
                const SizedBox(width: 6),
                // 1.2.3: 标题带上本会话的模式，例如「会话设置（PTC模式）」。
                // 数据来自 host 的 agentPreset 投影（订阅推送 / 兜底请求）；
                // 旧 host 读不到时保持原来的「会话设置」，不显示错误后缀。
                Expanded(
                  child: ValueListenableBuilder<String?>(
                    valueListenable: work.sessionPreset,
                    builder: (context, preset, _) {
                      final name = workPresetName(preset);
                      return Text(
                        name == null ? '会话设置' : '会话设置（$name）',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(left: 24, top: 2),
              child: Text(
                '仅对当前会话生效',
                style: TextStyle(fontSize: 11, color: c.textTertiary),
              ),
            ),
            const SizedBox(height: 12),
            // ListenableBuilder 合并四个源:currentModel/catalog/permissionState/
            // sessionStats 任意一个写入即重绘(预取完成时当前值就地刷新,无需
            // setState)。
            ListenableBuilder(
              listenable: Listenable.merge([
                work.currentModel,
                work.catalog,
                work.permissionState,
                work.sessionStats,
              ]),
              builder: (context, _) => Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _SessionEntryCard(
                    icon: Icons.tune,
                    iconColor: c.accent,
                    title: '模型',
                    subtitle: _currentModelLabel(),
                    onTap: () =>
                        Navigator.pop(context, _SessionEntryTarget.model),
                  ),
                  const SizedBox(height: 10),
                  _SessionEntryCard(
                    icon: Icons.shield_outlined,
                    iconColor: c.warning,
                    title: '权限',
                    subtitle: _permissionDisplayLabel(work),
                    onTap: () =>
                        Navigator.pop(context, _SessionEntryTarget.permission),
                  ),
                  const SizedBox(height: 10),
                  // 1.2.1:上下文/命中/速度卡——副标题就是三项紧凑读数,
                  // 点进二级弹层看占比条与 token/耗时明细(host 原生投影)。
                  _SessionEntryCard(
                    icon: Icons.donut_large,
                    iconColor: c.textSecondary,
                    title: '上下文',
                    subtitle: _contextCardSubtitle(work),
                    onTap: () =>
                        Navigator.pop(context, _SessionEntryTarget.context),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SessionEntryCard extends StatelessWidget {
  final IconData icon;
  final Color iconColor;
  final String title;
  final String subtitle;
  final int subtitleMaxLines;
  final bool selected;
  final VoidCallback onTap;
  const _SessionEntryCard({
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.subtitleMaxLines = 1,
    this.selected = false,
  });

  @override
  Widget build(BuildContext context) {
    final c = PLColors.of(context);
    return Material(
      color: c.containerBg,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: iconColor.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, size: 20, color: iconColor),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: selected ? c.accent : null,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      maxLines: subtitleMaxLines,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.5, color: c.textTertiary),
                    ),
                  ],
                ),
              ),
              Icon(
                selected ? Icons.check_circle : Icons.chevron_right,
                size: 20,
                color: selected ? c.accent : c.textTertiary,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ── context sheet(1.2.1:上下文 / 缓存命中 / 输出速度)───────────────────────────

/// 上下文弹层:开层后由 [_ContextSheet] 自己在 initState 里拉一次(force,
/// 绕过入口预取的 in-flight 复用拿最新值)。旧 host 不 ack → 6s 超时后文案
/// 从「正在读取」变「未获取」,弹层本身不等待、不阻塞。
Future<void> showContextSheet(BuildContext context, WorkStore work) async {
  dismissKeyboard();
  await showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    builder: (context) => _ContextSheet(work: work),
  );
}

class _ContextSheet extends StatefulWidget {
  final WorkStore work;
  const _ContextSheet({required this.work});

  @override
  State<_ContextSheet> createState() => _ContextSheetState();
}

class _ContextSheetState extends State<_ContextSheet> {
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    unawaited(
      widget.work.loadSessionStats(force: true).whenComplete(() {
        if (mounted) setState(() => _loading = false);
      }),
    );
  }

  Widget _row(BuildContext context, String label, String value) {
    final c = PLColors.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: TextStyle(fontSize: 13, color: c.textSecondary),
            ),
          ),
          Text(
            value,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
          ),
        ],
      ),
    );
  }

  Widget _group(PLColors c, String title, List<Widget> rows) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 11,
              letterSpacing: 1.0,
              color: c.textDisabled,
            ),
          ),
          const SizedBox(height: 2),
          ...rows,
          Divider(height: 14, color: c.divider),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = PLColors.of(context);
    return SafeArea(
      child: ValueListenableBuilder<WorkSessionStats?>(
        valueListenable: widget.work.sessionStats,
        builder: (context, stats, _) {
          final pct = stats?.contextPercent;
          return Container(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(context).size.height * 0.78,
            ),
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.donut_large, size: 18, color: c.textTertiary),
                      const SizedBox(width: 6),
                      const Expanded(
                        child: Text(
                          '上下文',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: '刷新',
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.refresh, size: 18),
                        onPressed: () {
                          setState(() => _loading = true);
                          unawaited(
                            widget.work
                                .loadSessionStats(force: true)
                                .whenComplete(() {
                                  if (mounted) setState(() => _loading = false);
                                }),
                          );
                        },
                      ),
                    ],
                  ),
                  Padding(
                    padding: const EdgeInsets.only(left: 24, bottom: 12),
                    child: Text(
                      '桌面端同源的会话投影 · 仅对当前会话生效',
                      style: TextStyle(fontSize: 11, color: c.textTertiary),
                    ),
                  ),
                  if (stats == null)
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        vertical: 28,
                        horizontal: 12,
                      ),
                      child: Center(
                        child: Text(
                          _loading
                              ? '正在读取会话统计…'
                              : '未获取到统计\n旧版电脑端插件，或模型尚未上报 usage',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 12.5,
                            height: 1.5,
                            color: c.textTertiary,
                          ),
                        ),
                      ),
                    )
                  else ...[
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(
                          pct == null ? '—' : '$pct%',
                          style: TextStyle(
                            fontSize: 34,
                            fontWeight: FontWeight.w700,
                            color: c.accent,
                            height: 1.0,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Text(
                            pct == null
                                ? '上下文占比'
                                : '已用 ~${_formatTokensCompact(stats.usedTokens)} / ${_formatTokensCompact(stats.contextWindow)}',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: c.textTertiary,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: LinearProgressIndicator(
                        value: pct == null ? 0 : pct / 100,
                        minHeight: 7,
                        backgroundColor: c.divider,
                        color: pct != null && pct >= 85 ? c.warning : c.accent,
                      ),
                    ),
                    const SizedBox(height: 16),
                    _group(c, '缓存命中', [
                      _row(
                        context,
                        '命中率',
                        stats.cacheHitPercent == null
                            ? '—'
                            : '${stats.cacheHitPercent}%',
                      ),
                      if (stats.uncachedInputTokens != null &&
                          stats.cacheReadTokens != null &&
                          stats.cacheWriteTokens != null)
                        _row(
                          context,
                          '输入（未缓存）',
                          _formatTokensCompact(stats.uncachedInputTokens),
                        ),
                      if (stats.cacheReadTokens != null)
                        _row(
                          context,
                          '缓存读',
                          _formatTokensCompact(stats.cacheReadTokens),
                        ),
                      if (stats.cacheWriteTokens != null)
                        _row(
                          context,
                          '缓存写',
                          _formatTokensCompact(stats.cacheWriteTokens),
                        ),
                      if (stats.outputTokens != null)
                        _row(
                          context,
                          '输出',
                          _formatTokensCompact(stats.outputTokens),
                        ),
                    ]),
                    _group(c, '上下文', [
                      _row(
                        context,
                        '本次请求已用',
                        _formatTokensCompact(stats.usedTokens),
                      ),
                      _row(
                        context,
                        '容量',
                        _formatTokensCompact(stats.contextWindow),
                      ),
                      if (stats.pressureTokens != null &&
                          stats.projectedTokens != null &&
                          stats.pressureTokens != stats.projectedTokens)
                        _row(
                          context,
                          '上次请求采样',
                          _formatTokensCompact(stats.pressureTokens),
                        ),
                    ]),
                    _group(c, '速度与耗时（累计）', [
                      _row(context, '输出速度', _formatTps(stats.tokensPerSecond)),
                      if (stats.ttftSteps != null &&
                          stats.ttftSteps! > 0 &&
                          stats.ttftMs != null)
                        _row(
                          context,
                          '首字延迟（平均）',
                          _formatWallMs(
                            (stats.ttftMs! / stats.ttftSteps!).round(),
                          ),
                        ),
                      _row(context, '模型耗时', _formatWallMs(stats.llmMs)),
                      _row(context, '工具耗时', _formatWallMs(stats.toolMs)),
                      if (stats.turns != null || stats.steps != null)
                        _row(
                          context,
                          '回合 / 步数',
                          '${stats.turns ?? '—'} / ${stats.steps ?? '—'}',
                        ),
                    ]),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

// ── permission sheet(需求2)────────────────────────────────────────────────────

/// 权限卡弹层:与 showModelSheet 同型(先拉快照再开层;入口 sheet 的预取与这里
/// 复用同一 in-flight Future,通常已就绪不再发帧)。
Future<void> showPermissionSheet(BuildContext context, WorkStore work) async {
  dismissKeyboard();
  await work.loadPermission();
  if (!context.mounted) return;
  await showModalBottomSheet(
    context: context,
    // R6:弹层底色走 ambient Theme 双档。
    isScrollControlled: true,
    builder: (context) => _PermissionSheet(work: work),
  );
}

class _PermissionSheet extends StatefulWidget {
  final WorkStore work;
  const _PermissionSheet({required this.work});

  @override
  State<_PermissionSheet> createState() => _PermissionSheetState();
}

class _PermissionSheetState extends State<_PermissionSheet> {
  bool _switching = false;
  String? _error;

  Future<void> _apply(WorkPermissionOption opt) async {
    // 高风险档位先过风险确认,取消则原地不动
    final confirmed = await _confirmRisk(opt.value);
    if (confirmed != true || !mounted) return;
    setState(() {
      _switching = true;
      _error = null;
    });
    final err = await widget.work.selectPermission(opt.value);
    if (!mounted) return;
    setState(() {
      _switching = false;
      _error = err;
    });
    if (err == null) {
      dismissKeyboard(); // 关闭弹层前清焦点,避免键盘跟着回弹
      Navigator.pop(context);
    }
  }

  /// danger-full-access / auto 的风险确认;其余档位直接放行。
  Future<bool?> _confirmRisk(String value) {
    if (value != 'danger-full-access' && value != 'auto') {
      return Future.value(true);
    }
    final full = value == 'danger-full-access';
    return showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(
          full ? '确认启用完全权限？' : '确认启用自动审查（实验）？',
          style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
        ),
        content: Text(
          full ? '启用完全权限后，智能体将减少确认步骤，文件修改与命令执行等操作不再逐项请求确认，仅建议在你信任当前任务时使用。' : '自动审查不使用沙箱，由智能体自行判断哪些操作无需确认即放行。此功能仍属实验性，可能误放行或误拒绝，并会消耗额外 token。',
          style: const TextStyle(fontSize: 14, height: 1.4),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('我已了解风险，并愿意继续'),
          ),
        ],
      ),
    );
  }

  IconData _optionIcon(String value) => switch (value) {
    'read-only' => Icons.visibility_outlined,
    'workspace-write' => Icons.edit_outlined,
    'danger-full-access' => Icons.warning_amber_rounded,
    'auto' => Icons.fact_check_outlined,
    'custom' => Icons.tune,
    _ => Icons.shield_outlined,
  };

  @override
  Widget build(BuildContext context) {
    final c = PLColors.of(context);
    return SafeArea(
      child: Container(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.72,
        ),
        padding: const EdgeInsets.all(16),
        child: _switching
            ? const Center(
                child: Padding(
                  padding: EdgeInsets.all(24),
                  child: CircularProgressIndicator(),
                ),
              )
            : ValueListenableBuilder<WorkPermissionState?>(
                valueListenable: widget.work.permissionState,
                builder: (context, state, _) {
                  final options =
                      state?.options ?? const <WorkPermissionOption>[];
                  final current = state?.current ?? '';
                  final writable = state?.writable ?? false;
                  return ListView(
                    shrinkWrap: true,
                    children: [
                      Row(
                        children: [
                          Icon(
                            Icons.shield_outlined,
                            size: 18,
                            color: c.textTertiary,
                          ),
                          const SizedBox(width: 6),
                          const Expanded(
                            child: Text(
                              '权限',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                      if (_error != null)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: Text(
                            _error!,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: c.danger, fontSize: 13),
                          ),
                        ),
                      if (state == null)
                        Padding(
                          padding: const EdgeInsets.all(20),
                          child: Center(
                            child: Text(
                              '权限信息不可用（电脑端插件需要升级）',
                              style: TextStyle(color: c.textTertiary),
                            ),
                          ),
                        )
                      else ...[
                        if (!writable)
                          Padding(
                            padding: const EdgeInsets.only(top: 10, bottom: 2),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.info_outline,
                                  size: 14,
                                  color: c.textTertiary,
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    '会话尚未激活，发送一条消息后可切换',
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: c.textTertiary,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        if (options.isEmpty)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 20),
                            child: Center(
                              child: Text(
                                '暂无可选权限档位',
                                style: TextStyle(color: c.textTertiary),
                              ),
                            ),
                          )
                        else
                          ...options.map((opt) {
                            final isCurrent = current == opt.value;
                            return ListTile(
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 4,
                              ),
                              dense: true,
                              leading: Icon(
                                _optionIcon(opt.value),
                                size: 20,
                                color: isCurrent ? c.success : c.textTertiary,
                              ),
                              title: Text(
                                _permissionZhLabel(opt.value) ?? opt.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 14),
                              ),
                              subtitle: opt.description == null
                                  ? null
                                  : Text(
                                      opt.description!,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: c.textTertiary,
                                      ),
                                    ),
                              trailing: isCurrent
                                  ? Icon(
                                      Icons.check,
                                      size: 18,
                                      color: c.success,
                                    )
                                  : null,
                              enabled: writable && !_switching,
                              onTap: () => _apply(opt),
                            );
                          }),
                        // host 把「多个开关手动组合」归为 custom——不算可选档位,
                        // 只读展示一条不可点条目
                        if (current == 'custom')
                          ListTile(
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 4,
                            ),
                            dense: true,
                            enabled: false,
                            leading: Icon(
                              _optionIcon('custom'),
                              size: 20,
                              color: c.textDisabled,
                            ),
                            title: const Text(
                              '自定义（当前组合）',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 14),
                            ),
                          ),
                      ],
                    ],
                  );
                },
              ),
      ),
    );
  }
}

// ── model picker sheet ────────────────────────────────────────────────────────

Future<void> showModelSheet(BuildContext context, WorkStore work) async {
  dismissKeyboard();
  await work.loadCatalog();
  if (!context.mounted) return;
  await showModalBottomSheet(
    context: context,
    // R6:弹层底色走 ambient Theme 双档。
    isScrollControlled: true,
    // 需求2:搜索框弹键盘时上移避让(viewInsets 随键盘动画推进)
    builder: (context) => AnimatedPadding(
      duration: const Duration(milliseconds: 120),
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: _ModelSheet(work: work),
    ),
  );
}

class _ModelSheet extends StatefulWidget {
  final WorkStore work;
  const _ModelSheet({required this.work});

  @override
  State<_ModelSheet> createState() => _ModelSheetState();
}

class _ModelSheetState extends State<_ModelSheet> {
  bool _switching = false;
  String? _error;
  WorkModelInfo? _effortsFor;
  // 二级页(推理档位)来源 provider id。_effortsFor 只存模型对象——标题/回调若
  // 靠对象身份反查所属组(_effortsGroup),catalog 重灌后对象不在新列表里即变
  // null 崩溃;_pick 进档位页时把 provider 一并存下,onTap 优先用它。
  String? _effortsProvider;
  // 需求2:模型搜索(仅一级页渲染输入框;档位子页不显示)。autofocus 关闭——
  // 弹层动画期间抢焦点会顶起键盘盖住列表。
  final TextEditingController _searchCtl = TextEditingController();
  String _query = '';

  @override
  void initState() {
    super.initState();
    // 会话中途换模型不影响运行中的 turn(下次生效),所以 running 时不禁用入口
    if (widget.work.currentModel.value == null) {
      final def = widget.work.catalog.value?.defaultSelection;
      if (def != null) widget.work.currentModel.value = def;
    }
  }

  @override
  void dispose() {
    _searchCtl.dispose();
    super.dispose();
  }

  Future<void> _pick(String provider, WorkModelInfo m) async {
    if (m.efforts.length > 1) {
      setState(() {
        _effortsFor = m;
        _effortsProvider = provider;
      });
      return;
    }
    await _apply(provider, m, m.defaultEffort);
  }

  Future<void> _apply(String provider, WorkModelInfo m, String? effort) async {
    setState(() {
      _switching = true;
      _error = null;
    });
    final err = await widget.work.selectModel(provider, m.id, effort);
    if (!mounted) return;
    setState(() {
      _switching = false;
      _error = err;
    });
    if (err == null) {
      dismissKeyboard(); // 关闭弹层前清焦点,避免键盘跟着回弹
      Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final catalog = widget.work.catalog.value;
    final current = widget.work.currentModel.value;
    final efforts = _effortsFor;
    return SafeArea(
      child: Container(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.72,
        ),
        padding: const EdgeInsets.all(16),
        child: _switching
            ? const Center(
                child: Padding(
                  padding: EdgeInsets.all(24),
                  child: CircularProgressIndicator(),
                ),
              )
            : ListView(
                shrinkWrap: true,
                children: [
                  Row(
                    children: [
                      if (efforts != null)
                        IconButton(
                          icon: const Icon(Icons.arrow_back),
                          onPressed: () => setState(() {
                            _effortsFor = null;
                            _effortsProvider = null;
                          }),
                        )
                      else
                        Icon(
                          Icons.tune,
                          size: 18,
                          color: PLColors.of(context).textTertiary,
                        ),
                      const SizedBox(width: 6),
                      // 裸 Text 在 Row 里横向无界,超长模型名撑爆整行(RenderFlex
                      // overflow)——Expanded 收进有界约束,两行后省略。
                      Expanded(
                        child: Text(
                          efforts != null ? '${efforts.name} · 推理档位' : '模型',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Text(
                        _error!,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: PLColors.of(context).danger,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  if (catalog == null)
                    Padding(
                      padding: const EdgeInsets.all(20),
                      child: Center(
                        child: Text(
                          '模型目录不可用',
                          style: TextStyle(
                            color: PLColors.of(context).textTertiary,
                          ),
                        ),
                      ),
                    )
                  else if (efforts != null)
                    ...efforts.efforts.map(
                      (e) => ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          e.name ?? e.id,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 14),
                        ),
                        subtitle: e.description == null
                            ? null
                            : Text(
                                e.description!,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: PLColors.of(context).textTertiary,
                                ),
                              ),
                        trailing: e.id == efforts.defaultEffort
                            ? Text(
                                '(默认)',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: PLColors.of(context).textDisabled,
                                ),
                              )
                            : null,
                        // 不用 _effortsGroup!——按对象身份反查在 catalog 重灌后
                        // 变 null 即崩;_pick 时存下的 provider 字符串优先。
                        onTap: () => _apply(
                          _effortsProvider ?? _effortsGroup?.id ?? '',
                          efforts,
                          e.id,
                        ),
                      ),
                    )
                  else ...[
                    // 需求2:搜索框仅一级页渲染,推理档位子页(efforts != null)不显示
                    TextField(
                      controller: _searchCtl,
                      autofocus: false,
                      onChanged: (v) => setState(() => _query = v),
                      textInputAction: TextInputAction.search,
                      onTapOutside: unfocusOnTapOutside,
                      onSubmitted: (_) => dismissKeyboard(),
                      decoration: InputDecoration(
                        isDense: true,
                        hintText: '搜索模型 / 提供商',
                        prefixIcon: Icon(
                          Icons.search,
                          size: 20,
                          color: PLColors.of(context).textTertiary,
                        ),
                        suffixIcon: _query.isEmpty
                            ? null
                            : IconButton(
                                visualDensity: VisualDensity.compact,
                                icon: Icon(
                                  Icons.close,
                                  size: 18,
                                  color: PLColors.of(context).textTertiary,
                                ),
                                onPressed: () {
                                  _searchCtl.clear();
                                  setState(() => _query = '');
                                },
                              ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                    ),
                    // 分组渲染走 catalog.search 纯函数;空结果给兜底文案
                    ...catalog
                        .search(_query)
                        .map(
                          (g) => Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Padding(
                                padding: const EdgeInsets.only(
                                  top: 12,
                                  bottom: 4,
                                ),
                                child: Text(
                                  g.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: PLColors.of(context).textTertiary,
                                  ),
                                ),
                              ),
                              ...g.models.map((m) {
                                final isCurrent =
                                    current?['provider'] == g.id &&
                                    current?['model'] == m.id;
                                return ListTile(
                                  contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 4,
                                  ),
                                  dense: true,
                                  title: Text(
                                    m.name,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 14),
                                  ),
                                  subtitle: m.description == null
                                      ? null
                                      : Text(
                                          m.description!,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: PLColors.of(context)
                                                .textTertiary,
                                          ),
                                        ),
                                  trailing: isCurrent
                                      ? Icon(
                                          Icons.check,
                                          size: 18,
                                          color: PLColors.of(context).success,
                                        )
                                      : null,
                                  onTap: () => _pick(g.id, m),
                                );
                              }),
                            ],
                          ),
                        ),
                    if (catalog.search(_query).isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 20),
                        child: Center(
                          child: Text(
                            '没有匹配的模型',
                            style: TextStyle(
                              color: PLColors.of(context).textTertiary,
                            ),
                          ),
                        ),
                      ),
                  ],
                  if (catalog != null && catalog.failures.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    ...catalog.failures.map(
                      (f) => Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Text(
                          f,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            color: PLColors.of(context).textDisabled,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
      ),
    );
  }

  WorkModelGroup? get _effortsGroup {
    final m = _effortsFor;
    if (m == null) return null;
    for (final g in widget.work.catalog.value?.groups ?? <WorkModelGroup>[]) {
      if (g.models.contains(m)) return g;
    }
    return null;
  }
}

/// 溢出测试用:与 [showModelSheet] 弹层完全相同的 _ModelSheet 构建(测试出口,
/// 同 workMarkdownForTest 先例)。不调 loadCatalog/不走 showModalBottomSheet——
/// 测试直接给 WorkStore.catalog/currentModel 灌值后 pump 本入口。
@visibleForTesting
Widget modelSheetForTest(WorkStore work) => _ModelSheet(work: work);

// ── file browser sheet ────────────────────────────────────────────────────────

Future<void> showFileSheet(
  BuildContext context,
  WorkStore work,
  LensStore store,
) async {
  dismissKeyboard();
  await showModalBottomSheet(
    context: context,
    // R6:弹层底色走 ambient Theme 双档。
    isScrollControlled: true,
    builder: (context) => _FileSheet(work: work, store: store),
  );
}

class _FileSheet extends StatefulWidget {
  final WorkStore work;
  final LensStore store;
  const _FileSheet({required this.work, required this.store});

  @override
  State<_FileSheet> createState() => _FileSheetState();
}

class _FileSheetState extends State<_FileSheet> {
  final List<String> _stack = <String>['.'];
  List<WorkFileEntry>? _entries;
  String? _error;
  bool _loading = true;

  final Map<String, GlobalKey<_DownloadActionButtonState>> _btnKeys = {};

  // 1.2.2 搜索：输入 debounce + 世代号（旧响应不得倒挂进新 query 的结果）。
  // 搜索走 host `file_search`（递归、带忽略表），空 query 恢复目录列表。
  final TextEditingController _searchCtrl = TextEditingController();
  Timer? _searchDebounce;
  String _searchQuery = '';
  List<WorkFileSearchEntry>? _searchResults;
  bool _searching = false;
  bool _searchTruncated = false;
  String? _searchError;
  int _searchGen = 0;

  /// 正在扫描工作目录（批量按钮的不定进度圈）。批次本身的「整体进度圈」
  /// 不放在这里，而是读 [WorkDownloadManager.activeBatchMode]——弹卡关掉
  /// 再打开时按钮仍能接着画进度（State 销毁不丢批次状态）。
  bool _batchScanning = false;

  // 文件查看状态
  String? _viewingName;
  String? _viewingLocalPath;
  bool _viewingAsTxt = false;
  String? _viewingTxt;
  bool _viewingLoading = false;

  // 静默轮询（sync-B）：10s tick 独立刷新目录，永不触碰 _loading/_error。
  Timer? _pollTimer;
  bool _silentPolling = false;

  /// 世代号：_load()（手动刷新/导航）每次执行先 ++，使 in-flight 的静默
  /// 响应作废——防静默响应把旧目录数据倒挂进新状态。
  int _pollGen = 0;

  @override
  void initState() {
    super.initState();
    globalWorkDownloadsVersion.addListener(_onDownloadsChanged);
    // 下载任务活在 WorkDownloadManager 单例里：弹卡只订阅，关闭不取消。
    WorkDownloadManager.instance.version.addListener(_onDownloadsChanged);
    // 目录切换不停 Timer（靠 _silentRefresh 的 cwd 守卫丢错目录响应）；
    // viewer 打开期间继续轮询（viewer 只消费 _viewing* 状态，与 _entries
    // 无渲染冲突）；后台 tick 失败天然静默（listFiles null → 保留旧列表）。
    _pollTimer = Timer.periodic(
      const Duration(seconds: 10),
      (_) => _silentRefresh(),
    );
    _load();
  }

  @override
  void dispose() {
    // bottom sheet 关闭 unmount 是唯一销毁路径。这里只解绑 UI 订阅——
    // 下载任务在 app 级管理器里继续跑，绝不在 dispose 里取消。
    _pollTimer?.cancel();
    _searchDebounce?.cancel();
    _searchCtrl.dispose();
    globalWorkDownloadsVersion.removeListener(_onDownloadsChanged);
    WorkDownloadManager.instance.version.removeListener(_onDownloadsChanged);
    super.dispose();
  }

  void _onDownloadsChanged() {
    if (mounted) setState(() {});
  }

  /// 批量动作占着队列（扫描中或该批任务未跑完）——按钮禁用，避免叠加扫描。
  bool get _batchRunning =>
      _batchScanning || WorkDownloadManager.instance.activeBatchMode != null;

  /// 批量按钮图标：扫描中 → 不定圈；批次下载中 → 整体进度圈；否则原图标。
  Widget _batchButtonIcon() {
    if (_batchScanning) {
      return const SizedBox(
        width: 18,
        height: 18,
        child: CircularProgressIndicator(strokeWidth: 2),
      );
    }
    final mgr = WorkDownloadManager.instance;
    if (mgr.activeBatchMode != null) {
      return SizedBox(
        width: 18,
        height: 18,
        child: CircularProgressIndicator(
          strokeWidth: 2,
          value: mgr.batchProgress,
        ),
      );
    }
    return const Icon(Icons.cloud_download_outlined, size: 18);
  }

  String get _cwd => _stack.last;
  String get _wsName => widget.work.currentWorkspaceName();

  static bool _isImageFile(String name) {
    final ext = name.split('.').last.toLowerCase();
    return {'png', 'jpg', 'jpeg', 'gif', 'webp', 'bmp'}.contains(ext);
  }

  static bool _isTxtFile(String name) {
    final ext = name.split('.').last.toLowerCase();
    return ext == 'txt';
  }

  Future<void> _load() async {
    ++_pollGen; // 手动刷新/导航瞬间作废 in-flight 静默响应（SB-02）
    setState(() {
      _loading = true;
      _error = null;
    });
    final entries = await widget.work.listFiles(_cwd);
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (entries == null) {
        _error = '目录读取失败 (先进入会话以确定工作目录)';
        _entries = null;
      } else {
        _entries = entries;
      }
    });
  }

  /// 静默轮询一次目录（sync-B）。独立于 [_load] 的转圈路径——绝不复用
  /// setState(_loading=true)（V1 P4 确证的耦合点：轮询会闪转圈）。四重守卫：
  /// · _silentPolling 防重入——_request 超时 12s > tick 10s，上一次未返回时
  ///   直接跳过本轮；
  /// · _pollGen 世代守卫——响应回来时 _load 已开新世代（手动刷新/导航），
  ///   本次静默响应作废，防与 _load 响应倒挂；
  /// · _cwd 目录守卫——响应回来时已导航到别的目录，丢弃（目录切换不停
  ///   Timer，靠这里兜住竞态窗口）；
  /// · entries==null 静默失败——断线/未订阅保留旧列表，不清 _error。
  Future<void> _silentRefresh() async {
    if (_searchQuery.isNotEmpty) return; // 搜索态不刷目录：结果视图不消费 _entries
    if (_silentPolling) return;
    _silentPolling = true;
    final gen = _pollGen;
    final cwd = _cwd;
    try {
      final entries = await widget.work.listFiles(cwd);
      if (!mounted) return;
      if (gen != _pollGen) return; // _load 已开新世代：作废
      if (cwd != _cwd) return; // 已导航到别的目录：丢弃
      if (entries != null) {
        setState(() => _entries = entries);
      }
      // entries == null：静默保留旧列表（不碰 _loading/_error）
    } finally {
      _silentPolling = false;
    }
  }

  /// 单个文件下载：只入队，不在弹卡 State 里跑。状态由 app 级
  /// [WorkDownloadManager] 持有——关弹卡不取消，重开继续看进度，同一文件
  /// 不会并发下第二次。
  Future<void> _startDownload(
    String remotePath, {
    int? size,
    int? mtimeMs,
  }) async {
    final mgr = WorkDownloadManager.instance;
    if (mgr.isActive(_wsName, remotePath)) return;
    final ok = await mgr.enqueue(
      work: widget.work,
      store: widget.store,
      workspace: _wsName,
      remotePath: remotePath,
      totalBytes: size,
      remoteMtimeMs: mtimeMs,
    );
    if (!mounted || ok) return;
    final err = mgr.taskFor(_wsName, remotePath)?.error;
    final detail = (err == null || err.isEmpty) ? '' : '：$err';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('文件下载失败$detail，请检查连接'),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  // ── 1.2.2 搜索 ────────────────────────────────────────────────────────────

  void _onSearchChanged(String value) {
    _searchDebounce?.cancel();
    final q = value.trim();
    if (q.isEmpty) {
      ++_searchGen; // 作废在飞搜索
      setState(() {
        _searchQuery = '';
        _searchResults = null;
        _searchTruncated = false;
        _searchError = null;
        _searching = false;
      });
      // 搜索期间静默轮询被跳过；退出搜索立即补一次，别让列表停在旧快照。
      _silentRefresh();
      return;
    }
    setState(() {
      _searchQuery = q;
      _searching = true;
      _searchError = null;
    });
    _searchDebounce = Timer(
      const Duration(milliseconds: 300),
      () => _runSearch(q),
    );
  }

  Future<void> _runSearch(String q) async {
    final gen = ++_searchGen;
    final res = await widget.work.searchFiles(q);
    if (!mounted || gen != _searchGen) return;
    setState(() {
      _searching = false;
      if (res == null) {
        _searchResults = const [];
        _searchTruncated = false;
        _searchError = '搜索失败：连接中断，或电脑端 dsh 尚未重启到最新版本';
      } else {
        _searchResults = res.entries;
        _searchTruncated = res.truncated;
        _searchError = null;
      }
    });
  }

  void _clearSearch() {
    _searchCtrl.clear();
    _onSearchChanged('');
  }

  /// 搜索结果里点文件夹：补全路径栈（'.' → 'a' → 'a/b' …）后退出搜索并加载。
  void _enterSearchDirectory(String path) {
    dismissKeyboard(); // 离开搜索态收键盘,列表换目录时不再挡内容
    final parts = path.split('/').where((p) => p.isNotEmpty).toList();
    if (parts.isEmpty) return;
    final stack = <String>['.'];
    var cur = '';
    for (final p in parts) {
      cur = cur.isEmpty ? p : '$cur/$p';
      stack.add(cur);
    }
    ++_searchGen; // 作废在飞搜索
    _searchDebounce?.cancel();
    _searchCtrl.clear();
    setState(() {
      _stack
        ..clear()
        ..addAll(stack);
      _searchQuery = '';
      _searchResults = null;
      _searchTruncated = false;
      _searchError = null;
      _searching = false;
    });
    _load();
  }

  // ── 1.2.2 一键下载 / 更新（已合并）────────────────────────────────────────

  /// 扫描整棵工作目录，把「未下载 + 已过期」的文件批量入队。
  ///
  /// 全量下载与增量更新已合并成一个动作：全量本来就跳过「已是最新」的文件，
  /// 增量只是它的子集；确认框里分别报出「更新 N 个 / 新增 M 个」让用户看清
  /// 比例。仍是显式用户动作；并发数由下载管理器按网速自适应。
  Future<void> _batchDownload() async {
    if (_batchRunning) return;
    setState(() => _batchScanning = true);
    final res = await widget.work.searchFiles(
      '',
      limit: 2000,
      timeout: const Duration(seconds: 30),
    );
    if (!mounted) return;
    if (res == null) {
      setState(() => _batchScanning = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('无法扫描工作目录：连接中断，或电脑端 dsh 尚未重启到最新版本'),
          duration: Duration(seconds: 3),
        ),
      );
      return;
    }
    final files = <WorkDownloadRequest>[];
    var knownBytes = 0;
    var updateCount = 0;
    for (final e in res.entries) {
      if (e.isDirectory) continue; // 批量只处理文件（空 query 本就不回目录）
      final downloaded = widget.store.isWorkFileDownloaded(_wsName, e.path);
      final stale =
          downloaded &&
          widget.store.isWorkFileStale(
            _wsName,
            e.path,
            e.size,
            remoteMtimeMs: e.mtimeMs,
          );
      if (!downloaded || stale) {
        files.add(
          WorkDownloadRequest(
            remotePath: e.path,
            size: e.size,
            mtimeMs: e.mtimeMs,
          ),
        );
        knownBytes += e.size ?? 0;
        if (stale) updateCount++;
      }
    }
    final total = res.entries.length;
    final truncated = res.truncated;
    setState(() => _batchScanning = false);
    if (files.isEmpty) {
      final suffix = truncated ? '（目录过大，仅扫描到一部分）' : '';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('工作目录文件均已是最新$suffix'),
          duration: const Duration(seconds: 2),
        ),
      );
      return;
    }
    // 入队前先亮清单：文件数 + 更新/新增拆分 + 预计体积 + 跳过数。
    final skipped = total - files.length;
    final newCount = files.length - updateCount;
    final approx = knownBytes > 0 ? _fmtSize(knownBytes) : '大小未知';
    final parts = <String>[
      if (updateCount > 0) '更新 $updateCount 个',
      if (newCount > 0) '新增 $newCount 个',
    ];
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('下载 / 更新文件'),
        content: Text(
          '工作目录共 $total 个文件：\n'
          '将处理 ${files.length} 个（${parts.join('、')}），约 $approx；'
          '跳过 $skipped 个已是最新。'
          '${truncated ? '\n\n目录过大，本次仅扫描到一部分文件。' : ''}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('开始'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final added = WorkDownloadManager.instance.enqueueMany(
      work: widget.work,
      store: widget.store,
      workspace: _wsName,
      files: files,
      batchMode: 'download',
    );
    if (!mounted) return;
    final suffix = truncated ? '（目录过大，仅处理了扫描到的文件）' : '';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('已加入 $added 个文件下载$suffix'),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  Future<void> _openLocalFile(String name, String localPath) async {
    dismissKeyboard(); // 进入文件查看前收键盘(搜索框会被移出树)
    setState(() {
      _viewingName = name;
      _viewingLocalPath = localPath;
      _viewingAsTxt = _isTxtFile(name);
      _viewingTxt = null;
      _viewingLoading = false;
    });
    if (_isTxtFile(name)) {
      _loadTxtContent(localPath);
    }
  }

  Future<void> _loadTxtContent(String localPath) async {
    setState(() => _viewingLoading = true);
    String txt = '';
    try {
      final file = File(localPath);
      final bytes = await file.readAsBytes();
      try {
        txt = utf8.decode(bytes);
      } catch (_) {
        txt = String.fromCharCodes(bytes);
      }
    } catch (e) {
      txt = '读取文件失败: $e';
    }
    if (!mounted) return;
    setState(() {
      _viewingLoading = false;
      _viewingTxt = txt;
    });
  }

  void _closeViewer() {
    setState(() {
      _viewingName = null;
      _viewingLocalPath = null;
      _viewingTxt = null;
      _viewingAsTxt = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.of(context).size.height * 0.76,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 6),
              child: Row(
                children: [
                  Icon(
                    Icons.folder_open,
                    size: 18,
                    color: PLColors.of(context).textTertiary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _viewingName != null
                          ? '查看 · $_viewingName'
                          : (_cwd == '.' ? '工作目录 ($_wsName)' : _cwd),
                      style: const TextStyle(
                        fontSize: 13,
                        fontFamily: 'monospace',
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (_viewingName == null && _stack.length > 1)
                    IconButton(
                      icon: const Icon(Icons.arrow_upward, size: 18),
                      onPressed: () {
                        setState(() => _stack.removeLast());
                        _load();
                      },
                    ),
                  if (_viewingName == null)
                    IconButton(
                      icon: const Icon(Icons.refresh, size: 18),
                      onPressed: _load,
                    ),
                  if (_viewingName == null && _searchQuery.isEmpty) ...[
                    // 1.2.2 批量动作：显式按钮触发（不自动下载）。扫描范围是
                    // 整个工作目录（递归），并发由下载管理器自适应。搜索态不
                    // 显示——避免把「筛选结果」误当成批量范围。
                    // 全量下载与增量更新已合并：全量本身就跳过「已是最新」的
                    // 文件，增量只是它的子集，确认框里会拆分「更新/新增」。
                    IconButton(
                      tooltip: '下载 / 更新全部文件',
                      icon: _batchButtonIcon(),
                      onPressed: _batchRunning ? null : _batchDownload,
                    ),
                  ],
                ],
              ),
            ),
            if (_viewingName == null)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                child: TextField(
                  controller: _searchCtrl,
                  onChanged: _onSearchChanged,
                  textInputAction: TextInputAction.search,
                  onTapOutside: unfocusOnTapOutside,
                  onSubmitted: (_) => dismissKeyboard(),
                  style: const TextStyle(fontSize: 13),
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: '搜索文件或文件夹',
                    hintStyle: TextStyle(
                      fontSize: 13,
                      color: PLColors.of(context).textTertiary,
                    ),
                    prefixIcon: const Icon(Icons.search, size: 18),
                    suffixIcon: _searchQuery.isEmpty
                        ? null
                        : IconButton(
                            icon: const Icon(Icons.clear, size: 16),
                            onPressed: _clearSearch,
                          ),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: BorderSide(
                        color: PLColors.of(context).divider,
                      ),
                    ),
                  ),
                ),
              ),
            const Divider(height: 1),
            Expanded(
              child: _viewingName != null
                  ? _buildFileViewer()
                  : (_searchQuery.isNotEmpty
                        ? _buildSearchResults()
                        : _buildFileList()),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFileList() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null) {
      return Center(
        child: Text(
          _error!,
          style: TextStyle(
            color: PLColors.of(context).textTertiary,
            fontSize: 13,
          ),
        ),
      );
    }
    final entries = _entries ?? [];
    if (entries.isEmpty) {
      return Center(
        child: Text(
          '目录为空',
          style: TextStyle(
            color: PLColors.of(context).textTertiary,
            fontSize: 13,
          ),
        ),
      );
    }
    return ListView.builder(
      itemCount: entries.length,
      itemBuilder: (context, i) {
        final e = entries[i];
        final isDir = e.type == 'directory';
        final remotePath = _cwd == '.' ? e.name : '$_cwd/${e.name}';
        final isDownloaded =
            !isDir && widget.store.isWorkFileDownloaded(_wsName, remotePath);
        // sync-B 过期判定：双侧 size 已知且不等（isStale ⇒ isDownloaded）。
        // 刷新闭环走既有双通道——轮询 setState 回填 _entries（_silentRefresh）
        // 与 addWorkDownload bump globalWorkDownloadsVersion → _onDownloadsChanged
        final isStale =
            isDownloaded &&
            widget.store.isWorkFileStale(
              _wsName,
              remotePath,
              e.size,
              remoteMtimeMs: e.mtimeMs,
            );
        // 下载态来自 app 级管理器：关闭弹卡再打开，进度仍在；同一文件的重入
        // 由 manager 按 (workspace, path) 去重。
        final task = WorkDownloadManager.instance.taskFor(_wsName, remotePath);
        final isDownloading = task?.active == true;
        // 排队 ≠ 在传：并发窗口只有 1-4，批量入队后大部分文件先排队。排队行
        // 显示时钟图标 + 「排队中」，避免不定进度圈被误读成按钮消失/卡死。
        final isQueued = task?.status == WorkDownloadStatus.queued;
        final btnKey = _btnKeys.putIfAbsent(
          remotePath,
          () => GlobalKey<_DownloadActionButtonState>(),
        );

        return Builder(
          builder: (context) {
            final c = PLColors.of(context);
            return ListTile(
              dense: true,
              leading: Icon(
                isDir
                    ? Icons.folder
                    : _isImageFile(e.name)
                    ? Icons.image_outlined
                    : Icons.insert_drive_file_outlined,
                size: 18,
                color: isDir
                    ? c.textTertiary
                    : _isImageFile(e.name)
                    ? c.accent
                    : c.textTertiary,
              ),
              title: Text(
                e.name,
                style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
              ),
              subtitle: e.size != null
                  ? Text(
                      // isStale ⇒ e.size != null 恒成立（isWorkFileStale 双侧已知语义）
                      isStale
                          ? '${_fmtSize(e.size!)} · 已过期'
                          : isQueued
                          ? '${_fmtSize(e.size!)} · 排队中'
                          : _fmtSize(e.size!),
                      style: TextStyle(
                        fontSize: 11,
                        color: isStale ? c.warning : c.textDisabled,
                      ),
                    )
                  : null,
              trailing: isDir
                  ? Icon(Icons.chevron_right, size: 16, color: c.textDisabled)
                  : _DownloadActionButton(
                      key: btnKey,
                      isDownloaded: isDownloaded,
                      isDownloading: isDownloading,
                      isQueued: isQueued,
                      isStale: isStale,
                      progress: isDownloading ? task!.progress : null,
                      onDownload: () => _startDownload(
                        remotePath,
                        size: e.size,
                        mtimeMs: e.mtimeMs,
                      ),
                    ),
              onTap: () {
                if (isDir) {
                  setState(() {
                    _stack.add(_cwd == '.' ? e.name : '$_cwd/${e.name}');
                  });
                  _load();
                } else {
                  if (isDownloaded) {
                    final localPath = widget.store.getDownloadedLocalPath(
                      _wsName,
                      remotePath,
                    );
                    if (localPath != null) {
                      _openLocalFile(e.name, localPath);
                    } else {
                      btnKey.currentState?.flash();
                    }
                  } else {
                    // 未下载点文件: 金光闪两下 (0.4s-0.4s灭-0.4s) 提示用户
                    btnKey.currentState?.flash();
                  }
                }
              },
            );
          },
        );
      },
    );
  }

  /// 搜索结果列表（host `file_search`）：行展示相对路径，下载/打开语义与
  /// 目录列表完全一致（复用同一个按钮与下载管理器）。
  Widget _buildSearchResults() {
    if (_searching) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 12),
            Text(
              '搜索中…',
              style: TextStyle(
                fontSize: 12,
                color: PLColors.of(context).textTertiary,
              ),
            ),
          ],
        ),
      );
    }
    if (_searchError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            _searchError!,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: PLColors.of(context).textTertiary,
              fontSize: 13,
            ),
          ),
        ),
      );
    }
    final rows = _searchResults ?? const <WorkFileSearchEntry>[];
    if (rows.isEmpty) {
      return Center(
        child: Text(
          '没有匹配的文件',
          style: TextStyle(
            color: PLColors.of(context).textTertiary,
            fontSize: 13,
          ),
        ),
      );
    }
    return Column(
      children: [
        if (_searchTruncated)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '结果较多，仅显示前 ${rows.length} 个匹配',
                style: TextStyle(
                  fontSize: 11,
                  color: PLColors.of(context).textTertiary,
                ),
              ),
            ),
          ),
        Expanded(
          child: ListView.builder(
            itemCount: rows.length,
            itemBuilder: (context, i) {
              final e = rows[i];
              if (e.isDirectory) {
                // 文件夹名也能搜到；点行直接下钻（合成完整路径栈，返回上级
                // 仍按层级回退）。
                return Builder(
                  builder: (context) {
                    final c = PLColors.of(context);
                    return ListTile(
                      dense: true,
                      leading: Icon(
                        Icons.folder,
                        size: 18,
                        color: c.textTertiary,
                      ),
                      title: Text(
                        e.name,
                        style: const TextStyle(
                          fontSize: 13,
                          fontFamily: 'monospace',
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        e.path,
                        style: TextStyle(fontSize: 11, color: c.textDisabled),
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: Icon(
                        Icons.chevron_right,
                        size: 16,
                        color: c.textDisabled,
                      ),
                      onTap: () => _enterSearchDirectory(e.path),
                    );
                  },
                );
              }
              final isDownloaded = widget.store.isWorkFileDownloaded(
                _wsName,
                e.path,
              );
              final isStale =
                  isDownloaded &&
                  widget.store.isWorkFileStale(
                    _wsName,
                    e.path,
                    e.size,
                    remoteMtimeMs: e.mtimeMs,
                  );
              final task = WorkDownloadManager.instance.taskFor(
                _wsName,
                e.path,
              );
              final isDownloading = task?.active == true;
              final isQueued = task?.status == WorkDownloadStatus.queued;
              final btnKey = _btnKeys.putIfAbsent(
                e.path,
                () => GlobalKey<_DownloadActionButtonState>(),
              );
              return Builder(
                builder: (context) {
                  final c = PLColors.of(context);
                  return ListTile(
                    dense: true,
                    leading: Icon(
                      _isImageFile(e.name)
                          ? Icons.image_outlined
                          : Icons.insert_drive_file_outlined,
                      size: 18,
                      color: _isImageFile(e.name) ? c.accent : c.textTertiary,
                    ),
                    title: Text(
                      e.name,
                      style: const TextStyle(
                        fontSize: 13,
                        fontFamily: 'monospace',
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      e.path,
                      style: TextStyle(fontSize: 11, color: c.textDisabled),
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: _DownloadActionButton(
                      key: btnKey,
                      isDownloaded: isDownloaded,
                      isDownloading: isDownloading,
                      isQueued: isQueued,
                      isStale: isStale,
                      progress: isDownloading ? task!.progress : null,
                      onDownload: () => _startDownload(
                        e.path,
                        size: e.size,
                        mtimeMs: e.mtimeMs,
                      ),
                    ),
                    onTap: () {
                      if (isDownloaded && !isStale) {
                        final localPath = widget.store.getDownloadedLocalPath(
                          _wsName,
                          e.path,
                        );
                        if (localPath != null) {
                          _openLocalFile(e.name, localPath);
                          return;
                        }
                      }
                      // 未下载 / 已过期：点整行直接入队（搜索场景下比找小按钮顺手）
                      if (!isDownloading) {
                        _startDownload(
                          e.path,
                          size: e.size,
                          mtimeMs: e.mtimeMs,
                        );
                      }
                    },
                  );
                },
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildFileViewer() {
    final name = _viewingName ?? '';
    final localPath = _viewingLocalPath ?? '';
    final isImg = _isImageFile(name);

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              InkWell(
                onTap: _closeViewer,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: 4,
                    horizontal: 2,
                  ),
                  child: Text(
                    '← 返回列表',
                    style: TextStyle(
                      fontSize: 13,
                      color: PLColors.of(context).accent,
                    ),
                  ),
                ),
              ),
              const Spacer(),
              Text(
                _fmtSize(File(localPath).lengthSync()),
                style: TextStyle(
                  fontSize: 11,
                  color: PLColors.of(context).textTertiary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Expanded(
            child: isImg
                ? Center(
                    child: InteractiveViewer(
                      child: Image.file(
                        File(localPath),
                        fit: BoxFit.contain,
                        errorBuilder: (_, __, ___) => Center(
                          child: Text(
                            '图片加载失败',
                            style: TextStyle(
                              color: PLColors.of(context).textTertiary,
                            ),
                          ),
                        ),
                      ),
                    ),
                  )
                : (_viewingAsTxt
                      ? (_viewingLoading
                            ? const Center(child: CircularProgressIndicator())
                            : SingleChildScrollView(
                                child: SelectableText(
                                  _viewingTxt ?? '',
                                  style: const TextStyle(
                                    fontSize: 12,
                                    fontFamily: 'monospace',
                                    height: 1.45,
                                  ),
                                ),
                              ))
                      : Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                name,
                                style: const TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w600,
                                ),
                                textAlign: TextAlign.center,
                              ),
                              const SizedBox(height: 8),
                              Text(
                                '该文件非纯文本/图片格式',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: PLColors.of(context).textTertiary,
                                ),
                              ),
                              const SizedBox(height: 24),
                              // 两个竖排按钮(深蓝/深绿底白字,两档通用现值保留)
                              SizedBox(
                                width: 180,
                                child: ElevatedButton.icon(
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: const Color(0xFF2C4A66),
                                    foregroundColor: Colors.white,
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 12,
                                    ),
                                  ),
                                  icon: const Icon(
                                    Icons.text_snippet_outlined,
                                    size: 18,
                                  ),
                                  label: const Text('以txt打开'),
                                  onPressed: () {
                                    setState(() => _viewingAsTxt = true);
                                    _loadTxtContent(localPath);
                                  },
                                ),
                              ),
                              const SizedBox(height: 12),
                              SizedBox(
                                width: 180,
                                child: ElevatedButton.icon(
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: const Color(0xFF3B5E3F),
                                    foregroundColor: Colors.white,
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 12,
                                    ),
                                  ),
                                  icon: const Icon(Icons.open_in_new, size: 18),
                                  label: const Text('用其他应用打开'),
                                  onPressed: () async {
                                    final err = await openWithChooser(
                                      localPath,
                                    );
                                    if (err != null && mounted) {
                                      ScaffoldMessenger.of(context)
                                          .showSnackBar(
                                            SnackBar(content: Text(err)),
                                          );
                                    }
                                  },
                                ),
                              ),
                            ],
                          ),
                        )),
          ),
        ],
      ),
    );
  }

  String _fmtSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }
}

/// 下载按钮: 支持金光闪烁两次 (0.4s亮 - 0.4s灭 - 0.4s亮)
class _DownloadActionButton extends StatefulWidget {
  final bool isDownloaded;
  final bool isDownloading;

  /// sync-B 已过期（远端 size 与本地记录不一致）——组合关系 isStale ⇒
  /// isDownloaded，渲染优先级 isDownloading > isStale > isDownloaded。
  /// 重下入口只有本按钮（显式动作红线：无任何自动调用路径）。
  final bool isStale;

  /// 下载进度 0..1（来自全局下载管理器）；null = 总大小未知，画不定进度圈。
  final double? progress;

  /// 已入队但还没占到并发窗口。排队没有字节进度，画进度圈会被当成"按钮
  /// 消失/卡死"——这里画时钟图标，和真正在传的进度圈区分开。
  final bool isQueued;
  final VoidCallback onDownload;

  const _DownloadActionButton({
    super.key,
    required this.isDownloaded,
    required this.isDownloading,
    required this.isStale,
    required this.onDownload,
    this.progress,
    this.isQueued = false,
  });

  @override
  State<_DownloadActionButton> createState() => _DownloadActionButtonState();
}

class _DownloadActionButtonState extends State<_DownloadActionButton> {
  bool _flashing = false;

  /// The chained blink timers, kept so dispose can cancel all of them — the
  /// mounted checks alone leak a still-pending timer per unmounted callback.
  final List<Timer> _flashTimers = [];

  void flash() {
    if (_flashing || widget.isDownloaded || widget.isDownloading) return;
    setState(() => _flashing = true);
    _flashTimers.add(
      Timer(const Duration(milliseconds: 400), () {
        if (!mounted) return;
        setState(() => _flashing = false);
        _flashTimers.add(
          Timer(const Duration(milliseconds: 400), () {
            if (!mounted) return;
            setState(() => _flashing = true);
            _flashTimers.add(
              Timer(const Duration(milliseconds: 400), () {
                if (!mounted) return;
                setState(() => _flashing = false);
              }),
            );
          }),
        );
      }),
    );
  }

  @override
  void dispose() {
    for (final t in _flashTimers) {
      t.cancel();
    }
    _flashTimers.clear();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = PLColors.of(context);
    if (widget.isDownloading) {
      if (widget.isQueued) {
        return Padding(
          padding: const EdgeInsets.all(4),
          child: Icon(Icons.schedule, size: 18, color: c.textDisabled),
        );
      }
      // 1.2.2: 有总大小就画确定进度圈（逐文件实时进度），未知则保留转圈。
      return SizedBox(
        width: 22,
        height: 22,
        child: Padding(
          padding: const EdgeInsets.all(2),
          child: CircularProgressIndicator(
            strokeWidth: 2,
            color: c.accent,
            value: widget.progress,
          ),
        ),
      );
    }

    if (widget.isDownloaded) {
      if (widget.isStale) {
        // 已过期（sync-B）：琥珀色刷新按钮，onTap 走既有 onDownload →
        // _startDownload 全流程（isDownloading 转圈 → 完成后旧记录被
        // addWorkDownload 去重覆盖 → 恢复绿勾）
        return Padding(
          padding: const EdgeInsets.all(4),
          child: InkWell(
            onTap: widget.onDownload,
            customBorder: const CircleBorder(),
            child: Icon(Icons.refresh, size: 20, color: c.warning),
          ),
        );
      }
      return Padding(
        padding: const EdgeInsets.all(4),
        child: Icon(Icons.check_circle, size: 20, color: c.success),
      );
    }

    return AnimatedContainer(
      duration: const Duration(milliseconds: 200),
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        // 金光闪烁是瞬态提示动效,两档保留金 0xFFFFD700 现值(闪烁目标是把
        // 视线抓过来,深浅档都成立)。
        color: _flashing
            ? const Color(0xFFFFD700).withValues(alpha: 0.35)
            : Colors.transparent,
        shape: BoxShape.circle,
        boxShadow: _flashing
            ? [
                BoxShadow(
                  color: const Color(0xFFFFD700).withValues(alpha: 0.7),
                  blurRadius: 12,
                  spreadRadius: 3,
                ),
              ]
            : null,
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: widget.onDownload,
        child: Icon(
          Icons.file_download_outlined,
          size: 20,
          color: _flashing ? const Color(0xFFFFD700) : c.textTertiary,
        ),
      ),
    );
  }
}

// ── devices sheet（多设备在线卡片，lane-08 §4.2b/§5）─────────────────────────

Future<void> showDevicesSheet(BuildContext context, WorkStore work) async {
  dismissKeyboard();
  await showModalBottomSheet(
    context: context,
    // R6:弹层底色走 ambient Theme 双档。
    isScrollControlled: true,
    builder: (context) => _DeviceSheet(work: work),
  );
}

/// 谁连着电脑、各自在看哪个会话。三档强调在 App 端按订阅者视角算
/// （WorkStore.deviceTier）：本会话一级绿 / 同项目次级橙 / 其余无强调 /
/// 离线置灰。空态 = 没有其他在线设备：「只有本机在线」。
class _DeviceSheet extends StatelessWidget {
  final WorkStore work;
  const _DeviceSheet({required this.work});

  String _sessionLabel(String? sid) {
    if (sid == null || sid.isEmpty) return '会话列表';
    for (final s in work.sessions.value) {
      if (s.sessionId == sid) {
        return (s.title?.isNotEmpty ?? false) ? s.title! : '(未命名会话)';
      }
    }
    return '会话 ${sid.length > 8 ? sid.substring(0, 8) : sid}';
  }

  Widget _hint(String text) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
    child: Builder(
      builder: (context) => Center(
        child: Text(
          text,
          style: TextStyle(
            fontSize: 13,
            color: PLColors.of(context).textTertiary,
          ),
        ),
      ),
    ),
  );

  Widget _deviceRow(WorkDeviceRow d) {
    final tier = work.deviceTier(d);
    final isSelf = d.deviceId == work.selfDeviceId;
    return Builder(
      builder: (context) {
        final c = PLColors.of(context);
        final (badge, badgeColor) = switch (tier) {
          0 => ('正在本会话', c.success),
          1 => ('同项目', c.warning),
          3 => ('离线', c.textDisabled),
          _ => ('', c.textDisabled),
        };
        final titleColor = tier == 3 ? c.textDisabled : c.textSecondary;
        return ListTile(
          dense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: 16),
          leading: Icon(
            Icons.smartphone,
            size: 20,
            color: tier == 0
                ? c.success
                : tier == 3
                ? c.textDisabled
                : c.textTertiary,
          ),
          title: Row(
            children: [
              Flexible(
                child: Text(
                  isSelf ? '${d.name}（本机）' : d.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 14, color: titleColor),
                ),
              ),
              if (badge.isNotEmpty) ...[
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 1.5,
                  ),
                  decoration: BoxDecoration(
                    color: badgeColor.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    badge,
                    style: TextStyle(fontSize: 10, color: badgeColor),
                  ),
                ),
              ],
            ],
          ),
          subtitle: Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              tier == 3 ? '离线' : '正在看：${_sessionLabel(d.sessionId)}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                color: tier == 3 ? c.textDisabled : c.textTertiary,
              ),
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: ValueListenableBuilder<List<WorkDeviceRow>>(
        valueListenable: work.devices,
        builder: (context, rows, _) {
          final self = work.selfDeviceId;
          final othersOnline = rows
              .where((d) => d.deviceId != self && d.online)
              .length;
          // 分段排序：本会话 → 同项目 → 其他 → 离线（tier 升序）
          final sorted = [...rows]
            ..sort((a, b) => work.deviceTier(a).compareTo(work.deviceTier(b)));
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
                child: Row(
                  children: [
                    Icon(
                      Icons.smartphone,
                      size: 15,
                      color: PLColors.of(context).textTertiary,
                    ),
                    const SizedBox(width: 7),
                    Text(
                      '在线设备 · ${rows.where((d) => d.online).length} 台在线',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: PLColors.of(context).textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              if (work.linkDown.value)
                _hint('连接已断开')
              else if (rows.isEmpty || othersOnline == 0)
                _hint('只有本机在线')
              else
                ...sorted.map(_deviceRow),
              const SizedBox(height: 8),
            ],
          );
        },
      ),
    );
  }
}

/// 回到底部按钮 + 「回答正在生成」的边缘旋转亮弧。
///
/// busy 口径与输入框一致（`agentRunning || streamingText 非空`）：只有布尔
/// 翻转才 setState / 启停动画，50ms 的流式 flush 不会触发任何重建。
class _ScrollToBottomButton extends StatefulWidget {
  const _ScrollToBottomButton({required this.work, required this.onTap});

  final WorkStore work;
  final VoidCallback onTap;

  @override
  State<_ScrollToBottomButton> createState() => _ScrollToBottomButtonState();
}

class _ScrollToBottomButtonState extends State<_ScrollToBottomButton>
    with SingleTickerProviderStateMixin {
  static const double _outer = 52; // 40 按钮 + 每侧 6 的亮弧余量
  static const double _button = 40;

  late final AnimationController _spin = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  );
  late final Listenable _busySource = Listenable.merge([
    widget.work.agentRunning,
    widget.work.streamingText,
  ]);
  bool _busy = false;

  bool _readBusy() =>
      widget.work.agentRunning.value ||
      widget.work.streamingText.value.isNotEmpty;

  @override
  void initState() {
    super.initState();
    _busy = _readBusy();
    _busySource.addListener(_onBusyChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _applyMotion(notify: false);
  }

  void _onBusyChanged() {
    final next = _readBusy();
    if (next == _busy) return; // 50ms 流式噪声：不重建、不重置动画相位
    _busy = next;
    _applyMotion();
  }

  void _applyMotion({bool notify = true}) {
    if (!mounted) return;
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) == true;
    if (_busy && !reduceMotion) {
      if (!_spin.isAnimating) _spin.repeat();
    } else {
      if (_spin.isAnimating) _spin.stop();
      _spin.value = 0;
    }
    if (notify) setState(() {});
  }

  @override
  void dispose() {
    _busySource.removeListener(_onBusyChanged);
    _spin.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = PLColors.of(context);
    return SizedBox(
      width: _outer,
      height: _outer,
      child: Stack(
        alignment: Alignment.center,
        children: [
          Tooltip(
            message: _busy ? '回答生成中，回到底部' : '回到底部',
            child: Material(
              color: c.containerBg,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
                side: BorderSide(color: c.divider),
              ),
              child: InkWell(
                customBorder: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(20),
                ),
                onTap: widget.onTap,
                child: SizedBox(
                  width: _button,
                  height: _button,
                  child: Icon(
                    Icons.arrow_downward,
                    size: 20,
                    color: c.textSecondary,
                  ),
                ),
              ),
            ),
          ),
          // 亮弧绘制在按钮之上，并由画笔裁剪在按钮圆内；IgnorePointer
          // 保证动画层不抢下方回底按钮的点击。
          if (_busy)
            IgnorePointer(
              child: RepaintBoundary(
                child: RotationTransition(
                  turns: _spin,
                  child: CustomPaint(
                    size: const Size.square(_outer),
                    painter: _BottomGlowArcPainter(color: c.accent),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 亮弧：约 99° 的渐隐拖尾 + 柔光，绕按钮边缘匀速旋转。
class _BottomGlowArcPainter extends CustomPainter {
  _BottomGlowArcPainter({required this.color});

  final Color color;

  static const double _sweep = math.pi * 0.55;
  static const double _start = -math.pi / 2; // 12 点方向
  static const double _buttonDiameter = 40;
  static const double _arcStroke = 2.2;

  /// 亮弧必须完整留在 40dp 按钮内：52dp 外框半径为 26，按钮半径为
  /// 20，中心线再内收半个 stroke，圆帽也不会越界。
  static double arcRadius() => _buttonDiameter / 2 - _arcStroke / 2;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = arcRadius();
    final rect = Rect.fromCircle(center: center, radius: radius);
    final shader = SweepGradient(
      startAngle: _start,
      endAngle: _start + _sweep,
      colors: [
        color.withValues(alpha: 0),
        color.withValues(alpha: 0.12),
        color,
      ],
      stops: const [0.0, 0.55, 1.0],
    ).createShader(rect);
    // 用三层半透明宽弧模拟柔光，不用 MaskFilter.blur：Skia 的离屏
    // 模糊可能绕开 canvas clip，在按钮圆外漏出光晕像素。
    for (final glow in const [
      (width: 2.8, opacity: 0.16),
      (width: 2.4, opacity: 0.10),
      (width: 2.0, opacity: 0.05),
    ]) {
      canvas.drawArc(
        rect,
        _start,
        _sweep,
        false,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = glow.width
          ..strokeCap = StrokeCap.round
          ..color = color.withValues(alpha: glow.opacity),
      );
    }
    // 亮弧本体
    canvas.drawArc(
      rect,
      _start,
      _sweep,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.2
        ..strokeCap = StrokeCap.round
        ..shader = shader,
    );
  }

  @override
  bool shouldRepaint(_BottomGlowArcPainter oldDelegate) =>
      oldDelegate.color != color;
}
