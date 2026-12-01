import 'dart:async';

import 'package:flutter/foundation.dart';

import '../features/work/work_store.dart';
import 'api.dart' show LensStore;

/// 1.2.2 工作目录下载任务状态。任务活在 app 级单例里，不属于任何弹卡/
/// 页面 State —— 关掉文件弹卡、切 tab、离开会话都不会打断下载；UI 只是
/// 从 [WorkDownloadManager] 订阅当前任务快照。
enum WorkDownloadStatus { queued, running, done, failed }

/// 一次工作目录文件下载。同一 (workspace, remotePath) 在任一时刻最多一个
/// 活动任务——[WorkDownloadManager.enqueue] 用 key 去重，避免旧实现里
/// 「关弹卡重开再点一次」造成两个循环写同一目标。
class WorkDownloadTask {
  WorkDownloadTask({
    required this.workspace,
    required this.remotePath,
    this.totalBytes = 0,
    this.remoteMtimeMs,
  });

  final String workspace;
  final String remotePath;
  final int? remoteMtimeMs;

  String get key => '$workspace\u0000$remotePath';
  String get fileName => remotePath.split('/').last;

  /// 远端总大小（host file_read 的 totalSize）；0 = 未知（首帧前）。
  int totalBytes;

  /// 已写入字节数（含正在写的那一块）。
  int receivedBytes = 0;

  WorkDownloadStatus status = WorkDownloadStatus.queued;
  String? error;

  /// 0..1；总大小未知时 null → UI 退化为不定进度圈。
  double? get progress => totalBytes > 0 ? (receivedBytes / totalBytes).clamp(0.0, 1.0) : null;

  bool get active => status == WorkDownloadStatus.queued || status == WorkDownloadStatus.running;
}

/// 批量入队的一项（来自 file_list / file_search 的一行）。
class WorkDownloadRequest {
  const WorkDownloadRequest({required this.remotePath, this.size, this.mtimeMs});
  final String remotePath;
  final int? size;
  final int? mtimeMs;
}

class _Job {
  _Job(this.task, this.completer);
  final WorkDownloadTask task;
  final Completer<bool> completer;
}

/// App 级下载队列（仿 [UploadQueue] 的单例 + ValueNotifier 形态，项目没有
/// Provider/Riverpod）。
///
/// 并发：所有字节共用一条 /ws/work socket，多任务并行只是把分块请求重叠
/// 起来掩盖往返延迟。窗口从 2 起步，按 1s 窗口吞吐动态 1..4 调节：网速好
/// 时加一路，明显低于 300KB/s 时退一路——「不要堆一块下载」。
class WorkDownloadManager {
  WorkDownloadManager._();
  static final WorkDownloadManager instance = WorkDownloadManager._();

  /// 任务集合/进度变化信号（进度按 120ms 节流，完成/入队立即 bump）。
  final ValueNotifier<int> version = ValueNotifier<int>(0);

  final List<WorkDownloadTask> _tasks = <WorkDownloadTask>[];
  final Map<String, _Job> _jobs = <String, _Job>{};

  /// 当前批量批次（全量下载/更新合并后固定 `'download'`）；null = 没有批次
  /// 在跑。放在单例里而不是弹卡 State：关掉弹卡再打开，按钮的整体进度圈要
  /// 接着画，不能因为 State 销毁就「看起来下载停了」。
  String? activeBatchMode;
  final Set<String> _batchKeys = <String>{};

  WorkStore? _work;
  LensStore? _store;

  int _running = 0;
  int _parallel = 2;
  static const int _minParallel = 1;
  static const int _maxParallel = 4;

  // 全局吞吐采样：1s 窗口 + EWMA，供并发窗口调节。
  int _windowBytes = 0;
  DateTime _windowStart = DateTime.now();
  double? _speedBps;
  DateTime _lastTune = DateTime.now();

  DateTime _lastNotify = DateTime.now();
  Timer? _notifyTimer;
  bool _pumping = false;

  List<WorkDownloadTask> get tasks => List<WorkDownloadTask>.unmodifiable(_tasks);

  /// 正在下载或排队的任务数 —— 右上角文件图标的角标用它。
  int get activeCount => _tasks.where((t) => t.active).length;

  /// 当前队列的整体进度 0..1（只统计总大小已知的活动任务）。批量下载按钮
  /// 用它画确定进度圈；没有可计算的字节时返回 null（画不定圈）。
  double? get overallProgress {
    var received = 0;
    var total = 0;
    for (final t in _tasks) {
      if (!t.active || t.totalBytes <= 0) continue;
      received += t.receivedBytes;
      total += t.totalBytes;
    }
    if (total <= 0) return null;
    return (received / total).clamp(0.0, 1.0);
  }

  WorkDownloadTask? taskFor(String workspace, String remotePath) {
    for (final t in _tasks) {
      if (t.workspace == workspace && t.remotePath == remotePath) return t;
    }
    return null;
  }

  WorkDownloadTask? _taskByKey(String key) {
    for (final t in _tasks) {
      if (t.key == key) return t;
    }
    return null;
  }

  /// 本批次整体进度 0..1（含已完成任务，所以会走到 100% 再消失）。批次中
  /// 有未知大小的任务时只统计已知部分；全未知返回 null（画不定圈）。
  double? get batchProgress {
    if (activeBatchMode == null) return null;
    var received = 0;
    var total = 0;
    for (final key in _batchKeys) {
      final t = _taskByKey(key);
      if (t == null || t.totalBytes <= 0) continue;
      received += t.receivedBytes;
      total += t.totalBytes;
    }
    if (total <= 0) return null;
    return (received / total).clamp(0.0, 1.0);
  }

  /// 批次里只要还有一个任务在飞就不结束；全部落定（成功或失败）后清空，
  /// 按钮从「整体进度圈」恢复成图标。
  void _maybeFinishBatch() {
    if (activeBatchMode == null) return;
    final anyActive = _batchKeys.any((k) => _jobs.containsKey(k));
    if (!anyActive) {
      activeBatchMode = null;
      _batchKeys.clear();
    }
  }

  bool isActive(String workspace, String remotePath) => taskFor(workspace, remotePath)?.active == true;

  /// 单文件入队。返回该次下载的结果（true=成功）。同一 key 已有活动任务时
  /// 直接复用其 Future，不会重复下载。
  Future<bool> enqueue({
    required WorkStore work,
    required LensStore store,
    required String workspace,
    required String remotePath,
    int? totalBytes,
    int? remoteMtimeMs,
  }) {
    _work = work;
    _store = store;
    final key = '$workspace\u0000$remotePath';
    final existing = _jobs[key];
    if (existing != null && !existing.completer.isCompleted) {
      return existing.completer.future;
    }
    // drop a previous done/failed row for the same path so the list shows one
    // row per file (retry = same row, fresh state)
    _tasks.removeWhere((t) => t.workspace == workspace && t.remotePath == remotePath);
    _prune();

    final task = WorkDownloadTask(
      workspace: workspace,
      remotePath: remotePath,
      totalBytes: totalBytes ?? 0,
      remoteMtimeMs: remoteMtimeMs,
    );
    final completer = Completer<bool>();
    _jobs[key] = _Job(task, completer);
    _tasks.add(task);
    _notify();
    _pump();
    return completer.future;
  }

  /// 批量入队（一键下载 / 一键增量更新）。返回真正新加入的任务数——
  /// 已在队列/运行中的文件不重复计数。
  int enqueueMany({
    required WorkStore work,
    required LensStore store,
    required String workspace,
    required Iterable<WorkDownloadRequest> files,
    String? batchMode,
  }) {
    _work = work;
    _store = store;
    if (batchMode != null) {
      activeBatchMode = batchMode;
      _batchKeys.clear();
    }
    var added = 0;
    for (final f in files) {
      final key = '$workspace\u0000${f.remotePath}';
      // 已在队列里的文件也要计入批次进度（用户点批量时看到的就该是整批）
      if (batchMode != null) _batchKeys.add(key);
      final existing = _jobs[key];
      if (existing != null && !existing.completer.isCompleted) continue;
      _tasks.removeWhere((t) => t.workspace == workspace && t.remotePath == f.remotePath);
      final task = WorkDownloadTask(
        workspace: workspace,
        remotePath: f.remotePath,
        totalBytes: f.size ?? 0,
        remoteMtimeMs: f.mtimeMs,
      );
      final completer = Completer<bool>();
      _jobs[key] = _Job(task, completer);
      _tasks.add(task);
      added++;
    }
    // 一批文件全都已经落定（例如扫描期间刚好下完）→ 不挂空批次
    _maybeFinishBatch();
    if (added > 0) {
      _prune();
      _notify();
      _pump();
    }
    return added;
  }

  /// 清掉已完成/失败的历史行（弹卡下拉时可选调用；不动活动任务）。
  void clearFinished() {
    final before = _tasks.length;
    // 批次内的已完成行留着给整体进度用，批次结束后才允许清
    _tasks.removeWhere((t) => !t.active && !_batchKeys.contains(t.key));
    if (_tasks.length != before) _notify();
  }

  void _prune() {
    if (_tasks.length <= 60) return;
    _tasks.removeWhere((t) => !t.active && !_batchKeys.contains(t.key));
  }

  void _pump() {
    if (_pumping) return;
    _pumping = true;
    try {
      while (_running < _parallel) {
        WorkDownloadTask? next;
        for (final t in _tasks) {
          if (t.status == WorkDownloadStatus.queued) {
            next = t;
            break;
          }
        }
        if (next == null) break;
        _running++;
        unawaited(_run(next));
      }
    } finally {
      _pumping = false;
    }
  }

  Future<void> _run(WorkDownloadTask t) async {
    final work = _work;
    final store = _store;
    t.status = WorkDownloadStatus.running;
    _notify();
    String? localPath;
    try {
      if (work == null || store == null) {
        throw StateError('下载器未绑定工作库');
      }
      localPath = await work.downloadFile(
        t.remotePath,
        workspaceName: t.workspace,
        store: store,
        remoteMtimeMs: t.remoteMtimeMs,
        onProgress: (received, total) {
          final delta = received - t.receivedBytes;
          t.receivedBytes = received;
          if (total != null && total > 0) t.totalBytes = total;
          if (delta > 0) _accountBytes(delta);
          _notifyProgress();
        },
      );
    } catch (e) {
      t.error = e.toString();
    } finally {
      if (localPath != null) {
        t.status = WorkDownloadStatus.done;
        if (t.totalBytes > 0) t.receivedBytes = t.totalBytes;
        t.error = null;
      } else {
        t.status = WorkDownloadStatus.failed;
        t.error ??= '下载失败';
      }
      _running--;
      final job = _jobs.remove(t.key);
      job?.completer.complete(t.status == WorkDownloadStatus.done);
      _maybeFinishBatch();
      _notify();
      _pump();
    }
  }

  void _accountBytes(int delta) {
    _windowBytes += delta;
    final now = DateTime.now();
    final ms = now.difference(_windowStart).inMilliseconds;
    if (ms < 1000) return;
    final bps = _windowBytes * 1000 / ms;
    _speedBps = _speedBps == null ? bps : _speedBps! * 0.6 + bps * 0.4;
    _windowBytes = 0;
    _windowStart = now;
    _tune();
  }

  /// 按最近吞吐调节并发窗口：>3MB/s 加一路，<300KB/s 退一路（最快 2s 一次，
  /// 避免在阈值附近抖动）。只有还有排队任务时才调整。
  void _tune() {
    final speed = _speedBps;
    if (speed == null) return;
    final now = DateTime.now();
    if (now.difference(_lastTune) < const Duration(seconds: 2)) return;
    if (!_tasks.any((t) => t.status == WorkDownloadStatus.queued)) return;
    if (speed > 3 * 1024 * 1024 && _parallel < _maxParallel) {
      _parallel++;
      _lastTune = now;
    } else if (speed < 300 * 1024 && _parallel > _minParallel) {
      _parallel--;
      _lastTune = now;
    }
  }

  void _notify() {
    _notifyTimer?.cancel();
    _notifyTimer = null;
    _lastNotify = DateTime.now();
    version.value++;
  }

  void _notifyProgress() {
    final now = DateTime.now();
    if (now.difference(_lastNotify) >= const Duration(milliseconds: 120)) {
      _notify();
      return;
    }
    _notifyTimer ??= Timer(const Duration(milliseconds: 120), () {
      _notifyTimer = null;
      _notify();
    });
  }
}
