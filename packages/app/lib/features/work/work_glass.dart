import 'package:flutter/material.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

import '../../core/api.dart';
import '../../ui/theme_tokens.dart';

/// 玻璃 tint 的实际透明度。
///
/// 2026-12-12 晚用户改口径：会话页不再强制深色，改为跟随 App 主题。
/// 深色档仍是黑 tint，滑条值直接就是 alpha；亮色档改为白 tint，白色
/// 在浅色壁纸上需要更高不透明度才看得出「玻璃」，所以在滑条值上抬
/// 0.30（0.14 → 0.44），滑条仍可继续调。上限 0.70 保证深色文字可读。
double workGlassSurfaceAlpha(LensStore store, {required bool dark}) {
  final a = store.workGlassTintAlpha;
  if (dark) return a;
  return (a + 0.30).clamp(0.32, 0.70);
}

/// 会话页玻璃的固定 tint lightness：黑色档（略压一点，不纯黑）。
const double workGlassTintBlackLightness = 0.10;

/// 输入区玻璃的统一外观参数（工作页输入卡与设置页预览共用同一份，
/// 避免预览和真实效果不一致）。
///
/// 参数取向对标苹果 iOS 27 的 `UIGlassEffect.Style.clear`：
/// - 玻璃体几乎透明，遮挡只靠一层淡淡 tint（透明度/底色/明暗可调）；
/// - 中间不做磨砂（blur 1.2 只柔化边缘轮廓），背后内容必须可辨；
/// - 边缘保留 rim 高光。
LiquidGlassSettings workGlassSettings(
  LensStore store, {
  required bool dark,
  double blur = 1.2,
}) {
  final double alpha = workGlassSurfaceAlpha(store, dark: dark);
  // 2026-12-12 晚：跟随主题——深色档黑 tint，亮色档白 tint。
  final tint = HSLColor.fromAHSL(
    alpha,
    0,
    0,
    dark ? workGlassTintBlackLightness : 1.0,
  ).toColor();
  return LiquidGlassSettings(
    bodyMode: GlassBodyMode.clear,
    glassColor: tint,
    blur: blur,
    blurWeight: 1.0,
    frost: 0,
    thickness: 14,
    refractiveIndex: 1.26,
    lensModel: GlassLensModel.paraxial,
    saturation: 1.12,
    lightIntensity: 0,
    fresnelStrength: 0,
    chromaticAberration: 0,
    rimLight: 0.7,
    shadowElevation: 0,
  );
}

/// 工作页通用玻璃面（AppBar / 定位条 / 回底按钮 / 底部弹出卡共用）。
///
/// - 开关关闭 → 不透明圆角卡（`bubbleBg` 底 + `divider` 细边框），和
///   [workGlassShell] 的实色回退同一外观；
/// - 开启 → `GlassQuality.minimal`（原生 BackdropFilter + tint，不用
///   premium shader 的 `toImageSync`，魅族 20 上不会采到空纹理）。
///
/// [padding] 加在玻璃内容内侧（玻璃面尺寸 = child + padding），便于给
/// 气泡这类「文字外面留一圈呼吸空间」的场景复用；AppBar/按钮传 null。
///
/// [shape] 覆盖开启态的轮廓（圆形按钮传 `LiquidOval`、底部弹出卡传
/// `LiquidVerticalRoundedSuperellipse`）；不传 = 四角同 [radius] 的超椭圆。
/// 关闭态的实色回退只认 [radius]，所以圆形按钮要把 [radius] 传成边长的一半。
///
/// AppBar 用 `radius: 0`：`_FrostedFallback` 对直角形状不画 rim 高光
/// （否则整条边看起来像一条 Material 分割线）。实色回退用 DecoratedBox，
/// 即便 child 是 `SizedBox.expand()` 也能铺满整条 AppBar。
Widget workGlassSurface({
  required BuildContext context,
  required LensStore store,
  required Widget child,
  double radius = 12,
  EdgeInsets? padding,
  LiquidShape? shape,
  bool liveBlur = true,
}) {
  final c = PLColors.of(context);
  final dark = Theme.of(context).brightness == Brightness.dark;
  final content = padding == null
      ? child
      : Padding(padding: padding, child: child);
  if (!store.workGlassDock) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: c.bubbleBg,
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(
          color: c.divider.withValues(alpha: .45),
          width: .5,
        ),
      ),
      child: content,
    );
  }
  return AdaptiveGlass(
    shape: shape ?? LiquidRoundedSuperellipse(borderRadius: radius),
    // 2026-12-12 晚：liveBlur=false 时把 blur 设 0。包内 minimal 档在
    // `blur > 0` 才建 BackdropFilter，所以这是「假玻璃」——tint + rim
    // 全部保留，只去掉每帧一次整屏读回。用于弹出卡/命令面板等。
    settings: workGlassSettings(
      store,
      dark: dark,
      blur: liveBlur ? 1.2 : 0,
    ),
    quality: GlassQuality.minimal,
    useOwnLayer: true,
    child: content,
  );
}

/// Frosted surface WITHOUT any live backdrop filter or alpha tint.
///
/// Used for everything that scrolls (message bubbles, tool rows, fold groups,
/// settings cards, history sheets) — the content and the wallpaper move
/// relative to each other, so a real [BackdropFilter] would re-sample the
/// whole screen per visible card per frame. 2026-12-12 晚起改为**不透明**
/// 实色卡：半透明 tint 仍要读背景做 alpha 混合，只有不透明底色才是纯
/// 覆盖写。玻璃观感由细边 + 顶部高光维持（见 [workGlassOpaqueSurface]）。
///
/// Fixed chrome that stays put (AppBar, composer, rail, back-to-bottom)
/// keeps using [workGlassSurface] with its live blur. Each such surface is
/// one full-screen backdrop read on Impeller (the rail's three buttons share
/// one read via `GlassBackdropGroup`), so the **count** of glass surfaces —
/// not their area — drives the cost.
Widget workGlassFlatSurface({
  required BuildContext context,
  required LensStore store,
  required Widget child,
  double radius = 12,
  EdgeInsets? padding,
}) {
  final c = PLColors.of(context);
  final content = padding == null
      ? child
      : Padding(padding: padding, child: child);
  if (!store.workGlassDock) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: c.bubbleBg,
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(
          color: c.divider.withValues(alpha: .45),
          width: .5,
        ),
      ),
      child: content,
    );
  }
  return workGlassOpaqueSurface(
    context: context,
    radius: radius,
    child: content,
  );
}

/// 「假透明」卡面：不透明实色 + 细边 + 顶部高光。
///
/// 零 `BackdropFilter`、零 alpha 混合（除细边/顶部高光这两条 <1px 的
/// 线）。2026-12-12 晚用户拍板：半透明 tint 仍要读背景混合，不算「彻底
/// 消除」；气泡/折叠栏/工具行/所有弹出卡/命令面板/会话设置子卡统一改成
/// 这种不透明卡，只有顶栏、输入卡、定位三钮、回底按钮保留真实磨砂。
///
/// 色阶统一：主卡 = [PLColors.bubbleBg]（暗 #23272E / 亮 #FFFFFF）；
/// 嵌套层比主卡深一档（见 [workGlassNestedFill]）。圆角由调用处决定。
Widget workGlassOpaqueSurface({
  required BuildContext context,
  required Widget child,
  double radius = 12,
  BorderRadius? borderRadius,
  EdgeInsets? padding,
}) {
  final c = PLColors.of(context);
  final dark = Theme.of(context).brightness == Brightness.dark;
  final fill = c.bubbleBg;
  // 渐变两端必须都是不透明色：如果顶部用「半透明白」，Color.lerp 会把
  // alpha 从 0.06 插到 1.0，整张卡上半段都变成半透明、透出背景（真机
  // 表现为「卡和背景糊一块」）。这里用「底色向白提亮 6%」得到不透明的
  // 受光色，再过渡回底色。
  final sheen = dark ? Color.lerp(fill, Colors.white, 0.06)! : fill;
  final content = padding == null
      ? child
      : Padding(padding: padding, child: child);
  return DecoratedBox(
    decoration: BoxDecoration(
      color: fill,
      borderRadius: borderRadius ?? BorderRadius.circular(radius),
      border: Border.all(
        color: c.divider.withValues(alpha: dark ? 0.45 : 0.75),
        width: 0.5,
      ),
      gradient: LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [sheen, fill],
        stops: const [0, 0.30],
      ),
    ),
    // 透明 Material 只作为 ListTile/InkWell 的绘制宿主：否则「DecoratedBox
    // 有底色 + 内部 ListTile」会触发 Flutter 的可见性断言（水波纹/背景被
    // 遮住）。它不引入 saveLayer，也不改变卡面颜色。
    child: Material(
      color: Colors.transparent,
      borderRadius: borderRadius ?? BorderRadius.circular(radius),
      clipBehavior: Clip.antiAlias,
      child: content,
    ),
  );
}

/// 玻璃壳：工作页的输入卡和设置页的外观预览都走这里。
///
/// 开关关闭时退回不透明圆角卡；开启时走 `GlassQuality.minimal`
/// （Flutter 原生 BackdropFilter + tint）——魅族 20 上实测 premium 的
/// `toImageSync` 在独立 layer 里采到空纹理，整卡会变成均匀灰板。
Widget workGlassShell({
  required BuildContext context,
  required LensStore store,
  required Widget child,
  double radius = 16,
}) {
  return workGlassSurface(
    context: context,
    store: store,
    child: child,
    radius: radius,
  );
}

/// 会话页的强制深色主题（毛玻璃开启 / 有壁纸时整页使用）。
///
/// 毛玻璃的 tint 固定黑色（[workGlassTintBlackLightness]），所以玻璃上的
/// 文字必须是浅色。与其在每个浮层里单独补主题，不如**在会话页层面统一**：
/// 有壁纸或开了毛玻璃时，整个会话页（含顶栏、时间线、输入栏、所有弹出卡）
/// 一律用这个深色主题——`PLColors.of` 取深色令牌，正文/标题都是浅色，
/// 不会再出现「深色字压在黑色玻璃上」的情况。
///
/// 2026-12-12 用户拍板：「在开启毛玻璃的情况下，直接把会话页的所有文字或者
/// 其内容全部强制指定为深色模式」。此前只在壁纸态强制深色，浅色主题 + 毛玻璃
/// 时弹层标题几乎看不见（真机截图确认）。
///
/// 磨砂卡里面的「第二层」底色（2026-12-12 用户要求「磨砂叠磨砂」）。
///
/// 用在已经铺在 [workGlassSurface] / [showWorkGlassSheet] 之上的子卡片和
/// 输入框上：模型选择的每一行、搜索框之类。返回值给 `Material.color` /
/// `InputDecoration.fillColor`。
///
/// 这里**刻意不再叠一块真实的磨砂玻璃**。每一块带背景模糊的玻璃都要把
/// 它背后已经画好的内容重新读一遍；模型列表有几十行、还在滚动，每行各做
/// 一次会明显拖慢（12-12 用户已经反馈过弹出卡掉帧）。系统级玻璃的嵌套
/// 规则也是这样：叠在玻璃上的控件不再重复模糊，只加一层淡淡着色。
///
/// 所以磨砂开启时返回一层半透明着色。2026-12-12 用户反馈：黑玻璃上叠
/// 白色子卡很违和，深色档改为低透明度黑色——比主卡黑玻璃再深一点，形成
/// 「越叠越深」的层次，同时保持半透明透出壁纸（不回到实心黑块）。浅色档
/// 保持提白（白玻璃上叠白才看得见）。细边和顶部高光由
/// [workGlassNestedSurface] 提供，与这里的底色解耦。磨砂关闭时返回不透明
/// 的 `containerBg`，和改造前的实色卡片一致。
Color workGlassNestedFill(BuildContext context, {required bool glassOn}) {
  final c = PLColors.of(context);
  if (!glassOn) return c.containerBg;
  final dark = Theme.of(context).brightness == Brightness.dark;
  // 2026-12-12 晚：不透明嵌套层，比外层主卡深一档（暗 → containerBg，
  // 亮 → toolCardBg），形成「越叠越分明」的层次，且零 alpha 混合。
  return dark ? c.containerBg : c.toolCardBg;
}

/// [workGlassNestedFill] 的配套边框 + 顶部高光：一条发丝细边勾出子卡轮廓，
/// 顶部一层白色渐变（下沿就是上面的着色强度）模拟玻璃的受光面。
///
/// [radius] 必须与承载它的容器圆角一致。[onTap] 给了就顺带包一层透明
/// Material + InkWell，水波纹画在这层之上；关闭态的观感与原来的实色卡片
/// 相同。
Widget workGlassNestedSurface({
  required BuildContext context,
  required bool glassOn,
  required Widget child,
  double radius = 14,
  EdgeInsets? padding,
  VoidCallback? onTap,
}) {
  final c = PLColors.of(context);
  final body = Padding(
    padding: padding ?? EdgeInsets.zero,
    child: child,
  );
  final shape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(radius));
  if (!glassOn) {
    return Material(
      color: c.containerBg,
      borderRadius: BorderRadius.circular(radius),
      clipBehavior: Clip.antiAlias,
      child: onTap == null
          ? body
          : InkWell(onTap: onTap, child: body),
    );
  }
  // BoxDecoration 里 gradient 会盖住 color,所以底色和高光都并进渐变。
  // 2026-12-12:高光与底色解耦——此前「顶部 = base.a + 0.06」在深色档底色
  // 改成黑色后会变成「顶部更黑」,方向反了。现在顶部固定一道独立白色高光,
  // 往下过渡到纯底色;深色档底色是黑(越叠越深),浅色档是白(越叠越亮),
  // 高光始终是白,符合玻璃受光面的直觉。
  final base = workGlassNestedFill(context, glassOn: true);
  final dark = Theme.of(context).brightness == Brightness.dark;
  // 同主卡：渐变两端必须不透明。半透明白顶部会被 Color.lerp 插成整段
  // 半透明，子卡上半截就会透出背景（「糊一块」）。
  final sheen = dark ? Color.lerp(base, Colors.white, 0.06)! : base;
  return DecoratedBox(
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(radius),
      // 发丝细边勾出子卡轮廓(与流内卡片同一档 0.5 / divider 45%)。
      border: Border.all(
        color: c.divider.withValues(alpha: 0.45),
        width: 0.5,
      ),
      gradient: LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          sheen, // 不透明受光色（底色向白提亮 6%）
          base, // 往下过渡到底色
        ],
        stops: const [0, 0.45],
      ),
    ),
    child: Material(
      color: Colors.transparent,
      shape: shape,
      clipBehavior: Clip.antiAlias,
      child: onTap == null
          ? body
          : InkWell(onTap: onTap, child: body),
    ),
  );
}
