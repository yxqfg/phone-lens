import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:path_provider/path_provider.dart';

/// 需求6:会话本地缓存（纯 IO 层,不碰 UI）。
///
/// 目录布局（每台已配对主机一份）:
/// ```
/// <appSupport>/work_cache/<serverKey>/
///   <sid>.ndjson.gz   append-only 事件日志,每行一条 {type,seq,time,data}
///                     （与 work_store._pendingEvents 元素形状一致）
///   <sid>.meta.json   会话元数据(见 [WorkCacheMeta])
///   <sid>.assets/     附件像素旁路目录,一个 <attachmentId> 一个文件
///   index.json        各会话 bytes/lastAccess/headSeq/missingStreak 汇总,
///                     供 LRU 淘汰与「明确不在列表」GC 计数
/// ```
/// 约束:
/// - 不引入新依赖（gzip/json 用 SDK,目录用 path_provider,测试可注入目录）;
/// - 原子写:全部走「临时文件 + rename」,崩溃不留半截生效文件;
/// - JSON 编码与 gzip 编解码放 [Isolate.run],防大日志卡 UI;
/// - 事件落盘 debounce 约 800ms（[markComplete]/[delete] 例外,立即落盘）;
/// - 只缓存 durable 事件（seq>=0）:seq=-1 的 live 帧、乐观行一律不进缓存;
/// - **附件像素单独一层**:durable 事件只带 attachment ref（没有字节），
///   像素按 attachmentId 存进 `<sid>.assets/`,由 [writeAsset]/[readAsset]
///   读写。像素字节计入 [WorkCacheMeta.assetBytes],与事件日志一起参与 LRU
///   总字节口径——否则一个会话几百张图会成为 LRU 看不见的隐形膨胀;
/// - schemaVersion / foldVersion 不匹配的条目视为作废删除
///   （schemaVersion 整目录级、foldVersion 单会话级）;
/// - 对 meta.complete=true 的「完整」缓存做正确性承诺:任何会触碰它的
///   写入前必须先把文件读全（[append] → [_ensureMem] → [load]）,
///   incomplete 缓存无正确性承诺,可被任意覆盖（下次订阅全量兜底修复）。
class WorkCache {
  WorkCache({
    Directory? rootOverride,
    this.maxTotalBytes = 64 * 1024 * 1024,
    this.maxSessions = 50,
    this.memSessionLimit = 8,
  })  : _rootOverride = rootOverride, // ignore: prefer_initializing_formals — 该语言版本不支持私有命名形参
        assert(maxTotalBytes > 0),
        assert(maxSessions > 0);

  /// 测试注入根目录;生产为 null → getApplicationSupportDirectory()/work_cache。
  final Directory? _rootOverride;

  /// LRU 总字节上限（压缩后）。
  final int maxTotalBytes;

  /// LRU 会话数上限。
  final int maxSessions;

  /// 内存持有完整事件列表的会话数上限(磁盘文件不受影响;超出只丢内存,
  /// 下次 load 重新读盘)——防长会话把 RAM 拖爆。
  final int memSessionLimit;

  String? _serverKey;
  Directory? _dir;
  /// sid → 内存会话(事件全量 + 元数据引用)。meta 实例与 [_indexMetas] 共享。
  final Map<String, _MemSession> _sessions = {};
  /// index.json 的内存权威副本(sid → meta)。
  final Map<String, WorkCacheMeta> _indexMetas = {};
  final Map<String, Timer> _flushTimers = {};
  final Map<String, Future<void>> _writeChain = {};
  /// 同一 sid 的并发首写单飞:只跑一次 [_ensureMem] 的读盘(其余 await 同一
  /// Future)——否则两个 append 同时进来会各建一个 _MemSession,后完成的覆盖
  /// 先完成的,内存事件列表被截断。
  final Map<String, Future<_MemSession?>> _loadInflight = {};
  /// index.json 写串行化链:flushAll 与 debounce timer 不再并发写同一个
  /// index.json.tmp。
  Future<void> _indexChain = Future<void>.value();
  /// sid → 删除代际:delete 递增。load/_ensureMem 在 await 前后比对,delete
  /// 之后完成的读盘不得把会话/索引条目复活。
  final Map<String, int> _deleteEpoch = {};
  Timer? _indexFlushTimer;
  bool _disposed = false;

  static const _eventsExt = '.ndjson.gz';
  static const _metaExt = '.meta.json';
  static const _assetsExt = '.assets';
  static const _tmpExt = '.tmp';
  static const _flushDebounce = Duration(milliseconds: 800);
  static const _indexFlushDebounce = Duration(milliseconds: 250);

  /// serverKey = [scheme:]host:port:deviceId 的稳定短哈希(FNV-1a,跨启动稳定——
  /// String.hashCode 不保证跨运行一致,不能用)。默认 http 省略 scheme 前缀，
  /// 旧局域网缓存目录 key 逐字节不变；https（1.3.7 远程）单独一档，避免同
  /// host:port 的局域网/远程会话缓存串用。
  static String serverKeyFor({required String host, required int port, required String deviceId, String scheme = 'http'}) {
    final material = scheme == 'http' ? '$host:$port:$deviceId' : '$scheme://$host:$port:$deviceId';
    return 's${_fnv1a(material).toRadixString(16).padLeft(8, '0')}';
  }

  static int _fnv1a(String s) {
    var h = 0x811c9dc5;
    for (final c in s.codeUnits) {
      final lo = c & 0xff;
      final hi = (c >> 8) & 0xff;
      h ^= lo;
      h = (h * 0x01000193) & 0xFFFFFFFF;
      h ^= hi;
      h = (h * 0x01000193) & 0xFFFFFFFF;
    }
    return h;
  }

  // ── init / dispose ────────────────────────────────────────────────────────

  /// 切换到 [serverKey] 的缓存目录并预热索引。同 key 幂等 no-op;
  /// key 变化先把旧目录的脏数据落盘再切换。IO 失败时整个实例退化为
  /// no-op(所有 API 静默无效)——调用方(store)不需要感知。
  Future<void> init(String serverKey) async {
    if (_disposed) return;
    if (_serverKey == serverKey && _dir != null) return;
    try {
      await flushAll(); // 旧 serverKey 的脏数据先落盘(幂等:首个 key 时无事)
      final root = _rootOverride ?? Directory('${(await getApplicationSupportDirectory()).path}/work_cache');
      final dir = Directory('${root.path}/$serverKey');
      if (!dir.existsSync()) dir.createSync(recursive: true);
      _serverKey = serverKey;
      _dir = dir;
      _sessions.clear();
      _indexMetas.clear();
      _loadInflight.clear();
      await _loadIndex(dir);
      await _clearOrphans(dir);
      // 资产字节以磁盘为准:index 是缓存,被外部清理过(系统清目录、用户
      // 手动删)时按实际目录重算,免得 LRU 拿着一份虚高的账继续多删会话。
      for (final sid in List<String>.of(_indexMetas.keys)) {
        await _refreshAssetBytes(sid);
      }
      await evictLRU();
    } catch (e) {
      debugPrint('WorkCache: init failed, cache disabled ($e)');
      _serverKey = null;
      _dir = null;
      _sessions.clear();
      _indexMetas.clear();
    }
  }

  /// 测试收尾/进程退出前:取消所有 debounce 定时器并把脏数据强制落盘。
  Future<void> dispose() async {
    await flushAll();
    _disposed = true;
    for (final t in _flushTimers.values) {
      t.cancel();
    }
    _flushTimers.clear();
    _indexFlushTimer?.cancel();
    _indexFlushTimer = null;
  }

  /// 立即落盘所有脏会话与索引(幂等)。
  Future<void> flushAll() async {
    final timers = List<Timer>.of(_flushTimers.values);
    _flushTimers.clear();
    for (final t in timers) {
      t.cancel();
    }
    final sids = List<String>.of(_sessions.keys);
    for (final sid in sids) {
      await _flushSession(sid);
    }
    await _flushIndex();
  }

  /// 存储管理(设置 → 存储管理):清空**所有** serverKey 目录并重建当前目录。
  /// 其他电脑/旧 IP 遗留的缓存目录也一并清掉(init 只切换不回收)。
  ///
  /// 顺序:取消待写定时器 → 递增删除代际作废在途读 → 等在途写链收尾 →
  /// 删根目录 → 重建当前 key 的空目录。这样不存在「删完又被在途写复活」,
  /// 也不影响电脑端会话——下次进入会重新全量拉取。
  Future<void> purgeAll() async {
    if (_disposed) {
      await purgeDirectory();
      return;
    }
    for (final t in _flushTimers.values) {
      t.cancel();
    }
    _flushTimers.clear();
    _indexFlushTimer?.cancel();
    _indexFlushTimer = null;
    for (final sid in <String>{..._sessions.keys, ..._indexMetas.keys, ..._loadInflight.keys}) {
      _deleteEpoch[sid] = _epochOf(sid) + 1;
    }
    _sessions.clear();
    _indexMetas.clear();
    _loadInflight.clear();
    final inflight = List<Future<void>>.of(_writeChain.values);
    _writeChain.clear();
    for (final f in inflight) {
      try {
        await f;
      } catch (_) {}
    }
    final dir = _dir;
    final root = dir?.parent;
    if (root != null && root.existsSync()) {
      try {
        root.deleteSync(recursive: true);
      } catch (e) {
        debugPrint('WorkCache: purge root failed ($e)');
      }
    }
    if (dir != null) {
      try {
        dir.createSync(recursive: true);
        await _loadIndex(dir);
      } catch (e) {
        debugPrint('WorkCache: purge rebuild failed ($e)');
      }
    }
  }

  /// 实例未初始化(或已 dispose)时的兜底:直接删整棵 work_cache 目录。
  static Future<void> purgeDirectory() async {
    try {
      final root = Directory('${(await getApplicationSupportDirectory()).path}/work_cache');
      if (root.existsSync()) root.deleteSync(recursive: true);
    } catch (e) {
      debugPrint('WorkCache: purgeDirectory failed ($e)');
    }
  }

  // ── 读 ────────────────────────────────────────────────────────────────────

  /// 读一个会话(事件按 seq 升序)。内存已持有 → 直接返回(与后续 append
  /// 同一真相源);否则读盘。文件/meta 损坏或版本不符 → 删掉该会话并返回
  /// null(调用方应走全量重建)。
  Future<WorkCacheSnapshot?> load(String sid) async {
    final dir = _dir;
    if (dir == null) return null;
    final mem = _sessions[sid];
    if (mem != null) {
      mem.meta.lastAccessAt = DateTime.now().millisecondsSinceEpoch;
      _scheduleIndexFlush();
      return WorkCacheSnapshot(meta: mem.meta, events: List.of(mem.events));
    }
    final epoch = _epochOf(sid);
    final eventsFile = File('${dir.path}/$sid$_eventsExt');
    if (!eventsFile.existsSync()) return null;
    List<Map<String, dynamic>> events;
    try {
      final gz = await eventsFile.readAsBytes();
      events = await Isolate.run(() => _decodeEvents(gz));
    } catch (e) {
      // delete 在本次读盘期间生效:不清理(文件可能已是新代际的),直接放弃。
      if (_epochOf(sid) != epoch) return null;
      debugPrint('WorkCache: decode $sid failed, dropping ($e)');
      _deleteFiles(sid);
      _indexMetas.remove(sid);
      _scheduleIndexFlush();
      return null;
    }
    if (_epochOf(sid) != epoch) return null;
    WorkCacheMeta meta;
    try {
      final raw = jsonDecode(await File('${dir.path}/$sid$_metaExt').readAsString()) as Map<String, dynamic>;
      meta = WorkCacheMeta.fromJson(raw);
    } catch (_) {
      if (_epochOf(sid) != epoch) return null;
      _deleteFiles(sid);
      _indexMetas.remove(sid);
      _scheduleIndexFlush();
      return null;
    }
    if (_epochOf(sid) != epoch) return null;
    if (meta.schemaVersion != kWorkCacheSchemaVersion ||
        meta.foldVersion != kWorkCacheFoldVersion ||
        meta.serverKey != _serverKey) {
      _deleteFiles(sid);
      _indexMetas.remove(sid);
      _scheduleIndexFlush();
      return null;
    }
    // 文件是真相源:行数/最大 seq 以解出的日志为准(与 meta 漂移时纠正)
    meta.eventCount = events.length;
    var maxSeq = -1;
    for (final e in events) {
      final s = (e['seq'] as num?)?.toInt() ?? -1;
      if (s > maxSeq) maxSeq = s;
    }
    meta.cachedMaxSeq = maxSeq;
    meta.lastAccessAt = DateTime.now().millisecondsSinceEpoch;
    _indexMetas[sid] = meta;
    _sessions[sid] = _MemSession(meta, events);
    _scheduleIndexFlush();
    _trimMem();
    return WorkCacheSnapshot(meta: meta, events: List.of(events));
  }

  /// 仅查索引(不读盘)——subscribe/hydrate 决策与 GC 计数用。
  WorkCacheMeta? metaFor(String sid) => _dir == null ? null : _indexMetas[sid];

  List<String> cachedSessionIds() => _dir == null ? const [] : List.of(_indexMetas.keys);

  WorkCacheStats stats() {
    var total = 0;
    for (final m in _indexMetas.values) {
      total += m.bytes + m.assetBytes;
    }
    return WorkCacheStats(totalBytes: total, sessions: _indexMetas.length);
  }

  // ── 附件资产层（像素旁路） ─────────────────────────────────────────────────
  //
  // durable 事件只带 attachment ref，像素单独按 attachmentId 落在
  // `<sid>.assets/<attachmentId>`。三条不变式：
  // 1. 只增不改:attachmentId 是内容寻址（sha256），同一个 id 永远是同一份
  //    字节，重写没有意义；已存在就直接跳过（也顺带挡住并发重复写）。
  // 2. 计入总账:每次真实写入后把该会话资产目录的总大小写进
  //    [WorkCacheMeta.assetBytes]，LRU 与 stats 都按它算——否则图片会变成
  //    LRU 看不见的隐形膨胀。
  // 3. 随会话走:[delete] 连同 `<sid>.assets/` 整片删；[_clearOrphans] 认它，
  //    index 条目没了就整片收走，不让孤儿目录留下来占地方。

  Directory? _assetsDir(String sid) {
    final dir = _dir;
    if (dir == null) return null;
    return Directory('${dir.path}/$sid$_assetsExt');
  }

  /// 读一条已缓存的附件像素；没有（或读失败）返回 null。
  /// 调用方据此决定是否回源 host——返回 null 绝不代表「host 上没有」。
  Future<Uint8List?> readAsset(String sid, String attachmentId) async {
    if (_disposed || attachmentId.isEmpty) return null;
    final dir = _assetsDir(sid);
    if (dir == null) return null;
    final f = File('${dir.path}/${_safeAssetName(attachmentId)}');
    try {
      if (!f.existsSync()) return null;
      final bytes = await f.readAsBytes();
      return bytes.isEmpty ? null : bytes;
    } catch (e) {
      debugPrint('WorkCache: readAsset $sid/$attachmentId failed ($e)');
      return null;
    }
  }

  /// 写一条附件像素（幂等；已存在直接返回 false = 未重写）。
  /// 写成功后更新该会话的 [WorkCacheMeta.assetBytes] 并顺带跑一次 LRU。
  Future<bool> writeAsset(String sid, String attachmentId, Uint8List bytes) async {
    if (_disposed || attachmentId.isEmpty || bytes.isEmpty) return false;
    // 会话必须还在 index 里:否则这笔字节没有归属,写了也记不进账,只会变成
    // 要等下次启动 _clearOrphans 才收的运行期孤儿。会话刚被 LRU 删除时正好
    // 命中这个窗口(在途的回源结果晚到),直接丢弃。
    if (!_indexMetas.containsKey(sid)) return false;
    final dir = _assetsDir(sid);
    if (dir == null) return false;
    try {
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final f = File('${dir.path}/${_safeAssetName(attachmentId)}');
      if (f.existsSync()) return false; // 内容寻址:同一 id 同一份字节
      final tmp = File('${f.path}$_tmpExt');
      await tmp.writeAsBytes(bytes, flush: true);
      await tmp.rename(f.path);
      await _refreshAssetBytes(sid);
      await evictLRU();
      return true;
    } catch (e) {
      debugPrint('WorkCache: writeAsset $sid/$attachmentId failed ($e)');
      return false;
    }
  }

  /// 该会话资产目录的当前总字节（没有目录 = 0）。
  int assetBytesOf(String sid) => _indexMetas[sid]?.assetBytes ?? 0;

  /// attachmentId → 磁盘文件名。id 是 host 给的不透明串，这里只做最小
  /// 白名单化（[A-Za-z0-9._-]），其余字符折成 `_`，避免路径穿越。
  static String _safeAssetName(String id) {
    final sb = StringBuffer();
    for (final c in id.codeUnits) {
      final ok = (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5a) || (c >= 0x61 && c <= 0x7a) || c == 0x2e || c == 0x5f || c == 0x2d;
      sb.writeCharCode(ok ? c : 0x5f);
    }
    final out = sb.toString();
    return out.isEmpty ? '_' : (out.length > 96 ? out.substring(0, 96) : out);
  }

  /// 重算某会话资产目录总大小并写进 index 元数据（目录不存在则清零）。
  Future<void> _refreshAssetBytes(String sid) async {
    final dir = _assetsDir(sid);
    final meta = _indexMetas[sid];
    if (meta == null) return;
    var total = 0;
    if (dir != null && dir.existsSync()) {
      try {
        for (final f in dir.listSync()) {
          if (f is File) {
            try {
              total += f.lengthSync();
            } catch (_) {}
          }
        }
      } catch (_) {}
    }
    if (meta.assetBytes != total) {
      meta.assetBytes = total;
      _scheduleIndexFlush();
    }
  }

  // ── 写 ────────────────────────────────────────────────────────────────────

  /// 追加 durable 事件(seq<0 的 live 帧在此被过滤,永不落盘)。
  /// 内存状态同步推进,磁盘走 debounce([_flushDebounce])。
  /// 对 complete 缓存会先读全量文件再增量([_ensureMem]),保证 flush 重写
  /// 不截断历史。
  Future<void> append(String sid, List<Map<String, dynamic>> events) async {
    final durable = [
      for (final e in events)
        if (((e['seq'] as num?)?.toInt() ?? -1) >= 0) e,
    ];
    if (durable.isEmpty) return;
    final dir = _dir;
    if (dir == null || _disposed) return;
    try {
      final mem = await _ensureMem(sid);
      if (mem == null) return;
      mem.events.addAll(durable);
      var mx = mem.meta.cachedMaxSeq;
      for (final e in durable) {
        final s = (e['seq'] as num?)?.toInt() ?? -1;
        if (s > mx) mx = s;
      }
      mem.meta.cachedMaxSeq = mx;
      mem.meta.eventCount = mem.events.length;
      mem.meta.lastAccessAt = DateTime.now().millisecondsSinceEpoch;
      mem.dirty = true;
      mem.eventsDirty = true;
      _scheduleFlush(sid);
    } catch (e) {
      debugPrint('WorkCache: append $sid failed ($e)');
    }
  }

  /// 标记会话缓存为「完整」并立即落盘(不走 debounce——GC 与 hydrate 判定
  /// 都依赖它的即时性)。headSeq/title/cwd 可选补写。
  ///
  /// 写放大收敛(P1):事件列表没变(eventsDirty=false)、此前已 complete 且
  /// headSeq 没变大 → 只重写 meta 文件,不重写整份 events 日志。
  Future<void> markComplete(String sid, {int? headSeq, String? title, String? cwd}) async {
    final dir = _dir;
    if (dir == null || _disposed) return;
    try {
      final mem = await _ensureMem(sid);
      if (mem == null) return;
      final wasComplete = mem.meta.complete;
      final headGrew = headSeq != null && headSeq > (mem.meta.headSeq ?? -1);
      mem.meta.complete = true;
      if (headGrew) mem.meta.headSeq = headSeq;
      if (title != null && title.isNotEmpty) mem.meta.title = title;
      if (cwd != null && cwd.isNotEmpty) mem.meta.cwd = cwd;
      mem.meta.cachedAt = DateTime.now().millisecondsSinceEpoch;
      mem.dirty = true;
      if (!mem.eventsDirty && wasComplete && !headGrew) {
        // 只改了 meta:走同一条 _writeChain 与事件写串行,不重写 events 文件。
        await _flushMetaOnly(mem);
      } else {
        await _flushSession(sid);
      }
    } catch (e) {
      debugPrint('WorkCache: markComplete $sid failed ($e)');
    }
  }

  /// 「明确不在列表也不在归档集合」的连续确认计数,持久化在 index 里。
  void setMissingStreak(String sid, int n) {
    final meta = _indexMetas[sid];
    if (meta == null || meta.missingStreak == n) return;
    meta.missingStreak = n;
    _scheduleIndexFlush();
  }

  /// 删除一个会话(日志 + 元数据 + index 条目)。取消其 pending flush。
  ///
  /// 「删文件」挂到该 sid 的 [_writeChain] 尾部而不是直接删:
  /// - 在途 [_writeSession] 先完成、随后删文件(不会写完又复活);
  /// - delete 之后新 append 触发的 flush 排在 delete 之后,不会被迟到的删除
  ///   又抹掉(delete 也递增代际,delete 之前发起、之后才完成的读盘一律作废)。
  Future<void> delete(String sid) async {
    final dir = _dir;
    if (dir == null) return;
    _flushTimers.remove(sid)?.cancel();
    _deleteEpoch[sid] = _epochOf(sid) + 1;
    _loadInflight.remove(sid); // 在途首写已代际作废,新 append 不再搭旧 Future
    _sessions.remove(sid);
    final had = _indexMetas.remove(sid) != null;
    final prev = _writeChain[sid] ?? Future<void>.value();
    final task = prev.then((_) {}, onError: (_) {}).then((_) => _deleteFiles(sid));
    _writeChain[sid] = task;
    try {
      await task;
    } finally {
      if (identical(_writeChain[sid], task)) _writeChain.remove(sid);
    }
    if (had) _scheduleIndexFlush();
  }

  /// LRU 淘汰:总字节超 [maxTotalBytes] 或会话数超 [maxSessions] 时,
  /// 按 lastAccessAt 从最旧开始删。
  Future<void> evictLRU() async {
    if (_dir == null) return;
    var total = 0;
    for (final m in _indexMetas.values) {
      total += m.bytes + m.assetBytes;
    }
    if (total <= maxTotalBytes && _indexMetas.length <= maxSessions) return;
    final byOldest = List.of(_indexMetas.values)..sort((a, b) => a.lastAccessAt.compareTo(b.lastAccessAt));
    for (final m in byOldest) {
      if (total <= maxTotalBytes && _indexMetas.length <= maxSessions) break;
      total -= m.bytes + m.assetBytes;
      await delete(m.sid);
    }
  }

  // ── 内部 ──────────────────────────────────────────────────────────────────

  int _epochOf(String sid) => _deleteEpoch[sid] ?? 0;

  /// 内存会话就位:已有 → 用;磁盘 complete 缓存 → 先读全量(否则 flush 重写
  /// 会截断历史);incomplete/不存在 → 从零开始(incomplete 无正确性承诺)。
  /// 同一 sid 的并发首写单飞(共享同一个 [_loadInflight] Future)。
  Future<_MemSession?> _ensureMem(String sid) {
    final mem = _sessions[sid];
    if (mem != null) return Future<_MemSession?>.value(mem);
    final inflight = _loadInflight[sid];
    if (inflight != null) return inflight;
    final task = _ensureMemOnce(sid);
    _loadInflight[sid] = task;
    return task.whenComplete(() {
      if (identical(_loadInflight[sid], task)) _loadInflight.remove(sid);
    });
  }

  Future<_MemSession?> _ensureMemOnce(String sid) async {
    final idx = _indexMetas[sid];
    final epoch = _epochOf(sid);
    if (idx != null && idx.complete) {
      final snap = await load(sid);
      // delete 在本次读盘期间生效:不得复活会话(也不得按空列表继续 append)。
      if (_epochOf(sid) != epoch) return null;
      if (snap != null) return _sessions[sid];
      // load 判定文件损坏/版本不符并删了残档:旧 idx 的 complete/cachedMaxSeq/
      // headSeq 全部作废,必须用全新 meta(否则损坏会话会被旧 complete 标记
      // 写回成「完整缓存」,下次 hydrate 灌入残缺前缀)。
      final rebuilt = WorkCacheMeta(sid: sid, serverKey: _serverKey ?? '');
      _indexMetas[sid] = rebuilt;
      final fresh = _MemSession(rebuilt, []);
      _sessions[sid] = fresh;
      _trimMem();
      return fresh;
    }
    final meta = idx ?? WorkCacheMeta(sid: sid, serverKey: _serverKey ?? '');
    _indexMetas[sid] = meta;
    final fresh = _MemSession(meta, []);
    _sessions[sid] = fresh;
    _trimMem();
    return fresh;
  }

  /// 内存完整事件列表的会话数超限 → 丢最久未访问的内存条目(文件保留,
  /// 需要时 load 回来)。正在 dirty 的条目先落盘再丢。
  void _trimMem() {
    if (_sessions.length <= memSessionLimit) return;
    final byOldest = List.of(_sessions.values)..sort((a, b) => a.meta.lastAccessAt.compareTo(b.meta.lastAccessAt));
    for (final m in byOldest) {
      if (_sessions.length <= memSessionLimit) break;
      final sid = m.meta.sid;
      if (m.dirty) {
        _scheduleFlush(sid); // 先排队落盘
        continue;
      }
      _sessions.remove(sid);
    }
  }

  void _scheduleFlush(String sid) {
    if (_disposed || _dir == null) return;
    _flushTimers[sid] ??= Timer(_flushDebounce, () {
      _flushTimers.remove(sid);
      unawaited(_flushSession(sid));
    });
  }

  /// 单会话落盘(gzip 重写 + meta),同会话写经 [_writeChain] 串行化。
  Future<void> _flushSession(String sid) async {
    final dir = _dir;
    final mem = _sessions[sid];
    if (dir == null || mem == null || !mem.dirty || _disposed) return;
    // 锁存:此后的 append 会重新 dirty 并重排 flush,写盘快照以 isolate
    // 收到的拷贝为准(发送即深拷贝),写期间的新增不会混入。
    mem.dirty = false;
    final eventsDirty = mem.eventsDirty;
    mem.eventsDirty = false;
    final prev = _writeChain[sid] ?? Future<void>.value();
    final task = prev.then((_) => _writeSession(mem, dir));
    _writeChain[sid] = task;
    try {
      await task;
    } catch (e) {
      debugPrint('WorkCache: flush $sid failed ($e)');
      mem.dirty = true; // 下次 append/markComplete 再试
      mem.eventsDirty = mem.eventsDirty || eventsDirty;
    } finally {
      if (identical(_writeChain[sid], task)) _writeChain.remove(sid);
      if (mem.dirty && !_disposed) _scheduleFlush(sid);
    }
    // 每次真正落盘后顺带检查 LRU 上限(总字节/会话数),运行期增长不再等到
    // 下次 init。放在链任务完成之后:evictLRU → delete 会把删文件挂回
    // _writeChain 尾部,若在 _writeSession 内部 await 会自等待死锁。
    await evictLRU();
  }

  /// 只重写 meta 文件(events 文件未变时用),同样挂在 [_writeChain] 上与
  /// 事件写串行——meta 与 events 不会互相覆盖成半旧半新。
  Future<void> _flushMetaOnly(_MemSession mem) async {
    final dir = _dir;
    if (dir == null || _disposed) return;
    final sid = mem.meta.sid;
    mem.dirty = false;
    final prev = _writeChain[sid] ?? Future<void>.value();
    final task = prev.then((_) => _writeMetaAtomic(mem.meta, dir));
    _writeChain[sid] = task;
    try {
      await task;
      _scheduleIndexFlush();
    } catch (e) {
      debugPrint('WorkCache: meta flush $sid failed ($e)');
      mem.dirty = true;
    } finally {
      if (identical(_writeChain[sid], task)) _writeChain.remove(sid);
      if (mem.dirty && !_disposed) _scheduleFlush(sid);
    }
  }

  Future<void> _writeSession(_MemSession mem, Directory dir) async {
    final sid = mem.meta.sid;
    final eventsFile = File('${dir.path}/$sid$_eventsExt');
    final tmp = File('${dir.path}/$sid$_eventsExt$_tmpExt');
    final bytes = await Isolate.run(() => _encodeEvents(mem.events));
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename(eventsFile.path);
    mem.meta.bytes = bytes.length;
    mem.meta.eventCount = mem.events.length;
    await _writeMetaAtomic(mem.meta, dir);
    _scheduleIndexFlush();
  }

  Future<void> _writeMetaAtomic(WorkCacheMeta meta, Directory dir) async {
    final tmp = File('${dir.path}/${meta.sid}$_metaExt$_tmpExt');
    await tmp.writeAsString(jsonEncode(meta.toJson()), flush: true);
    await tmp.rename('${dir.path}/${meta.sid}$_metaExt');
  }

  void _scheduleIndexFlush() {
    if (_disposed || _dir == null) return;
    _indexFlushTimer ??= Timer(_indexFlushDebounce, () {
      _indexFlushTimer = null;
      unawaited(_flushIndex());
    });
  }

  /// index 写串行化([_indexChain]):flushAll 与 debounce timer 并发调用时
  /// 不会两个写者同时抢同一个 index.json.tmp。
  Future<void> _flushIndex() async {
    final dir = _dir;
    if (dir == null || _disposed) return;
    final prev = _indexChain;
    final task = prev.then((_) {}, onError: (_) {}).then((_) => _writeIndex(dir));
    _indexChain = task;
    try {
      await task;
    } catch (e) {
      debugPrint('WorkCache: index flush failed ($e)');
    }
  }

  Future<void> _writeIndex(Directory dir) async {
    final doc = <String, dynamic>{
      'schemaVersion': kWorkCacheSchemaVersion,
      'updatedAt': DateTime.now().millisecondsSinceEpoch,
      'sessions': {for (final e in _indexMetas.entries) e.key: e.value.toJson()},
    };
    final tmp = File('${dir.path}/index.json$_tmpExt');
    await tmp.writeAsString(jsonEncode(doc), flush: true);
    await tmp.rename('${dir.path}/index.json');
  }

  Future<void> _loadIndex(Directory dir) async {
    Map<String, dynamic>? doc;
    try {
      final raw = await File('${dir.path}/index.json').readAsString();
      doc = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return; // 缺失/损坏 → 扫描重建(_clearOrphans 从 meta 文件恢复)
    }
    if ((doc['schemaVersion'] as num?)?.toInt() != kWorkCacheSchemaVersion) {
      // schema 整目录作废:删光重来
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
      dir.createSync(recursive: true);
      return;
    }
    final sessions = doc['sessions'];
    if (sessions is Map<String, dynamic>) {
      for (final e in sessions.entries) {
        try {
          final meta = WorkCacheMeta.fromJson((e.value as Map).cast<String, dynamic>());
          if (meta.foldVersion != kWorkCacheFoldVersion) {
            // fold 语义变了:该会话缓存作废
            _deleteFiles(meta.sid);
            continue;
          }
          _indexMetas[e.key] = meta;
        } catch (_) {}
      }
    }
  }

  /// 孤儿清理:events 无 meta / meta 无 events / index 条目无文件 /
  /// 资产目录无对应会话。
  Future<void> _clearOrphans(Directory dir) async {
    final eventSids = <String>{};
    final metaSids = <String>{};
    final assetSids = <String>{};
    for (final f in dir.listSync()) {
      final name = f.path.split(Platform.pathSeparator).last;
      if (f is Directory) {
        // 资产目录 `<sid>.assets/` 只跟着会话活,会话日志没了就整片收走
        if (name.endsWith(_assetsExt)) {
          assetSids.add(name.substring(0, name.length - _assetsExt.length));
        }
        continue;
      }
      if (name.endsWith(_tmpExt)) {
        try {
          f.deleteSync();
        } catch (_) {}
        continue;
      }
      if (name.endsWith(_eventsExt)) {
        eventSids.add(name.substring(0, name.length - _eventsExt.length));
      } else if (name.endsWith(_metaExt)) {
        metaSids.add(name.substring(0, name.length - _metaExt.length));
      }
    }
    for (final sid in eventSids) {
      if (!metaSids.contains(sid)) _deleteFiles(sid);
    }
    for (final sid in metaSids) {
      if (!eventSids.contains(sid)) _deleteFiles(sid);
    }
    for (final sid in assetSids) {
      if (!eventSids.contains(sid) || !metaSids.contains(sid)) _deleteFiles(sid);
    }
    _indexMetas.removeWhere((sid, _) => !eventSids.contains(sid) || !metaSids.contains(sid));
    // meta 文件在但 index 丢了(上次 index flush 未完成):从 meta 恢复
    for (final sid in metaSids) {
      if (eventSids.contains(sid) && !_indexMetas.containsKey(sid)) {
        try {
          final raw = jsonDecode(await File('${dir.path}/$sid$_metaExt').readAsString()) as Map<String, dynamic>;
          final meta = WorkCacheMeta.fromJson(raw);
          if (meta.schemaVersion == kWorkCacheSchemaVersion && meta.foldVersion == kWorkCacheFoldVersion) {
            _indexMetas[sid] = meta;
          } else {
            _deleteFiles(sid);
          }
        } catch (_) {
          _deleteFiles(sid);
        }
      }
    }
    _scheduleIndexFlush();
  }

  void _deleteFiles(String sid) {
    final dir = _dir;
    if (dir == null) return;
    for (final path in ['${dir.path}/$sid$_eventsExt', '${dir.path}/$sid$_metaExt']) {
      final f = File(path);
      if (f.existsSync()) {
        try {
          f.deleteSync();
        } catch (e) {
          debugPrint('WorkCache: delete $path failed ($e)');
        }
      }
    }
    // 附件像素随会话整片删:删日志不删像素会留下永远没有人引用的目录
    final assets = Directory('${dir.path}/$sid$_assetsExt');
    if (assets.existsSync()) {
      try {
        assets.deleteSync(recursive: true);
      } catch (e) {
        debugPrint('WorkCache: delete assets $sid failed ($e)');
      }
    }
  }

  // ── isolate 入口(静态,不捕获 this) ────────────────────────────────────────

  /// 落盘按 seq 去重:同 seq 保留**最后出现**的那条,再按 seq 升序写。
  /// (内存列表可能因重复 append 带重复项;文件是「完整缓存」的正确性承诺,
  /// 重复行会让回读 eventCount/cachedMaxSeq 与实际不一致。)
  /// seq<0 的 live 帧在 append 入口已过滤,这里原样保留以防历史脏文件。
  static Uint8List _encodeEvents(List<Map<String, dynamic>> events) {
    final bySeq = <int, Map<String, dynamic>>{};
    final live = <Map<String, dynamic>>[];
    for (final e in events) {
      final seq = (e['seq'] as num?)?.toInt() ?? -1;
      if (seq < 0) {
        live.add(e);
      } else {
        bySeq[seq] = e;
      }
    }
    final seqs = bySeq.keys.toList()..sort();
    final sb = StringBuffer();
    for (final s in seqs) {
      sb..write(jsonEncode(bySeq[s]))..write('\n');
    }
    for (final e in live) {
      sb..write(jsonEncode(e))..write('\n');
    }
    return Uint8List.fromList(gzip.encode(utf8.encode(sb.toString())));
  }

  /// 回读同样按 seq 去重(同 seq 取最后一条)+ 升序,与 [_encodeEvents] 对称。
  static List<Map<String, dynamic>> _decodeEvents(Uint8List gz) {
    final text = utf8.decode(gzip.decode(gz), allowMalformed: true);
    final bySeq = <int, Map<String, dynamic>>{};
    final live = <Map<String, dynamic>>[];
    for (final line in text.split('\n')) {
      if (line.isEmpty) continue;
      try {
        final v = jsonDecode(line);
        if (v is! Map<String, dynamic>) continue;
        final seq = (v['seq'] as num?)?.toInt() ?? -1;
        if (seq < 0) {
          live.add(v);
        } else {
          bySeq[seq] = v;
        }
      } catch (_) {
        // 尾部截断行(进程被杀)跳过,前文仍可用
      }
    }
    final seqs = bySeq.keys.toList()..sort();
    return [for (final s in seqs) bySeq[s]!, ...live];
  }
}

/// 一条会话缓存的元数据(`<sid>.meta.json` 的形状,也复用为 index.json 的条目)。
class WorkCacheMeta {
  WorkCacheMeta({
    required this.sid,
    required this.serverKey,
    int? schemaVersion,
    int? foldVersion,
    int? cachedMaxSeq,
    this.headSeq,
    int? eventCount,
    int? bytes,
    int? assetBytes,
    bool? complete,
    this.title,
    this.cwd,
    int? cachedAt,
    int? lastAccessAt,
    this.missingStreak = 0,
  })  : schemaVersion = schemaVersion ?? kWorkCacheSchemaVersion,
        foldVersion = foldVersion ?? kWorkCacheFoldVersion,
        cachedMaxSeq = cachedMaxSeq ?? -1,
        eventCount = eventCount ?? 0,
        bytes = bytes ?? 0,
        assetBytes = assetBytes ?? 0,
        complete = complete ?? false,
        cachedAt = cachedAt ?? DateTime.now().millisecondsSinceEpoch,
        lastAccessAt = lastAccessAt ?? DateTime.now().millisecondsSinceEpoch;

  final String sid;
  final String serverKey;
  int schemaVersion;
  int foldVersion;
  /// 缓存内已有 durable 事件的最大 seq(没有则为 -1)。
  int cachedMaxSeq;
  /// host 侧会话头 seq(markComplete 时随帧推进;null = 未知)。
  int? headSeq;
  int eventCount;
  int bytes;
  /// 该会话 `<sid>.assets/` 目录的当前总字节（像素旁路）。与 [bytes] 一起
  /// 构成 LRU 与存储统计的总口径——不并入就会变成看不见的隐形膨胀。
  int assetBytes;
  bool complete;
  String? title;
  String? cwd;
  int cachedAt;
  int lastAccessAt;
  /// GC:「明确不在列表也不在归档集合」的连续确认次数(存 index,连续
  /// 2 次确认后由 store 删缓存)。
  int missingStreak;

  Map<String, dynamic> toJson() => {
        'schemaVersion': schemaVersion,
        'foldVersion': foldVersion,
        'sid': sid,
        'serverKey': serverKey,
        'cachedMaxSeq': cachedMaxSeq,
        if (headSeq != null) 'headSeq': headSeq,
        'eventCount': eventCount,
        'bytes': bytes,
        'assetBytes': assetBytes,
        'complete': complete,
        if (title != null) 'title': title,
        if (cwd != null) 'cwd': cwd,
        'cachedAt': cachedAt,
        'lastAccessAt': lastAccessAt,
        'missingStreak': missingStreak,
      };

  factory WorkCacheMeta.fromJson(Map<String, dynamic> j) => WorkCacheMeta(
        sid: j['sid']?.toString() ?? '',
        serverKey: j['serverKey']?.toString() ?? '',
        schemaVersion: (j['schemaVersion'] as num?)?.toInt(),
        foldVersion: (j['foldVersion'] as num?)?.toInt(),
        cachedMaxSeq: (j['cachedMaxSeq'] as num?)?.toInt(),
        headSeq: (j['headSeq'] as num?)?.toInt(),
        eventCount: (j['eventCount'] as num?)?.toInt(),
        bytes: (j['bytes'] as num?)?.toInt(),
        assetBytes: (j['assetBytes'] as num?)?.toInt(),
        complete: j['complete'] == true,
        title: j['title']?.toString(),
        cwd: j['cwd']?.toString(),
        cachedAt: (j['cachedAt'] as num?)?.toInt(),
        lastAccessAt: (j['lastAccessAt'] as num?)?.toInt(),
        missingStreak: (j['missingStreak'] as num?)?.toInt() ?? 0,
      );
}

/// [WorkCache.load] 的返回:元数据 + seq 升序事件列表。
class WorkCacheSnapshot {
  const WorkCacheSnapshot({required this.meta, required this.events});
  final WorkCacheMeta meta;
  final List<Map<String, dynamic>> events;
}

class WorkCacheStats {
  const WorkCacheStats({required this.totalBytes, required this.sessions});
  final int totalBytes;
  final int sessions;
}

/// 缓存 schema 版本:行格式/元数据字段布局变化时 bump(不匹配即作废)。
const int kWorkCacheSchemaVersion = 1;

/// 折叠逻辑版本:work_store._refold 的折叠语义变化时 bump——旧缓存按旧
/// 规则攒下的事件重放渲染可能错位,作废重拉。
const int kWorkCacheFoldVersion = 1;

class _MemSession {
  _MemSession(this.meta, this.events);
  final WorkCacheMeta meta;
  final List<Map<String, dynamic>> events;
  bool dirty = false;
  /// events 列表自上次成功落盘后是否变过(append 置 true)。markComplete 据此
  /// 区分「事件变了(需重写日志)」与「只改了 meta(只写 meta 文件)」。
  bool eventsDirty = false;
}
