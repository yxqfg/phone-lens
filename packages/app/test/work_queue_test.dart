// 待发送队列（store 层）：
//   · work_hello 能力位解析 + queue_state 形状容错；
//   · 运行中 send 走 queued placement：时间线不出现「已发送」气泡，
//     workQueue 出现 localPending 本地项；
//   · host queue_state 确认后本地项被替换（按 requestId 去重），claimed 回声
//     落成真实气泡、队列项消失；
//   · queue_edit/queue_remove/queue_send_now/queue_resume 四帧字段；
//   · revision 防倒退；切会话清空；
//   · turnOpen/modelBusy：stream end（工具间隙）后仍 true，turn/end 后 false；
//   · cancelPending 在 cancel 期间为 true。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart' show LensStore;
import 'package:lens_mate/features/work/work_store.dart';

void main() {
  final work = WorkStore.instance;
  final frames = <Map<String, dynamic>>[];
  HttpServer? wsServer;

  setUpAll(() async {
    wsServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    wsServer!.listen((req) async {
      try {
        if (WebSocketTransformer.isUpgradeRequest(req)) {
          final ws = await WebSocketTransformer.upgrade(req);
          ws.listen((_) {});
        } else {
          req.response.statusCode = 404;
          await req.response.close();
        }
      } catch (_) {}
    });
  });

  tearDownAll(() async {
    await wsServer?.close(force: true);
  });

  tearDown(() {
    work.sendSinkForTest = null;
    frames.clear();
    work.detach();
  });

  /// 万能应答器：所有带 reqId 的帧都 ok ack（work_send 带 requestId）。
  /// 这样 subscribe/hello 的附随请求不会留下 12–15s 的 ack 超时 Timer。
  void autoAck(Map<String, dynamic> frame) {
    frames.add(frame);
    final rid = frame['reqId'];
    if (rid == null) return;
    final requestId = frame['requestId'];
    work.feedFrameForTest({
      'type': 'work_ack',
      'reqId': rid,
      'ok': true,
      'data': <String, dynamic>{
        if (requestId != null) 'requestId': requestId,
      },
    });
  }

  Future<void> attach(WidgetTester tester) async {
    await tester.runAsync(() async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'lens.workBeta': true,
        'lens.activeServer': 'dev1',
        'lens.servers': jsonEncode([
          {
            'id': 'dev1',
            'name': '测试接收端',
            'host': '127.0.0.1',
            'port': wsServer!.port,
            'deviceId': 'dev1',
            'deviceName': 'n',
            'deviceModel': 'm',
            'token': 'tok',
          },
        ]),
      });
      final store = LensStore(await SharedPreferences.getInstance());
      work.sendSinkForTest = autoAck;
      work.attach(store);
      work.subscribe('S');
      for (var i = 0; i < 200; i++) {
        final r = await work.send('/__probe__');
        if (r == null) {
          for (final row in work.items.value.where(
            (it) => it.text == '/__probe__',
          )) {
            work.abandonSend(row);
          }
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      fail('loopback work websocket did not become ready');
    });
  }

  void hello({bool queue = true}) {
    work.feedFrameForTest({
      'type': 'work_hello',
      'capabilities': {
        if (queue) 'queue': true,
        if (queue) 'queueResume': true,
        if (queue) 'queueEditAttachments': true,
      },
    });
  }

  void running(bool v) {
    work.feedFrameForTest({
      'type': 'session_state',
      'sessionId': 'S',
      'running': v,
      if (!v) 'status': 'interrupted',
    });
  }

  Map<String, dynamic> queueState({
    required int revision,
    List<Map<String, dynamic>> items = const [],
    bool paused = false,
    bool running = false,
  }) => {
    'type': 'queue_state',
    'sessionId': 'S',
    'items': items,
    'paused': paused,
    'running': running,
    'revision': revision,
  };

  Map<String, dynamic> hostItem({
    String id = 'h1',
    String text = '排队消息',
    String? requestId = 'rid1',
    String placement = 'queued',
    List<Map<String, dynamic>> images = const [],
    List<Map<String, dynamic>> files = const [],
    bool editable = true,
  }) => {
    'id': id,
    'placement': placement,
    'text': text,
    'preview': text,
    if (requestId != null) 'requestId': requestId,
    'images': images,
    'files': files,
    'editable': editable,
  };

  Iterable<WorkItem> userRows() =>
      work.items.value.where((r) => r.kind == 'user' || r.kind == 'command');

  testWidgets('① 能力位 + queue_state 形状解析（图片/文件/暂停/running）', (tester) async {
    await attach(tester);
    hello();
    expect(work.hostSupportsQueue, isTrue);
    expect(work.hostSupportsQueueResume, isTrue);
    expect(work.hostSupportsQueueEditAttachments, isTrue);

    work.feedFrameForTest(
      queueState(
        revision: 3,
        paused: true,
        running: false,
        items: [
          hostItem(
            images: [
              {
                'attachmentId': 'a1',
                'mediaType': 'image/jpeg',
                'bytes': 1024,
                'width': 10,
                'height': 20,
                'name': 'p.jpg',
              },
            ],
            files: [
              {'attachmentId': 'f1', 'name': 'a.txt', 'bytes': 12},
            ],
          ),
        ],
      ),
    );
    final q = work.workQueue.value;
    expect(q.paused, isTrue);
    expect(q.revision, 3);
    expect(q.items, hasLength(1));
    final item = q.items.single;
    expect(item.isQueued, isTrue);
    expect(item.requestId, 'rid1');
    expect(item.images.single.attachmentId, 'a1');
    expect(item.images.single.mediaType, 'image/jpeg');
    expect(item.images.single.size, 1024);
    expect(item.images.single.width, 10);
    expect(item.files.single.name, 'a.txt');
    expect(item.files.single.size, 12);
    expect(q.queuedCount, 1);
  });

  testWidgets('② 运行中 send：时间线无气泡，workQueue 出现 localPending', (tester) async {
    await attach(tester);
    hello();
    running(true);

    await tester.runAsync(
      () => work.send('排队消息', requestId: 'rid1'),
    );

    expect(
      userRows().where((r) => r.requestId == 'rid1'),
      isEmpty,
      reason: '排队消息不能提前显示成已发送气泡',
    );
    final q = work.workQueue.value;
    expect(q.queuedCount, 1);
    expect(q.items.single.localPending, isTrue);
    expect(q.items.single.requestId, 'rid1');
    expect(q.items.single.text, '排队消息');
  });

  testWidgets('③ host queue_state 替换本地项，按 requestId 去重', (tester) async {
    await attach(tester);
    hello();
    running(true);
    await tester.runAsync(() => work.send('排队消息', requestId: 'rid1'));

    work.feedFrameForTest(
      queueState(revision: 1, items: [hostItem()], running: true),
    );

    final q = work.workQueue.value;
    expect(q.items, hasLength(1), reason: 'host 项替换本地项，不能出现两条');
    expect(q.items.single.localPending, isFalse);
    expect(q.items.single.id, 'h1');
    expect(userRows().where((r) => r.requestId == 'rid1'), isEmpty,
        reason: 'host 已确认的排队行不得出现在时间线');
  });

  testWidgets('④ claimed 回声：队列项消失，时间线出现真实气泡', (tester) async {
    await attach(tester);
    hello();
    running(true);
    await tester.runAsync(() => work.send('排队消息', requestId: 'rid1'));
    work.feedFrameForTest(
      queueState(revision: 1, items: [hostItem()], running: true),
    );
    // host 认领：queue_state 清空 + durable user/message 回声（rpcId = rid1）
    work.feedFrameForTest(queueState(revision: 2, items: const [], running: true));
    work.feedFrameForTest({
      'type': 'session_event',
      'sessionId': 'S',
      'event': {
        'type': 'user/message',
        'seq': 7,
        'time': 1700000000007,
        'data': {
          'content': [
            {'type': 'text', 'text': '排队消息'},
          ],
          'source': {'kind': 'user', 'rpcId': 'rid1'},
          'role': 'user',
          'id': 'm1',
        },
      },
    });

    expect(work.workQueue.value.items, isEmpty);
    final rows = userRows().where((r) => r.text == '排队消息').toList();
    expect(rows, hasLength(1), reason: '认领后应有且只有一条真实气泡');
    expect(rows.single.sendState, 'delivered');
  });

  testWidgets('⑤ 四个队列操作帧字段正确', (tester) async {
    await attach(tester);
    hello();
    work.feedFrameForTest(
      queueState(revision: 1, items: [hostItem()], running: true),
    );
    frames.clear();

    await tester.runAsync(() async {
      expect(await work.queueEdit('h1', '改过的文本'), isNull);
      expect(await work.queueRemove('h1'), isNull);
      expect(await work.queueSendNow('h1'), isNull);
      expect(await work.queueResume(), isNull);
    });

    final edit = frames.firstWhere((f) => f['type'] == 'queue_edit');
    expect(edit['itemId'], 'h1');
    expect(edit['text'], '改过的文本');
    expect(edit['sessionId'], 'S');

    final remove = frames.firstWhere((f) => f['type'] == 'queue_remove');
    expect(remove['itemId'], 'h1');

    final sendNow = frames.firstWhere((f) => f['type'] == 'queue_send_now');
    expect(sendNow['itemId'], 'h1');

    final resume = frames.firstWhere((f) => f['type'] == 'queue_resume');
    expect(resume['sessionId'], 'S');

    // 无能力位时明确报错且不发帧
    hello(queue: false);
    frames.clear();
    final err = await work.queueEdit('h1', 'x');
    expect(err, contains('不支持'));
    expect(frames.where((f) => f['type'] == 'queue_edit'), isEmpty);
  });

  testWidgets('⑥ revision 防倒退', (tester) async {
    await attach(tester);
    hello();
    work.feedFrameForTest(
      queueState(revision: 5, items: [hostItem(id: 'a', text: 'A')]),
    );
    work.feedFrameForTest(
      queueState(revision: 3, items: [hostItem(id: 'b', text: 'B')]),
    );
    expect(work.workQueue.value.revision, 5);
    expect(work.workQueue.value.items.single.id, 'a');

    work.feedFrameForTest(
      queueState(revision: 6, items: [hostItem(id: 'c', text: 'C')]),
    );
    expect(work.workQueue.value.items.single.id, 'c');
  });

  testWidgets('⑦ 切会话清空队列；detach 复位', (tester) async {
    await attach(tester);
    await tester.runAsync(() async {
      hello();
      work.feedFrameForTest(
        queueState(revision: 1, items: [hostItem()], paused: true),
      );
      expect(work.workQueue.value.items, isNotEmpty);

      work.subscribe('T');
      expect(work.workQueue.value.items, isEmpty);
      expect(work.workQueue.value.paused, isFalse);
      expect(work.turnOpen.value, isFalse);
      work.detach();
    });
  });

  List<WorkItem> groups() =>
      work.items.value.where((r) => r.kind == 'turnGroup').toList();

  testWidgets('⑧ turnOpen/modelBusy：stream end 后仍 true，turn/end 后 false',
      (tester) async {
    await attach(tester);
    await tester.runAsync(() async {
      expect(work.turnOpen.value, isFalse);
      expect(work.modelBusy, isFalse);

      work.feedFrameForTest({
        'type': 'stream_frame',
        'sessionId': 'S',
        'frame': {
          'type': 'start',
          'attemptId': 'a1',
          'revision': 1,
          'turn': 1,
          'step': 1,
        },
      });
      expect(work.agentRunning.value, isTrue);
      expect(work.turnOpen.value, isTrue);
      expect(work.modelBusy, isTrue);

      // 每一个 stream attempt end 都把 agentRunning 置 false（工具间隙）——
      // turnOpen 必须兜住，按钮不能闪回发送箭头。
      work.feedFrameForTest({
        'type': 'stream_frame',
        'sessionId': 'S',
        'frame': {'type': 'end', 'outcome': {'kind': 'completed'}},
      });
      expect(work.agentRunning.value, isFalse);
      expect(work.turnOpen.value, isTrue, reason: '工具间隙回合组仍未关闭');
      expect(work.modelBusy, isTrue);

      // durable turn/end 关闭回合
      work.debugIngestEventForTest({
        'type': 'turn/start',
        'seq': 1,
        'time': 1700000000001,
        'data': {'turn': 1},
      });
      work.debugIngestEventForTest({
        'type': 'turn/end',
        'seq': 2,
        'time': 1700000000002,
        'data': {
          'turn': 1,
          'reason': {'kind': 'completed'},
        },
      });
      expect(groups().every((r) => !(r.group?.open ?? false)), isTrue);
      expect(work.turnOpen.value, isFalse);
      expect(work.modelBusy, isFalse);
      work.detach();
    });
  });

  testWidgets('⑨ cancel 期间 cancelPending=true，结束复位', (tester) async {
    await attach(tester);
    var sawPending = false;
    work.sendSinkForTest = (frame) {
      frames.add(frame);
      if (frame['type'] == 'work_cancel') {
        sawPending = work.cancelPending.value;
        // 延迟 ack：让在飞窗口可观测
        Future<void>.delayed(const Duration(milliseconds: 10), () {
          work.feedFrameForTest({
            'type': 'work_ack',
            'reqId': frame['reqId'],
            'ok': true,
          });
        });
        return;
      }
      autoAck(frame);
    };

    await tester.runAsync(() async {
      final f = work.cancel();
      expect(work.cancelPending.value, isTrue);
      await f;
    });
    expect(sawPending, isTrue);
    expect(work.cancelPending.value, isFalse);
  });

  testWidgets('⑩ 中断后 cancel 乐观暂停已有队列', (tester) async {
    await attach(tester);
    hello();
    work.feedFrameForTest(
      queueState(revision: 1, items: [hostItem()], running: true),
    );
    expect(work.workQueue.value.paused, isFalse);
    await tester.runAsync(() => work.cancel());
    expect(work.workQueue.value.paused, isTrue);
    expect(work.workQueue.value.running, isFalse);
  });
}
