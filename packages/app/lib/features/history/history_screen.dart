import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:gal/gal.dart';

import '../../core/api.dart';
import '../../core/open_with.dart';
import '../../ui/focus.dart';
import '../../ui/theme_tokens.dart';

/// 历史记录页:
/// - 发送历史 (包含留档图片/视频、多选删除、清空全部)
/// - 工作下载 (仅在启用工作(Beta)时出现; 按工作区上下并排分类, 单项删除彻底删除本地文件, 右上角一键清空带5s警告)
class HistoryScreen extends StatefulWidget {
  final LensStore store;
  const HistoryScreen({super.key, required this.store});

  @override
  State<HistoryScreen> createState() => _HistoryScreenState();
}

class _HistoryScreenState extends State<HistoryScreen> {
  int _currentTab = 0; // 0: 发送历史, 1: 工作下载

  // 发送历史多选与清空状态
  final Set<String> _selected = {};
  bool _selecting = false;
  int _clearArm = -1; // 发送历史倒计时; -1 = 未激活

  // 工作下载清空5s警告状态
  int _clearDownloadsArm = -1; // -1 = 未激活, 5..1 = 倒计时警告中, 0 = 可确认清空

  // 工作下载:分组折叠(默认全折叠) + 搜索(文件名/工作区名/文件夹名)
  final Set<String> _expandedWorkspaces = <String>{};
  String? _deletingWorkspace; // 正在删除的折叠组 key（防重复点击 + 局部 loading）
  final TextEditingController _downloadSearchCtrl = TextEditingController();
  String _downloadQuery = '';

  @override
  void initState() {
    super.initState();
    globalWorkDownloadsVersion.addListener(_onVersionChanged);
  }

  @override
  void dispose() {
    globalWorkDownloadsVersion.removeListener(_onVersionChanged);
    _downloadSearchCtrl.dispose();
    super.dispose();
  }

  void _onVersionChanged() {
    if (mounted) setState(() {});
  }

  // ── 发送历史逻辑 ──────────────────────────────────────────────────────────

  Future<void> _deleteSelected() async {
    final count = _selected.length;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('删除所选 $count 条?'),
        content: const Text('所选记录及其留档图片/视频将被删除。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('删除')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await widget.store.removeHistory({..._selected});
    if (mounted) {
      setState(() {
        _selected.clear();
        _selecting = false;
      });
    }
  }

  Future<void> _clearAll() async {
    if (_clearArm != 0) return;
    await widget.store.clearHistory();
    if (mounted) {
      setState(() {
        _selected.clear();
        _selecting = false;
        _clearArm = -1;
      });
    }
  }

  void _startArming() {
    if (_clearArm >= 0) return;
    _clearArm = 3;
    setState(() {});
    Future.doWhile(() async {
      await Future<void>.delayed(const Duration(seconds: 1));
      if (!mounted) return false;
      _clearArm--;
      setState(() {});
      return _clearArm > 0;
    });
    Future<void>.delayed(const Duration(seconds: 8)).then((_) {
      if (mounted && _clearArm == 0) setState(() => _clearArm = -1);
    });
  }

  Future<void> _openViewer(Map<String, dynamic> item) async {
    final path = item['imagePath'] as String?;
    if (path == null) return;
    final file = File(path);
    if (!await file.exists()) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('留档图片文件不存在(可能已被清理)')),
        );
      }
      return;
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        insetPadding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      item['name'] as String? ?? '',
                      style: const TextStyle(fontSize: 13),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(ctx),
                  ),
                ],
              ),
            ),
            Flexible(child: Image.file(file, fit: BoxFit.contain)),
            Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: const Text('关闭'),
                  ),
                  FilledButton.icon(
                    icon: const Icon(Icons.save_alt, size: 18),
                    label: const Text('保存到相册'),
                    onPressed: () async {
                      try {
                        await Gal.putImage(path);
                        if (ctx.mounted) {
                          ScaffoldMessenger.of(ctx).showSnackBar(
                            const SnackBar(content: Text('已保存到相册')),
                          );
                        }
                      } catch (e) {
                        debugPrint('gal save failed: $e');
                        if (ctx.mounted) {
                          ScaffoldMessenger.of(ctx).showSnackBar(
                            const SnackBar(content: Text('保存失败,请重试')),
                          );
                        }
                      }
                    },
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ── 视频留档条目（1.3.7 录像历史）────────────────────────────────────────

  /// 录像时长 mm:ss（历史列表副标题）。
  String _fmtDuration(int ms) {
    final total = ms <= 0 ? 0 : ms ~/ 1000;
    final m = total ~/ 60;
    final s = total % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  /// 点击视频条目：文件存在 → 底部操作表（用其他应用打开 / 保存到相册）；
  /// 无留档路径（发送失败条目）或文件已被清理 → SnackBar 提示。
  Future<void> _openVideo(Map<String, dynamic> item) async {
    final path = item['imagePath'] as String?;
    if (path == null || path.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('录像文件已不存在')),
        );
      }
      return;
    }
    final exists = await File(path).exists();
    if (!mounted) return;
    if (!exists) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('留档视频文件不存在(可能已被清理)')),
      );
      return;
    }
    await _showVideoActions(path, item['name'] as String? ?? '视频');
  }

  Future<void> _showVideoActions(String path, String name) async {
    final c = PLColors.of(context);
    final action = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => SafeArea(
        top: false,
        child: Container(
          decoration: BoxDecoration(
            color: c.containerBg,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
            border: Border(top: BorderSide(color: c.divider)),
          ),
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: c.textDisabled,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Text(
                  name,
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: c.textPrimary),
                ),
              ),
              const SizedBox(height: 6),
              ListTile(
                leading: Icon(Icons.open_in_new, size: 20, color: c.accent),
                title: Text('用其他应用打开', style: TextStyle(fontSize: 14, color: c.textPrimary)),
                onTap: () => Navigator.pop(ctx, 'open'),
              ),
              ListTile(
                leading: Icon(Icons.save_alt, size: 20, color: c.success),
                title: Text('保存到相册', style: TextStyle(fontSize: 14, color: c.textPrimary)),
                onTap: () => Navigator.pop(ctx, 'save'),
              ),
              const SizedBox(height: 4),
              TextButton(
                onPressed: () => Navigator.pop(ctx, 'cancel'),
                child: Text('取消', style: TextStyle(fontSize: 14, color: c.textTertiary)),
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted) return;
    if (action == 'open') {
      final err = await openWithChooser(path);
      if (err != null && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(err)));
      }
    } else if (action == 'save') {
      try {
        await Gal.putVideo(path);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('已保存到相册')),
          );
        }
      } catch (e) {
        debugPrint('gal save video failed: $e');
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('保存失败,请重试')),
          );
        }
      }
    }
  }

  // ── 工作下载逻辑与 5s 警告 ────────────────────────────────────────────────

  void _startArmingDownloads() {
    if (_clearDownloadsArm >= 0) return;
    _clearDownloadsArm = 5; // 5s 警告
    setState(() {});
    Future.doWhile(() async {
      await Future<void>.delayed(const Duration(seconds: 1));
      if (!mounted) return false;
      _clearDownloadsArm--;
      setState(() {});
      return _clearDownloadsArm > 0;
    });
    Future<void>.delayed(const Duration(seconds: 10)).then((_) {
      if (mounted && _clearDownloadsArm == 0) setState(() => _clearDownloadsArm = -1);
    });
  }

  Future<void> _clearAllDownloads() async {
    if (_clearDownloadsArm != 0) return;
    await widget.store.clearWorkDownloads();
    if (mounted) {
      setState(() {
        _clearDownloadsArm = -1;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已清空全部工作下载文件及历史记录')),
      );
    }
  }

  Future<void> _deleteSingleDownload(WorkDownloadItem item) async {
    await widget.store.removeWorkDownload(item.id);
    if (mounted) {
      setState(() {});
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已删除 ${item.fileName}')),
      );
    }
  }

  /// 删除某个工作区折叠组下的全部下载文件（本地文件 + 持久化记录）。
  /// [visibleCount] 是当前搜索命中的条数，仅用于文案；实际删除范围始终是
  /// 该工作区的全部下载（用户要的是「删掉这个工作区」而不是「删掉搜索结果」）。
  Future<void> _deleteWorkspaceDownloads(String key, int visibleCount) async {
    if (_deletingWorkspace != null) return;
    dismissKeyboard(); // 开确认弹窗前先清焦点,关闭后输入法不回弹
    final all = widget.store
        .workDownloads()
        .where((it) => _downloadGroupKey(it) == key)
        .toList(growable: false);
    if (all.isEmpty) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('删除「$key」的下载文件？'),
        content: Text(
          visibleCount == all.length
              ? '将删除该工作区保存在本机的 ${all.length} 个下载文件及记录,电脑端原文件不受影响。'
              : '当前搜索命中 $visibleCount 个；本次会删除该工作区的全部 ${all.length} 个下载文件及记录,电脑端原文件不受影响。',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(ctx).colorScheme.error),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _deletingWorkspace = key);
    try {
      final removed = await widget.store.removeWorkDownloads(all.map((e) => e.id));
      if (!mounted) return;
      setState(() {
        _deletingWorkspace = null;
        _expandedWorkspaces.remove(key); // 组已消失,清掉过期折叠记忆
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已删除「$key」的 $removed 个下载文件')),
      );
    } catch (_) {
      if (!mounted) return;
      setState(() => _deletingWorkspace = null);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('删除失败,请重试')),
      );
    }
  }

  /// 分组 key：工作区显示名；空名归入「默认工作区」。
  static String _downloadGroupKey(WorkDownloadItem it) =>
      it.workspace.isNotEmpty ? it.workspace : '默认工作区';

  static bool _isImageFile(String name) {
    final ext = name.split('.').last.toLowerCase();
    return {'png', 'jpg', 'jpeg', 'gif', 'webp', 'bmp'}.contains(ext);
  }

  static bool _isTxtFile(String name) {
    final ext = name.split('.').last.toLowerCase();
    return ext == 'txt';
  }

  Future<void> _openDownloadedFileViewer(WorkDownloadItem item) async {
    dismissKeyboard(); // 开查看弹窗前先清焦点,关闭后输入法不回弹
    final file = File(item.localPath);
    if (!file.existsSync()) {
      await widget.store.removeWorkDownload(item.id);
      if (mounted) {
        setState(() {});
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('文件在本地已不存在(已被清理)')),
        );
      }
      return;
    }

    final isImg = _isImageFile(item.fileName);
    final isTxt = _isTxtFile(item.fileName);

    if (isImg) {
      await showDialog<void>(
        context: context,
        builder: (ctx) => Dialog(
          insetPadding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(item.fileName, style: const TextStyle(fontSize: 13), overflow: TextOverflow.ellipsis),
                    ),
                    IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(ctx)),
                  ],
                ),
              ),
              Flexible(child: InteractiveViewer(child: Image.file(file, fit: BoxFit.contain))),
              Padding(
                padding: const EdgeInsets.all(12),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
                    FilledButton.icon(
                      icon: const Icon(Icons.save_alt, size: 18),
                      label: const Text('保存到相册'),
                      onPressed: () async {
                        try {
                          await Gal.putImage(item.localPath);
                          if (ctx.mounted) {
                            ScaffoldMessenger.of(ctx).showSnackBar(const SnackBar(content: Text('已保存到相册')));
                          }
                        } catch (e) {
                          if (ctx.mounted) {
                            ScaffoldMessenger.of(ctx).showSnackBar(const SnackBar(content: Text('保存失败,请重试')));
                          }
                        }
                      },
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
      return;
    }

    if (isTxt) {
      String content = '';
      try {
        final bytes = await file.readAsBytes();
        try {
          content = utf8.decode(bytes);
        } catch (_) {
          content = String.fromCharCodes(bytes);
        }
      } catch (e) {
        content = '读取失败: $e';
      }
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => Dialog(
          insetPadding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(item.fileName, style: const TextStyle(fontSize: 13, fontFamily: 'monospace'), overflow: TextOverflow.ellipsis),
                    ),
                    IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(ctx)),
                  ],
                ),
              ),
              const Divider(height: 1),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(12),
                  child: SelectableText(content, style: const TextStyle(fontSize: 12, fontFamily: 'monospace', height: 1.4)),
                ),
              ),
            ],
          ),
        ),
      );
      return;
    }

    // 其他格式文件: 弹出包含“以txt打开”和“用其他应用打开”的双按钮弹窗
    bool openAsTxt = false;
    String txtContent = '';

    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          return Dialog(
            insetPadding: const EdgeInsets.all(16),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: openAsTxt
                  ? Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Expanded(child: Text(item.fileName, style: const TextStyle(fontSize: 13, fontFamily: 'monospace'), overflow: TextOverflow.ellipsis)),
                            IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(ctx)),
                          ],
                        ),
                        const Divider(height: 1),
                        Flexible(
                          child: SingleChildScrollView(
                            padding: const EdgeInsets.all(12),
                            child: SelectableText(txtContent, style: const TextStyle(fontSize: 12, fontFamily: 'monospace', height: 1.4)),
                          ),
                        ),
                      ],
                    )
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(item.fileName, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600), textAlign: TextAlign.center),
                        const SizedBox(height: 8),
                        Builder(builder: (ctx) => Text('该文件非纯文本/图片格式', style: TextStyle(fontSize: 12, color: PLColors.of(ctx).textTertiary))),
                        const SizedBox(height: 24),
                        SizedBox(
                          width: 180,
                          child: ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF2C4A66),
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(vertical: 12),
                            ),
                            icon: const Icon(Icons.text_snippet_outlined, size: 18),
                            label: const Text('以txt打开'),
                            onPressed: () async {
                              try {
                                final bytes = await file.readAsBytes();
                                try {
                                  txtContent = utf8.decode(bytes);
                                } catch (_) {
                                  txtContent = String.fromCharCodes(bytes);
                                }
                              } catch (e) {
                                txtContent = '读取失败: $e';
                              }
                              setDialogState(() => openAsTxt = true);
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
                              padding: const EdgeInsets.symmetric(vertical: 12),
                            ),
                            icon: const Icon(Icons.open_in_new, size: 18),
                            label: const Text('用其他应用打开'),
                            onPressed: () async {
                              Navigator.pop(ctx);
                              final err = await openWithChooser(item.localPath);
                              if (err != null && mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(err)));
                              }
                            },
                          ),
                        ),
                        const SizedBox(height: 8),
                      ],
                    ),
            ),
          );
        },
      ),
    );
  }

  // ── 界面构建 ──────────────────────────────────────────────────────────────

  Widget _buildTitle() {
    if (!widget.store.workBetaEnabled) {
      return const Text('发送历史');
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () {
            dismissKeyboard();
            setState(() {
              _currentTab = 0;
              _selected.clear();
              _selecting = false;
            });
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
            child: Text(
              '发送历史',
              style: TextStyle(
                fontSize: 16,
                fontWeight: _currentTab == 0 ? FontWeight.bold : FontWeight.normal,
                color: _currentTab == 0 ? PLColors.of(context).textPrimary : PLColors.of(context).textTertiary,
              ),
            ),
          ),
        ),
        const SizedBox(width: 4),
        Text('|', style: TextStyle(color: PLColors.of(context).textDisabled, fontSize: 13)),
        const SizedBox(width: 4),
        InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () {
            dismissKeyboard();
            setState(() {
              _currentTab = 1;
              _selected.clear();
              _selecting = false;
            });
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
            child: Text(
              '工作下载',
              style: TextStyle(
                fontSize: 16,
                fontWeight: _currentTab == 1 ? FontWeight.bold : FontWeight.normal,
                color: _currentTab == 1 ? PLColors.of(context).textPrimary : PLColors.of(context).textTertiary,
              ),
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    // 若工作(Beta)在设置中关闭,强制回到发送历史
    if (!widget.store.workBetaEnabled && _currentTab != 0) {
      _currentTab = 0;
    }

    if (_currentTab == 1) {
      return _buildWorkDownloadsScaffold();
    }
    return _buildSendHistoryScaffold();
  }

  Widget _buildSendHistoryScaffold() {
    final items = widget.store.history;
    return Scaffold(
      appBar: _selecting
          ? AppBar(
              leading: IconButton(
                icon: const Icon(Icons.close),
                onPressed: () => setState(() {
                  _selected.clear();
                  _selecting = false;
                }),
              ),
              title: Text('已选 ${_selected.length} 项'),
              actions: [
                TextButton(
                  onPressed: _selected.isEmpty ? null : () => _deleteSelected(),
                  child: const Text('删除所选'),
                ),
              ],
            )
          : AppBar(
              title: _buildTitle(),
              actions: [
                if (items.isNotEmpty)
                  TextButton.icon(
                    onPressed: _clearArm == 0 ? _clearAll : _startArming,
                    icon: Icon(
                      Icons.delete_forever,
                      color: _clearArm == 0 ? Theme.of(context).colorScheme.error : null,
                    ),
                    label: Text(
                      _clearArm > 0 ? '清空($_clearArm)' : _clearArm == 0 ? '确认清空' : '清空全部',
                      style: TextStyle(
                        color: _clearArm == 0 ? Theme.of(context).colorScheme.error : null,
                      ),
                    ),
                  ),
              ],
            ),
      body: items.isEmpty
          ? Center(
              child: Text(
                widget.store.historyMode == LensStore.historyNoTrace
                    ? '已开启「不留任何痕迹」,发送不会留记录\n(可在 设置 → 发送历史 中更改)'
                    : '还没有发送记录',
                textAlign: TextAlign.center,
                style: TextStyle(color: PLColors.of(context).textTertiary),
              ),
            )
          : ListView.builder(
              itemCount: items.length,
              itemBuilder: (context, i) {
                final it = items[i];
                final ok = it['ok'] == true;
                // receiver v0.3.7 reports WHERE the photo went; the legacy
                // injected/已注入 branch (delivered.sessionId) is dead because
                // delivery is staged pre-send and never reported per session
                final savedToFolder = it['reason'] == 'saved-to-folder';
                final stagedAndSaved = it['reason'] == 'saved-and-staged';
                // 双勾选新增的两种回执:两项都未勾选 / 只存文件夹但落盘失败
                final receivedOnly = it['reason'] == 'received-only';
                final folderFailed = it['reason'] == 'folder-failed-staged';
                final hasImage = (it['imagePath'] as String?) != null;
                // 1.3.7：视频条目 kind == 'video'（旧记录无 kind 字段 → 按图片处理）
                final isVideo = it['kind'] == 'video';
                final key = LensStore.historyKey(it);
                // 注意: at 字段是 ISO 8601 字符串(历史遗留格式), 必须用 tryParse;
                // 用毫秒戳强转 int 会在 build 时抛 TypeError 导致整页灰屏
                final at = DateTime.tryParse(it['at'] as String? ?? '');
                final bytes = (it['bytes'] as num?) ?? 0;
                final kb = bytes / 1024;
                final durationMs = (it['durationMs'] as num?)?.toInt() ?? 0;
                final sizeText = isVideo
                    ? '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB'
                    : '${kb.toStringAsFixed(0)} KB';
                final pl = PLColors.of(context);
                final String statusText;
                final Color statusColor;
                if (!ok) {
                  statusText = '失败';
                  statusColor = pl.danger;
                } else if (savedToFolder) {
                  statusText = '已存文件夹';
                  statusColor = pl.accent;
                } else if (stagedAndSaved) {
                  statusText = '已发送+存档';
                  statusColor = pl.success;
                } else if (receivedOnly) {
                  statusText = '仅接收';
                  statusColor = pl.textTertiary;
                } else if (folderFailed) {
                  statusText = '已发送·存档失败';
                  statusColor = pl.warning;
                } else {
                  statusText = '已发送';
                  statusColor = pl.success;
                }
                return ListTile(
                  onLongPress: () => setState(() {
                    _selecting = true;
                    _selected.add(key);
                  }),
                  leading: _selecting
                      ? Checkbox(
                          value: _selected.contains(key),
                          onChanged: (v) => setState(() {
                            if (v == true) {
                              _selected.add(key);
                            } else {
                              _selected.remove(key);
                            }
                          }),
                        )
                      : Icon(
                          isVideo
                              ? Icons.videocam_outlined
                              : hasImage
                                  ? Icons.image_outlined
                                  : (ok ? Icons.check_circle : Icons.error_outline),
                          color: hasImage ? PLColors.of(context).accent : (ok ? PLColors.of(context).success : PLColors.of(context).danger),
                        ),
                  title: Text(it['name'] as String? ?? '(未命名)'),
                  subtitle: Text(
                    [
                      at != null
                          ? '${at.month}/${at.day} ${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}'
                          : '',
                      // 视频追加时长 mm:ss，大小改用 MB；图片保持原 KB 文案
                      if (isVideo) _fmtDuration(durationMs),
                      sizeText,
                      it['server'] as String? ?? '',
                      if (it['captureId'] != null) '远程快门',
                      if (!ok) it['reason'] as String? ?? '发送失败',
                    ].where((s) => s.toString().isNotEmpty).join(' · '),
                  ),
                  trailing: _selecting
                      ? null
                      : Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              statusText,
                              style: TextStyle(color: statusColor, fontSize: 12),
                            ),
                            IconButton(
                              icon: const Icon(Icons.delete_outline, size: 20),
                              tooltip: '删除此条',
                              onPressed: () => widget.store.removeHistory({key}).then((_) {
                                if (mounted) setState(() {});
                              }),
                            ),
                          ],
                        ),
                  onTap: _selecting
                      ? null
                      : isVideo
                          ? () => _openVideo(it)
                          : (hasImage ? () => _openViewer(it) : null),
                );
              },
            ),
    );
  }

  void _onDownloadSearchChanged(String v) {
    setState(() => _downloadQuery = v.trim());
  }

  void _clearDownloadSearch() {
    _downloadSearchCtrl.clear();
    setState(() => _downloadQuery = '');
  }

  void _toggleWorkspace(String key) {
    setState(() {
      if (!_expandedWorkspaces.add(key)) _expandedWorkspaces.remove(key);
    });
  }

  /// 文件名 / 工作区名 / 文件夹名(remotePath 的目录部分) / 完整相对路径,
  /// 多关键词按空白拆分、AND、大小写不敏感。
  List<WorkDownloadItem> _filterDownloads(List<WorkDownloadItem> items) {
    final terms = _downloadQuery
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((t) => t.isNotEmpty)
        .toList();
    if (terms.isEmpty) return items;
    bool hit(String haystack) => terms.every((t) => haystack.contains(t));
    return items.where((it) {
      final remote = it.remotePath.replaceAll('\\', '/');
      final folder = remote.contains('/') ? remote.substring(0, remote.lastIndexOf('/')) : '';
      return hit(it.fileName.toLowerCase()) ||
          hit(it.workspace.toLowerCase()) ||
          hit(folder.toLowerCase()) ||
          hit(remote.toLowerCase());
    }).toList();
  }

  Widget _buildWorkDownloadsScaffold() {
    final downloads = widget.store.workDownloads();
    final searching = _downloadQuery.isNotEmpty;

    // 各组总数:搜索态组头显示「命中 / 总数」
    final totalByGroup = <String, int>{};
    for (final it in downloads) {
      final key = _downloadGroupKey(it);
      totalByGroup[key] = (totalByGroup[key] ?? 0) + 1;
    }

    // 先过滤再分组,组内/组间顺序沿用 workDownloads() 的「最新在前」
    final filtered = _filterDownloads(downloads);
    final groups = <String, List<WorkDownloadItem>>{};
    for (final it in filtered) {
      final key = _downloadGroupKey(it);
      groups.putIfAbsent(key, () => []).add(it);
    }

    return Scaffold(
      appBar: AppBar(
        title: _buildTitle(),
        actions: [
          if (downloads.isNotEmpty)
            TextButton.icon(
              onPressed: _clearDownloadsArm == 0 ? _clearAllDownloads : _startArmingDownloads,
              icon: Icon(
                Icons.delete_forever,
                color: _clearDownloadsArm == 0 ? Theme.of(context).colorScheme.error : null,
              ),
              label: Text(
                _clearDownloadsArm > 0
                    ? '清空($_clearDownloadsArm)'
                    : _clearDownloadsArm == 0
                        ? '确认清空'
                        : '清空全部',
                style: TextStyle(
                  color: _clearDownloadsArm >= 0 ? Theme.of(context).colorScheme.error : null,
                  fontWeight: _clearDownloadsArm == 0 ? FontWeight.bold : FontWeight.normal,
                ),
              ),
            ),
        ],
      ),
      body: downloads.isEmpty
          ? Center(
              child: Text(
                '暂无工作下载文件\n(在工作会话中点击文件下载后将在此留存)',
                textAlign: TextAlign.center,
                style: TextStyle(color: PLColors.of(context).textTertiary, height: 1.5),
              ),
            )
          : Column(
              children: [
                _buildDownloadSearchBar(),
                Expanded(
                  child: filtered.isEmpty
                      ? _buildDownloadNoMatch()
                      : ListView(
                          padding: const EdgeInsets.only(bottom: 24),
                          children: [
                            for (final entry in groups.entries) ...[
                              _buildDownloadGroupHeader(
                                entry.key,
                                entry.value.length,
                                totalByGroup[entry.key] ?? entry.value.length,
                                expanded: searching || _expandedWorkspaces.contains(entry.key),
                                searching: searching,
                                deleting: _deletingWorkspace == entry.key,
                                onDelete: () => _deleteWorkspaceDownloads(entry.key, entry.value.length),
                              ),
                              // 默认全部折叠;搜索时穿透折叠自动展开
                              if (searching || _expandedWorkspaces.contains(entry.key))
                                for (final item in entry.value) _buildDownloadTile(item),
                            ],
                          ],
                        ),
                ),
              ],
            ),
    );
  }

  Widget _buildDownloadSearchBar() {
    final c = PLColors.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
      child: TextField(
        controller: _downloadSearchCtrl,
        onChanged: _onDownloadSearchChanged,
        textInputAction: TextInputAction.search,
        // 点页面其它地方/按搜索键立即收键盘,避免焦点残留:之后点折叠头、
        // 删除按钮或关闭弹窗时输入法又自己弹出来。
        onTapOutside: unfocusOnTapOutside,
        onSubmitted: (_) => dismissKeyboard(),
        style: const TextStyle(fontSize: 13),
        decoration: InputDecoration(
          hintText: '搜索文件名 / 工作区 / 文件夹',
          hintStyle: TextStyle(fontSize: 13, color: c.textTertiary),
          prefixIcon: Icon(Icons.search, size: 19, color: c.textTertiary),
          suffixIcon: _downloadQuery.isEmpty
              ? null
              : IconButton(
                  tooltip: '清除搜索',
                  icon: Icon(Icons.close, size: 18, color: c.textTertiary),
                  onPressed: _clearDownloadSearch,
                ),
          isDense: true,
          filled: true,
          fillColor: c.containerBg,
          contentPadding: const EdgeInsets.symmetric(vertical: 10),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(color: c.divider),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(color: c.divider),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(color: c.accent),
          ),
        ),
      ),
    );
  }

  Widget _buildDownloadGroupHeader(
    String key,
    int count,
    int total, {
    required bool expanded,
    required bool searching,
    required bool deleting,
    required VoidCallback onDelete,
  }) {
    final c = PLColors.of(context);
    return InkWell(
      onTap: () => _toggleWorkspace(key),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 10, 16, 6),
        child: Row(
          children: [
            AnimatedRotation(
              turns: expanded ? 0.5 : 0,
              duration: const Duration(milliseconds: 150),
              child: Icon(Icons.keyboard_arrow_down, size: 20, color: c.textTertiary),
            ),
            const SizedBox(width: 2),
            Icon(Icons.folder_outlined, size: 14, color: c.textTertiary),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                key,
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: c.textTertiary),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            Text(
              searching ? '$count / $total' : '$count',
              style: TextStyle(fontSize: 11, color: c.textDisabled),
            ),
            const SizedBox(width: 2),
            // 单独删除该工作区下的全部下载(组头次要操作,不抢展开点击)。
            SizedBox(
              width: 30,
              height: 30,
              child: deleting
                  ? const Padding(
                      padding: EdgeInsets.all(7),
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : IconButton(
                      tooltip: '删除该工作区的全部下载',
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      splashRadius: 16,
                      constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                      icon: Icon(Icons.delete_sweep_outlined, size: 17, color: c.textDisabled),
                      onPressed: onDelete,
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDownloadTile(WorkDownloadItem item) {
    final c = PLColors.of(context);
    final isImage = _isImageFile(item.fileName);
    return ListTile(
      dense: true,
      leading: Icon(
        isImage ? Icons.image_outlined : Icons.insert_drive_file_outlined,
        size: 20,
        color: isImage ? c.accent : c.textTertiary,
      ),
      title: Text(item.fileName, style: const TextStyle(fontSize: 13, fontFamily: 'monospace')),
      subtitle: Text(
        '${_fmtSize(item.size)} · ${_fmtTime(item.downloadedAt)}',
        style: TextStyle(fontSize: 11, color: c.textDisabled),
      ),
      trailing: IconButton(
        icon: const Icon(Icons.delete_outline, size: 18),
        color: c.textTertiary,
        onPressed: () => _deleteSingleDownload(item),
      ),
      onTap: () => _openDownloadedFileViewer(item),
    );
  }

  Widget _buildDownloadNoMatch() {
    final c = PLColors.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.search_off, size: 38, color: c.textDisabled),
            const SizedBox(height: 10),
            Text('没有匹配的下载文件', style: TextStyle(fontSize: 14, color: c.textSecondary)),
            const SizedBox(height: 4),
            Text('试试文件名、文件夹名或工作区名', style: TextStyle(fontSize: 12, color: c.textTertiary)),
            const SizedBox(height: 12),
            TextButton(onPressed: _clearDownloadSearch, child: const Text('清空搜索')),
          ],
        ),
      ),
    );
  }

  String _fmtSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }

  String _fmtTime(int millis) {
    final when = DateTime.fromMillisecondsSinceEpoch(millis);
    return '${when.month}/${when.day} ${when.hour.toString().padLeft(2, '0')}:${when.minute.toString().padLeft(2, '0')}';
  }
}
