// Send-created process fold: the user message and a collapsed "waiting"
// container must appear on the same frame, and the first reasoning step must
// live inside that container rather than as an unprotected live row.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart' show LensStore;
import 'package:lens_mate/features/work/work_store.dart';

void main() {
  final work = WorkStore.instance;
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
    work.detach();
  });

  void ack(Map<String, dynamic> frame, {bool ok = true}) {
    work.feedFrameForTest({
      'type': 'work_ack',
      'reqId': frame['reqId'],
      'ok': ok,
      'data': {'requestId': frame['requestId']},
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
      work.sendSinkForTest = (frame) {
        if (frame['type'] == 'work_send') ack(frame);
      };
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

  Map<String, dynamic> streamStart(int turn, int step) => {
    'type': 'stream_frame',
    'sessionId': 'S',
    'frame': {
      'type': 'start',
      'attemptId': 'a$turn-$step',
      'revision': 1,
      'turn': turn,
      'step': step,
    },
  };

  Map<String, dynamic> reasoning(String text) => {
    'type': 'stream_frame',
    'sessionId': 'S',
    'frame': {
      'type': 'chunk',
      'chunk': {'type': 'reasoning-delta', 'text': text},
    },
  };

  List<WorkItem> groups() =>
      work.items.value.where((r) => r.kind == 'turnGroup').toList();

  testWidgets('发送 prompt 后立刻有且只有一个折叠占位组', (tester) async {
    await attach(tester);
    await tester.runAsync(() => work.send('分析一下'));

    final gs = groups();
    expect(gs, hasLength(1));
    expect(gs.single.group!.placeholder, isTrue);
    expect(gs.single.group!.reasoningRows, isEmpty);
    expect(gs.single.group!.key, startsWith('pending-process-'));
    expect(
      work.items.value.where((r) => r.kind == 'reasoning'),
      isEmpty,
      reason: '首帧内容必须由折叠组承载,不能平铺',
    );
  });

  testWidgets('第一段 reasoning 从第一帧起就在同一个折叠组内', (tester) async {
    await attach(tester);
    await tester.runAsync(() => work.send('分析一下'));
    work.feedFrameForTest(streamStart(7, 1));
    work.feedFrameForTest(reasoning('先检查入口'));
    await tester.pump(const Duration(milliseconds: 80));

    final gs = groups();
    expect(gs, hasLength(1), reason: 'start + first delta 不能制造第二个组');
    final g = gs.single.group!;
    expect(g.placeholder, isFalse);
    expect(g.turn, 7);
    expect(g.reasoningRows, hasLength(1));
    expect(g.reasoningRows.single.text, '先检查入口');
    expect(
      work.items.value.where((r) => r.kind == 'reasoning'),
      isEmpty,
      reason: '实时首段已归组,不得顶层平铺',
    );
  });

  testWidgets('两个 step 的实时 reasoning 都保留,后一段不覆盖第一段', (tester) async {
    await attach(tester);
    await tester.runAsync(() => work.send('分析一下'));
    work.feedFrameForTest(streamStart(8, 1));
    work.feedFrameForTest(reasoning('第一段'));
    await tester.pump(const Duration(milliseconds: 80));
    work.feedFrameForTest(streamStart(8, 2));
    work.feedFrameForTest(reasoning('第二段'));
    await tester.pump(const Duration(milliseconds: 80));

    final g = groups().single.group!;
    expect(g.reasoningRows.map((r) => r.text), ['第一段', '第二段']);
    expect(groups(), hasLength(1));
  });

  testWidgets('断线发送也保留失败气泡,不吞掉用户输入', (tester) async {
    work.subscribe('S');
    final err = await work.send('这段不能丢');
    expect(err, contains('未连接'));
    final row = work.items.value.firstWhere((r) => r.text == '这段不能丢');
    expect(row.kind, 'user');
    expect(row.sendState, 'failed');
    // subscribe armed the snapshot watchdog; the no-socket repro must not leave
    // a FakeAsync timer pending at the test boundary.
    work.detach();
  });

  testWidgets('命令发送不创建模型过程组', (tester) async {
    await attach(tester);
    await tester.runAsync(
      () => work.send('/compact', slashKind: 'command'),
    );
    expect(groups(), isEmpty);
  });

  testWidgets('首个工具 echo 早于 stream start 也归入同一个折叠组', (tester) async {
    await attach(tester);
    await tester.runAsync(() => work.send('读一下入口'));
    work.feedFrameForTest({
      'type': 'session_event',
      'sessionId': 'S',
      'event': {
        'type': 'tool/call',
        'seq': -1,
        'data': {'callId': 'c1', 'name': 'read', 'arguments': '{"path":"a.dart"}'},
      },
    });

    final gs = groups();
    expect(gs, hasLength(1));
    expect(gs.single.group!.placeholder, isFalse);
    expect(gs.single.group!.toolRows, hasLength(1));
    expect(gs.single.group!.toolRows.single.toolName, 'read');
    expect(
      work.items.value.where((r) => r.kind == 'tool'),
      isEmpty,
      reason: '首个工具调用不能平铺在折叠组外',
    );
  });

  testWidgets('durable turn/start 接管后不残留第二个占位组', (tester) async {
    await attach(tester);
    await tester.runAsync(() => work.send('分析一下'));
    work.feedFrameForTest(streamStart(10, 1));
    work.feedFrameForTest(reasoning('先看入口'));
    await tester.pump(const Duration(milliseconds: 80));
    work.debugIngestEventForTest({
      'type': 'turn/start',
      'seq': 1,
      'time': 1700000000001,
      'data': {'turn': 10},
    });
    work.debugIngestEventForTest({
      'type': 'tool/call',
      'seq': 2,
      'time': 1700000000002,
      'data': {'callId': 'c2', 'name': 'read', 'arguments': '{}'},
    });
    work.debugIngestEventForTest({
      'type': 'turn/end',
      'seq': 3,
      'time': 1700000000003,
      'data': {'turn': 10, 'reason': {'kind': 'completed'}},
    });

    final gs = groups();
    expect(gs, hasLength(1), reason: 'placeholder 与 durable group 必须交接而非并存');
    expect(gs.single.group!.key, 't10');
    expect(gs.single.group!.endReason, 'completed');
    expect(gs.single.group!.toolRows, hasLength(1));
  });
}
