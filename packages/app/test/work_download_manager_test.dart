// 1.2.2 工作目录下载增强：
// - host `file_search` 的客户端解析（路径/truncated）；
// - downloadFile 的进度回调、.part 原子替换、mtime 记录（同大小改写可检出）；
// - isWorkFileStale 的 mtime 口径（旧记录/旧 host 退化为 size-only）；
// - 全局 WorkDownloadManager 的去重与批量计数（关弹卡继续下载的基础）。
// harness 同 work_workspace_rename_test：sendSinkForTest 驱动帧；路径用
// documentsDirForTest 指向临时目录（path_provider 在单测不可用）。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart';
import 'package:lens_mate/core/download_manager.dart';
import 'package:lens_mate/features/work/work_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final work = WorkStore.instance;
  late Directory tmp;

  Future<LensStore> makeStore() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    return LensStore(await SharedPreferences.getInstance());
  }

  /// 把 file_read 请求变成 ack（[payload] 分两块返回），并收集进度。
  void serveFile(List<int> payload) {
    work.sendSinkForTest = (frame) {
      if (frame['type'] != 'file_read') return;
      final offset = (frame['offsetBytes'] as num?)?.toInt() ?? 0;
      final start = offset.clamp(0, payload.length);
      final end = (start + 300).clamp(0, payload.length);
      final chunk = payload.sublist(start, end);
      work.feedFrameForTest({
        'type': 'work_ack',
        'reqId': frame['reqId'],
        'ok': true,
        'data': {
          'bytesRead': chunk.length,
          'totalSize': payload.length,
          'eof': end >= payload.length,
          'mtimeMs': 1700000000123,
          'dataBase64': base64Encode(chunk),
        },
      });
    };
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tmp = await Directory.systemTemp.createTemp('dlm_');
    WorkStore.documentsDirForTest = () async => tmp;
    work.sendSinkForTest = null;
    work.subscribedId.value = 'sid-1';
    WorkDownloadManager.instance.clearFinished();
  });

  tearDown(() async {
    work.sendSinkForTest = null;
    work.subscribedId.value = null;
    WorkStore.documentsDirForTest = null;
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  group('file_search 客户端解析', () {
    test('entries 带相对路径/size/mtime，truncated 透传', () async {
      work.sendSinkForTest = (frame) {
        if (frame['type'] != 'file_search') return;
        expect(frame['query'], 'log');
        work.feedFrameForTest({
          'type': 'work_ack',
          'reqId': frame['reqId'],
          'ok': true,
          'data': {
            'entries': [
              {'path': 'lib/login.dart', 'name': 'login.dart', 'type': 'file', 'size': 10, 'mtimeMs': 1700000000000},
              {'path': 'README.md', 'name': 'README.md', 'type': 'file', 'size': 5},
              {'path': 'lib', 'name': 'lib', 'type': 'directory'},
            ],
            'truncated': true,
          },
        });
      };
      final r = await work.searchFiles('log');
      expect(r, isNotNull);
      expect(r!.truncated, isTrue);
      expect(r.entries, hasLength(3));
      expect(r.entries.first.path, 'lib/login.dart');
      expect(r.entries.first.mtimeMs, 1700000000000);
      expect(r.entries[1].mtimeMs, isNull, reason: '缺 mtimeMs 的旧 host 条目应为 null');
      final dir = r.entries.firstWhere((e) => e.path == 'lib');
      expect(dir.isDirectory, isTrue, reason: '文件夹名也应是合法搜索结果');
      expect(dir.size, isNull);
    });

    test('未订阅会话直接返回 null（不发明空结果）', () async {
      work.subscribedId.value = null;
      expect(await work.searchFiles('x'), isNull);
    });
  });

  group('downloadFile 进度与原子替换', () {
    test('两段读取：进度回调递增、.part 换入、记录远端 mtime', () async {
      final store = await makeStore();
      final payload = List<int>.generate(600, (i) => i % 251);
      serveFile(payload);

      final progress = <int>[];
      final path = await work.downloadFile(
        'lib/a.bin',
        workspaceName: 'ws',
        store: store,
        remoteMtimeMs: 1700000000123,
        onProgress: (received, total) {
          progress.add(received);
          expect(total, payload.length, reason: 'totalSize 来自 file_read ack');
        },
      );

      expect(path, isNotNull);
      expect(File(path!).readAsBytesSync(), payload);
      expect(progress, [300, 600], reason: '每块回调一次累计字节');
      expect(File('$path.part').existsSync(), isFalse, reason: '成功后临时文件必须已换入');
      final rec = store.getWorkDownload('ws', 'lib/a.bin');
      expect(rec, isNotNull);
      expect(rec!.size, payload.length);
      expect(rec.remoteMtimeMs, 1700000000123);
    });

    test('读取中断：不留下 .part，也不覆盖旧副本', () async {
      final store = await makeStore();
      final target = File('${tmp.path}/work_downloads/ws/lib/a.bin');
      target.createSync(recursive: true);
      target.writeAsStringSync('OLD');

      work.sendSinkForTest = (frame) {
        if (frame['type'] != 'file_read') return;
        // 主机不回 ack → _request 超时；用 ok:false 更快模拟失败
        work.feedFrameForTest({
          'type': 'work_ack',
          'reqId': frame['reqId'],
          'ok': false,
          'reason': '读取中断',
        });
      };
      final path = await work.downloadFile('lib/a.bin', workspaceName: 'ws', store: store);
      expect(path, isNull);
      expect(target.readAsStringSync(), 'OLD', reason: '刷新失败必须保留旧副本');
      expect(File('${target.path}.part').existsSync(), isFalse);
    });
  });

  group('isWorkFileStale（1.2.2 mtime 口径）', () {
    test('size 相同 mtime 变 → stale；双方已知且相等 → 不 stale', () async {
      final store = await makeStore();
      final local = File('${tmp.path}/a.txt')..writeAsStringSync('1234567890');
      await store.addWorkDownload(WorkDownloadItem(
        id: '1',
        workspace: 'ws',
        remotePath: 'a.txt',
        localPath: local.path,
        fileName: 'a.txt',
        size: 10,
        downloadedAt: 1,
        remoteMtimeMs: 1000,
      ));
      expect(store.isWorkFileStale('ws', 'a.txt', 10, remoteMtimeMs: 1000), isFalse);
      expect(store.isWorkFileStale('ws', 'a.txt', 10, remoteMtimeMs: 2000), isTrue);
      expect(store.isWorkFileStale('ws', 'a.txt', 11, remoteMtimeMs: 1000), isTrue, reason: 'size 变化仍检出');
    });

    test('旧记录无 remoteMtimeMs → 退化为 size-only（不误报）', () async {
      final store = await makeStore();
      final local = File('${tmp.path}/b.txt')..writeAsStringSync('1234567890');
      await store.addWorkDownload(WorkDownloadItem(
        id: '2',
        workspace: 'ws',
        remotePath: 'b.txt',
        localPath: local.path,
        fileName: 'b.txt',
        size: 10,
        downloadedAt: 1,
      ));
      expect(store.isWorkFileStale('ws', 'b.txt', 10, remoteMtimeMs: 9999), isFalse);
      expect(store.isWorkFileStale('ws', 'b.txt', 12), isTrue);
    });
  });

  group('WorkDownloadManager 后台队列', () {
    test('同一文件重复 enqueue 复用同一 Future；完成后 done 且只下载一次', () async {
      final store = await makeStore();
      final payload = List<int>.filled(300, 7);
      var reads = 0;
      work.sendSinkForTest = (frame) {
        if (frame['type'] != 'file_read') return;
        reads++;
        work.feedFrameForTest({
          'type': 'work_ack',
          'reqId': frame['reqId'],
          'ok': true,
          'data': {
            'bytesRead': payload.length,
            'totalSize': payload.length,
            'eof': true,
            'dataBase64': base64Encode(payload),
          },
        });
      };
      final mgr = WorkDownloadManager.instance;
      final f1 = mgr.enqueue(work: work, store: store, workspace: 'ws', remotePath: 'lib/a.bin', totalBytes: 300);
      final f2 = mgr.enqueue(work: work, store: store, workspace: 'ws', remotePath: 'lib/a.bin', totalBytes: 300);
      expect(identical(f1, f2), isTrue, reason: '活动任务必须去重，不能并发写同一目标');
      expect(await f1, isTrue);
      expect(await f2, isTrue);
      expect(reads, 1);
      final t = mgr.taskFor('ws', 'lib/a.bin');
      expect(t!.status, WorkDownloadStatus.done);
      expect(t.receivedBytes, payload.length);
      expect(mgr.activeCount, 0);
    });

    test('批量入队只计新增；已在队列中的文件不重复计数', () async {
      final store = await makeStore();
      serveFile(List<int>.filled(300, 1));
      final mgr = WorkDownloadManager.instance;
      const files = [
        WorkDownloadRequest(remotePath: 'a.txt', size: 300),
        WorkDownloadRequest(remotePath: 'b.txt', size: 300),
      ];
      final added1 = mgr.enqueueMany(work: work, store: store, workspace: 'ws', files: files, batchMode: 'download');
      final added2 = mgr.enqueueMany(work: work, store: store, workspace: 'ws', files: files, batchMode: 'download');
      expect(added1, 2);
      expect(added2, 0);
      // 批次状态活在单例里：弹卡关掉再打开也能读到，按钮继续画整体进度圈
      expect(mgr.activeBatchMode, 'download');
      expect(mgr.batchProgress, 0.0, reason: '刚入队、还没收到字节：整体进度从 0 起');
      expect(mgr.overallProgress, 0.0);
      for (var i = 0; i < 100 && mgr.activeCount > 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(mgr.activeCount, 0);
      expect(mgr.activeBatchMode, isNull, reason: '批次全部落定后按钮恢复图标');
      expect(mgr.batchProgress, isNull);
      expect(mgr.overallProgress, isNull, reason: '没有活动任务时批量按钮不画进度圈');
      expect(mgr.taskFor('ws', 'a.txt')!.status, WorkDownloadStatus.done);
      expect(mgr.taskFor('ws', 'b.txt')!.status, WorkDownloadStatus.done);
    });
  });
}
