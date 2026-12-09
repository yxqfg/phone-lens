// 输入栏主按钮三态（发送 / 队列 / 停止）：
//   · 思考中、工具间隙（stream end 后 agentRunning=false）、stream end 后仍显示
//     stop —— turnOpen 兜住，不闪回发送箭头；
//   · 执行中输入草稿 → 队列按钮（playlist_add），stop/arrow 都不在；
//   · 空闲恢复 arrow_upward；
//   · cancelPending 时 stop 保持红色但禁用；
//   · 仅附件 / 仅 chip 的草稿同样显示队列按钮。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart' show LensStore;
import 'package:lens_mate/core/global_link.dart' show homeTab, pendingWorkCapture;
import 'package:lens_mate/features/work/work_screen.dart';
import 'package:lens_mate/features/work/work_store.dart';

void main() {
  final work = WorkStore.instance;
  final frames = <Map<String, dynamic>>[];
  HttpServer? wsServer;
  var hostCommands = <String>['compact'];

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
    hostCommands = ['compact'];
    pendingWorkCapture.value = null;
    homeTab.value = 0;
    work.detach();
  });

  void autoAck(Map<String, dynamic> frame) {
    frames.add(frame);
    final rid = frame['reqId'];
    if (rid == null) return;
    work.feedFrameForTest({
      'type': 'work_ack',
      'reqId': rid,
      'ok': true,
      'data': <String, dynamic>{
        if (frame['requestId'] != null) 'requestId': frame['requestId'],
        if (frame['type'] == 'commands_list')
          'commands': [
            for (final name in hostCommands)
              {
                'name': name,
                'description': '$name 说明',
                'aliases': <String>[],
                'attachments': false,
              },
          ],
        if (frame['type'] == 'commands_list') 'skills': <dynamic>[],
      },
    });
  }

  Future<void> pumpChat(WidgetTester tester) async {
    late LensStore store;
    String? subReq;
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
          }
        ]),
      });
      store = LensStore(await SharedPreferences.getInstance());
      work.sendSinkForTest = autoAck;
      work.attach(store);
      work.subscribe('S');
      for (var i = 0; i < 200; i++) {
        final r = await work.send('/__probe__');
        if (r == null) {
          final row = work.items.value.firstWhere(
            (it) => it.kind == 'command' && it.text == '/__probe__',
          );
          work.abandonSend(row);
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final subs = frames
          .where((f) => f['type'] == 'session_subscribe')
          .toList();
      if (subs.isNotEmpty) subReq = subs.last['reqId'] as String?;
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (c) => MediaQuery(
            data: MediaQuery.of(c).copyWith(disableAnimations: true),
            child: WorkScreen(store: store),
          ),
        ),
      ),
    );
    await tester.pump();
    work.feedFrameForTest({
      'type': 'session_snapshot',
      'sessionId': 'S',
      'events': <Map<String, dynamic>>[],
      'lastSeq': 0,
      'hasMore': false,
      'kind': 'full',
      'headSeq': 0,
      'done': true,
      'eventTotal': 0,
      if (subReq != null) 'reqId': subReq,
    });
    await tester.pump();
  }

  void running(bool v) {
    work.feedFrameForTest({
      'type': 'session_state',
      'sessionId': 'S',
      'running': v,
      if (!v) 'status': 'completed',
    });
  }

  void streamStart({int turn = 1, int step = 1}) {
    work.feedFrameForTest({
      'type': 'stream_frame',
      'sessionId': 'S',
      'frame': {
        'type': 'start',
        'attemptId': 'a$turn-$step',
        'revision': 1,
        'turn': turn,
        'step': step,
      },
    });
  }

  void streamEnd() {
    work.feedFrameForTest({
      'type': 'stream_frame',
      'sessionId': 'S',
      'frame': {'type': 'end', 'outcome': {'kind': 'completed'}},
    });
  }

  void durableTurn(int turn) {
    work.feedFrameForTest({
      'type': 'session_event',
      'sessionId': 'S',
      'event': {
        'type': 'turn/start',
        'seq': 1,
        'time': 1700000000001,
        'data': {'turn': turn},
      },
    });
    work.feedFrameForTest({
      'type': 'session_event',
      'sessionId': 'S',
      'event': {
        'type': 'turn/end',
        'seq': 2,
        'time': 1700000000002,
        'data': {
          'turn': turn,
          'reason': {'kind': 'completed'},
        },
      },
    });
    work.feedFrameForTest({
      'type': 'session_state',
      'sessionId': 'S',
      'running': false,
      'status': 'completed',
    });
  }

  Finder field() => find.byType(TextField).first;

  testWidgets('① 思考中 / 工具间隙 / stream end 后都保持 stop', (tester) async {
    await pumpChat(tester);
    running(true);
    await tester.pump();
    expect(find.byIcon(Icons.stop), findsOneWidget);

    streamStart();
    await tester.pump();
    // 思考阶段：只有 reasoning-delta，没有任何正文
    work.feedFrameForTest({
      'type': 'stream_frame',
      'sessionId': 'S',
      'frame': {
        'type': 'chunk',
        'chunk': {'type': 'reasoning-delta', 'text': '先想一下…'},
      },
    });
    await tester.pump(const Duration(milliseconds: 60));
    expect(find.byIcon(Icons.stop), findsOneWidget, reason: '思考阶段不能闪回箭头');

    // stream attempt end = 工具间隙：agentRunning 在这里被清零
    streamEnd();
    await tester.pump();
    expect(work.agentRunning.value, isFalse);
    expect(work.turnOpen.value, isTrue);
    expect(find.byIcon(Icons.stop), findsOneWidget, reason: '工具间隙不能闪回箭头');
    expect(find.byIcon(Icons.arrow_upward), findsNothing);

    // 清掉 400ms tail-refresh 定时器（autoAck 会应答 history_page）
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byIcon(Icons.stop), findsOneWidget, reason: '回合未结束前仍是 stop');

    durableTurn(1);
    await tester.pump();
    expect(work.turnOpen.value, isFalse);
    expect(find.byIcon(Icons.stop), findsNothing);
    expect(find.byIcon(Icons.arrow_upward), findsOneWidget);
  });

  testWidgets('② 执行中输入草稿 → 队列按钮，stop/arrow 都不在', (tester) async {
    await pumpChat(tester);
    running(true);
    await tester.pump();
    expect(find.byIcon(Icons.stop), findsOneWidget);
    expect(find.text('模型运行中——发送将加入待发送队列'), findsOneWidget);

    await tester.enterText(field(), '排队这条');
    await tester.pump();

    expect(find.byIcon(Icons.playlist_add), findsOneWidget);
    expect(find.byIcon(Icons.stop), findsNothing, reason: '有草稿时发送位置必须是队列');
    expect(find.byIcon(Icons.arrow_upward), findsNothing);
  });

  testWidgets('③ 空闲恢复发送箭头（有/无草稿）', (tester) async {
    await pumpChat(tester);
    await tester.enterText(field(), '普通消息');
    await tester.pump();
    expect(find.byIcon(Icons.arrow_upward), findsOneWidget);
    expect(find.byIcon(Icons.playlist_add), findsNothing);

    await tester.enterText(field(), '');
    await tester.pump();
    expect(find.byIcon(Icons.arrow_upward), findsOneWidget);
  });

  testWidgets('④ cancelPending：stop 保持红色但禁用', (tester) async {
    await pumpChat(tester);
    work.sendSinkForTest = (frame) {
      frames.add(frame);
      if (frame['type'] == 'work_cancel') {
        // 延迟 10ms ack：让 cancelPending 窗口可观测
        Future<void>.delayed(const Duration(milliseconds: 10), () {
          work.feedFrameForTest({
            'type': 'work_ack',
            'reqId': frame['reqId'],
            'ok': true,
            'data': {'ok': true},
          });
        });
        return;
      }
      autoAck(frame);
    };
    running(true);
    await tester.pump();
    expect(find.byIcon(Icons.stop), findsOneWidget);

    await tester.tap(find.byIcon(Icons.stop));
    await tester.pump();
    expect(work.cancelPending.value, isTrue);

    final ink = tester.widget<InkWell>(
      find
          .ancestor(
            of: find.byIcon(Icons.stop),
            matching: find.byType(InkWell),
          )
          .first,
    );
    expect(ink.onTap, isNull, reason: '在飞期间 stop 禁用');
    final mat = tester.widget<Material>(
      find
          .ancestor(
            of: find.byIcon(Icons.stop),
            matching: find.byType(Material),
          )
          .first,
    );
    expect(mat.color?.a, lessThan(0.6), reason: '禁用态保持红色但变暗，不是灰色');

    await tester.pump(const Duration(milliseconds: 20));
    expect(work.cancelPending.value, isFalse);
    await tester.pump();
    final ink2 = tester.widget<InkWell>(
      find
          .ancestor(
            of: find.byIcon(Icons.stop),
            matching: find.byType(InkWell),
          )
          .first,
    );
    expect(ink2.onTap, isNotNull);
  });

  testWidgets('⑤ 仅 chip 草稿也显示队列按钮', (tester) async {    await pumpChat(tester);
    running(true);
    await tester.pump();

    await tester.enterText(field(), '/com');
    await tester.pump();
    await tester.pump();
    expect(find.widgetWithText(ListTile, '/compact'), findsOneWidget);
    await tester.tap(find.widgetWithText(ListTile, '/compact'));
    await tester.pumpAndSettle();

    expect(find.text('compact'), findsWidgets, reason: 'chip 已选中');
    expect(find.byIcon(Icons.playlist_add), findsOneWidget);
    expect(find.byIcon(Icons.stop), findsNothing);
  });

  testWidgets('⑥ 仅附件草稿也显示队列按钮', (tester) async {
    await pumpChat(tester);
    running(true);
    await tester.pump();
    expect(find.byIcon(Icons.stop), findsOneWidget);

    // 走取景回传 seam 注入一张 1x1 PNG 草稿附件
    final png = Uint8List.fromList(const [
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
      0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
      0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
      0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
      0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
      0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
      0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
      0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
      0x42, 0x60, 0x82,
    ]);
    // 先打开一次取景 arm（回调挂在全局 seam 上），再直接回传照片
    await tester.tap(find.byIcon(Icons.add_circle_outline));
    await tester.pumpAndSettle();
    // 「添加图片」子层
    await tester.tap(find.text('添加图片'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取景拍一张'));
    await tester.pumpAndSettle();
    expect(pendingWorkCapture.value, isNotNull);
    await tester.runAsync(() async {
      pendingWorkCapture.value!(png, 'shot.png');
      await Future<void>.delayed(const Duration(seconds: 1));
    });
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.playlist_add), findsOneWidget);
    expect(find.byIcon(Icons.stop), findsNothing);
  });

  testWidgets('⑦ 点队列按钮 → 以 mode=queue 发送、清空草稿、提示已加入队列',
      (tester) async {
    await pumpChat(tester);
    // 新 host 能力位：placement=queued 才走队列呈现
    work.feedFrameForTest({
      'type': 'work_hello',
      'capabilities': {
        'queue': true,
        'queueResume': true,
        'queueEditAttachments': true,
      },
    });
    running(true);
    await tester.pump();
    expect(find.byIcon(Icons.stop), findsOneWidget);

    await tester.enterText(field(), '排队这条');
    await tester.pump();
    frames.clear();
    await tester.tap(find.byIcon(Icons.playlist_add));
    await tester.pumpAndSettle();

    final sent = frames.firstWhere((f) => f['type'] == 'work_send');
    expect(sent['mode'], 'queue');
    expect(sent['text'], '排队这条');
    expect(tester.widget<TextField>(field()).controller!.text, isEmpty,
        reason: '入队后草稿清空');
    expect(find.text('已加入队列'), findsOneWidget);

    // queued 呈现：时间线不出现「已发送」气泡，队列里出现本地待确认项
    final userBubbles = work.items.value.where(
      (r) => r.kind == 'user' && r.text == '排队这条',
    );
    expect(userBubbles, isEmpty);
    expect(work.workQueue.value.queuedCount, 1);
    expect(work.workQueue.value.items.single.localPending, isTrue);
    // 草稿清空后回到 stop（仍在执行中）
    expect(find.byIcon(Icons.stop), findsOneWidget);
  });
}
