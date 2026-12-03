import 'package:flutter/material.dart';

/// 1.2.3: dsh 原生 Agent 预设（模式）在手机端的展示表。
///
/// 内置预设的稳定 id 由 dsh 决定（standard / ptc / minimal / cordis）；
/// dsh 的 roster 对内置项不下发 name/description（只有自定义预设才有），
/// 所以显示名与说明必须由客户端按 id 本地映射。文案与桌面模式菜单一致，
/// 仅「PTC模式」按 PhoneLens 文案去掉中间空格。
class WorkPresetMode {
  const WorkPresetMode({
    required this.id,
    required this.name,
    required this.description,
    required this.icon,
  });

  /// dsh `agentPreset` id — rides session_create / session_preset verbatim.
  final String id;

  /// 中文显示名（会话设置标题括号内也用它）。
  final String name;

  /// 一句话说明，与桌面模式菜单同义。
  final String description;

  final IconData icon;
}

const List<WorkPresetMode> workPresetModes = [
  WorkPresetMode(
    id: 'standard',
    name: '标准模式',
    description: '处理代码、文件和资料，适合大多数任务。Agent 会按需使用检索、编辑和终端等工具。',
    icon: Icons.smart_toy_outlined,
  ),
  WorkPresetMode(
    id: 'ptc',
    name: 'PTC模式',
    description: '包含标准模式的所有能力，更适合批量调用工具，并对结果进行筛选、整理、去重、统计或汇总的任务。',
    icon: Icons.account_tree_outlined,
  ),
  WorkPresetMode(
    id: 'minimal',
    name: '极简模式',
    description: 'Agent 使用终端和图片读取工具，并支持上下文压缩，适合测试和对比其基础表现。',
    icon: Icons.compress_outlined,
  ),
  WorkPresetMode(
    id: 'cordis',
    name: '创造模式',
    description: '用对话定制 DSH：让 Agent 编写插件，添加新功能或界面；也能组合工具和提示词，创建自己的模式。',
    icon: Icons.extension_outlined,
  ),
];

/// id → 模式定义；null/未知 id 返回 null（自定义预设按 id 原样显示）。
WorkPresetMode? workPresetById(String? id) {
  if (id == null || id.isEmpty) return null;
  for (final m in workPresetModes) {
    if (m.id == id) return m;
  }
  return null;
}

/// id → 中文显示名。未知 id 原样返回，null/空串返回 null（标题不带括号）。
String? workPresetName(String? id) {
  if (id == null || id.isEmpty) return null;
  return workPresetById(id)?.name ?? id;
}
