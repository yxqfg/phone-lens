import 'package:flutter/material.dart';

/// 主题 token 层（R6 浅色模式 · 组间契约接口，字段名冻结）。
///
/// 20 个语义字段 = 甲/乙组全部消费面（气泡/卡片底、前景文字阶、分隔线、
/// 语义色、代码色）。纪律：
/// - 甲组只 import 消费，禁止改字段名/自建第二套色表；
/// - 乙组只改值不改名；
/// - 新 UI 一律 `PLColors.of(context).xxx`，禁止新增硬编码 Color(0x…)/Colors.*。
///
/// 形态：简单 const token 类 + 双档 const 构造（不用 ThemeExtension——
/// 项目零 ThemeExtension 使用，LensStore 手传惯例已成）。
/// 深色档值为工作区现值（work_screen.dart:419/:1613/:1689/:55/:39 等，
/// 2026-11-22 亲读）；浅色档值为主对话 D7 定标色板（两档对比度已核）。
class PLColors {
  final Color scaffoldBg;
  final Color containerBg;
  final Color bubbleBg;
  final Color userBubbleBg;
  final Color toolCardBg;
  final Color fileCardBg;
  final Color tableHeaderBg;
  final Color textPrimary;
  final Color textSecondary;
  final Color textTertiary;
  final Color textDisabled;
  final Color divider;
  final Color accent;
  final Color success;
  final Color danger;
  final Color warning;
  final Color gold;
  final Color codeText;
  final Color codeBg;
  final Color codeBorder;

  const PLColors.dark()
      : scaffoldBg = const Color(0xFF15181D), // work_screen.dart:419/:1079/:1081
        containerBg = const Color(0xFF1E2228), // 弹层/输入框底 :954/:2560/:3503
        bubbleBg = const Color(0xFF23272E), // 助手气泡/流式行底 :1613/:2043
        userBubbleBg = const Color(0xFF2C4A66), // 用户气泡蓝底 :1308
        toolCardBg = const Color(0xFF1B1F25), // 工具卡/回合折叠条底 :1689/:1817
        fileCardBg = const Color(0xFF20252D), // 编辑文件卡底 :1954
        tableHeaderBg = const Color(0xFF2C313A), // markdown 表头底 :55
        textPrimary = Colors.white, // 正文/标题字 :103/:44
        textSecondary = Colors.white70, // 次级文字
        textTertiary = Colors.white54, // 提示文字/chevron
        textDisabled = Colors.white24, // hint/禁用态 :2558
        divider = Colors.white24, // 分隔线/边框 :47/:80
        accent = const Color(0xFF7FB8E6), // _workAccent :39
        success = const Color(0xFF81C784), // 成功绿 :1684/:1803
        danger = const Color(0xFFE57373), // 错误红 :1684/:1970/:2271
        warning = const Color(0xFFFFB74D), // 警示琥珀 :760/:962
        gold = const Color(0xFFFFD54F), // 确认问题金 :2121
        codeText = const Color(0xFFD4D4D4), // 代码字 :65/:71
        codeBg = const Color(0xFF1E2228), // 代码块/行内码底 :63/:72
        codeBorder = Colors.white12; // 代码块边框 :64/:73

  const PLColors.light()
      : scaffoldBg = const Color(0xFFF5F6F8),
        containerBg = const Color(0xFFFFFFFF),
        bubbleBg = const Color(0xFFFFFFFF),
        userBubbleBg = const Color(0xFFD6E6F5),
        toolCardBg = const Color(0xFFF0F2F5),
        fileCardBg = const Color(0xFFF0F2F5),
        tableHeaderBg = const Color(0xFFE8EBEF),
        textPrimary = const Color(0xFF1A1D21),
        textSecondary = const Color(0xFF4A4F57),
        textTertiary = const Color(0xFF8A9099),
        textDisabled = const Color(0xFFB8BDC4),
        divider = const Color(0xFFDCDFE4),
        accent = const Color(0xFF3B7CB5),
        success = const Color(0xFF2E7D32),
        danger = const Color(0xFFC62828),
        warning = const Color(0xFF9A6A00),
        gold = const Color(0xFF9A7B0A),
        codeText = const Color(0xFF1A1D21),
        codeBg = const Color(0xFFF0F2F5),
        codeBorder = const Color(0xFFDCDFE4);

  /// 按 ambient 主题亮度取档。必须在 MaterialApp 之下的 context 调用。
  static PLColors of(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark
          ? const PLColors.dark()
          : const PLColors.light();
}
