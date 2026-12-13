// 待发送队列（UI 层）：
//   · 空队列不渲染折叠卡；
//   · 1 条/多条折叠卡文案（首条摘要）；
//   · 点击折叠卡打开队列弹卡（头部/副标题/条目）；
//   · 暂停横幅 + 「继续」按钮（直接发 queue_resume，不打开弹卡）；
//   · 编辑弹窗保留附件、空文本禁用保存、保存发 queue_edit；
//   · 删除确认（取消不删 / 确认发 queue_remove）；
//   · 立即发送文案（running=插话发送，暂停/空闲=立即发送）；
//   · / 建议面板打开时折叠卡隐藏；
//   · 4 张图片只显示 3 张 + 「+1」。
import 'dart:convert';
import 'dart:io';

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
    pendingWorkCapture.value = null;
    homeTab.value = 0;
    work.detach();
  });

  /// 万能应答器：所有带 reqId 的帧 ok ack（含 commands_list 空目录），避免
  /// 12–15s 的 ack 超时 Timer 留在测试尾部。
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
        if (frame['type'] == 'commands_list') 'commands': <dynamic>[],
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
            // 光标无限 repeat 动画会让 pumpAndSettle 不收敛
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

  Map<String, dynamic> hostItem({
    String id = 'h1',
    String text = '用户第一条排队消息',
    String? requestId = 'rid1',
    List<Map<String, dynamic>> images = const [],
    List<Map<String, dynamic>> files = const [],
  }) => {
    'id': id,
    'placement': 'queued',
    'text': text,
    'preview': text,
    if (requestId != null) 'requestId': requestId,
    'images': images,
    'files': files,
    'editable': true,
  };

  void feedQueue({
    required List<Map<String, dynamic>> items,
    bool paused = false,
    bool running = false,
    int revision = 1,
  }) {
    work.feedFrameForTest({
      'type': 'queue_state',
      'sessionId': 'S',
      'items': items,
      'paused': paused,
      'running': running,
      'revision': revision,
    });
  }

  Finder dock() => find.textContaining('条待发送');

  testWidgets('① 空队列不渲染折叠卡', (tester) async {
    await pumpChat(tester);
    expect(find.textContaining('条待发送'), findsNothing);
    expect(find.text('待发送队列'), findsNothing);
  });

  testWidgets('② 折叠卡文案：1 条 / 多条带首条摘要', (tester) async {
    await pumpChat(tester);
    feedQueue(items: [hostItem()]);
    await tester.pump();
    expect(find.textContaining('1 条待发送 · 用户第一条排队消息'), findsOneWidget);

    feedQueue(
      revision: 2,
      items: [hostItem(), hostItem(id: 'h2', text: '第二条', requestId: 'rid2')],
    );
    await tester.pump();
    expect(find.textContaining('2 条待发送 · 用户第一条排队消息'), findsOneWidget);
  });

  testWidgets('③ 点击折叠卡打开队列弹卡', (tester) async {
    await pumpChat(tester);
    feedQueue(items: [hostItem()]);
    await tester.pump();
    await tester.tap(dock());
    await tester.pumpAndSettle();

    expect(find.text('待发送队列'), findsOneWidget);
    expect(find.text('1 条'), findsOneWidget);
    expect(find.text('按顺序在当前回复结束后发送'), findsOneWidget);
    expect(find.text('下一条'), findsOneWidget);
    expect(find.text('仅普通消息进入队列；发送新消息也会继续队列'), findsOneWidget);

    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(find.text('待发送队列'), findsNothing);
  });

  testWidgets('④ 暂停：折叠卡两行 + 继续直接发 queue_resume', (tester) async {
    await pumpChat(tester);
    hello();
    feedQueue(items: [hostItem()], paused: true);
    await tester.pump();

    expect(find.text('由于你中断了当前响应，队列已暂停'), findsOneWidget);
    expect(find.text('继续'), findsOneWidget);

    frames.clear();
    await tester.tap(find.text('继续'));
    await tester.pumpAndSettle();
    expect(frames.where((f) => f['type'] == 'queue_resume'), hasLength(1));
    expect(find.text('待发送队列'), findsNothing, reason: '「继续」不得打开弹卡');
  });

  testWidgets('⑤ 编辑弹窗：附件保留提示 + 空文本禁用保存 + 保存发 queue_edit',
      (tester) async {
    await pumpChat(tester);
    hello();
    feedQueue(
      items: [
        hostItem(
          images: [
            {
              'attachmentId': 'a1',
              'mediaType': 'image/jpeg',
              'bytes': 10,
              'width': 4,
              'height': 4,
              'name': 'p.jpg',
            },
          ],
          files: [
            {'attachmentId': 'f1', 'name': 'note.txt', 'bytes': 20},
          ],
        ),
      ],
    );
    await tester.pump();
    await tester.tap(dock());
    await tester.pumpAndSettle();

    await tester.tap(find.byIcon(Icons.edit_outlined));
    await tester.pumpAndSettle();
    expect(find.text('编辑待发送消息'), findsOneWidget);
    expect(find.text('保存后图片/文件会保留'), findsOneWidget);
    expect(find.text('note.txt'), findsWidgets);

    final dialogField = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    );
    expect(dialogField, findsOneWidget);

    await tester.enterText(dialogField, '   ');
    await tester.pump();
    final save = tester.widget<TextButton>(
      find.widgetWithText(TextButton, '保存'),
    );
    expect(save.onPressed, isNull, reason: '空文本禁用保存');

    frames.clear();
    await tester.enterText(dialogField, '改过的文本');
    await tester.pump();
    await tester.tap(find.widgetWithText(TextButton, '保存'));
    await tester.pumpAndSettle();

    expect(find.text('编辑待发送消息'), findsNothing);
    final edit = frames.firstWhere((f) => f['type'] == 'queue_edit');
    expect(edit['itemId'], 'h1');
    expect(edit['text'], '改过的文本');
  });

  testWidgets('⑥ 删除确认：取消不删；确认发 queue_remove 并提示已删除',
      (tester) async {
    await pumpChat(tester);
    hello();
    feedQueue(items: [hostItem()]);
    await tester.pump();
    await tester.tap(dock());
    await tester.pumpAndSettle();

    frames.clear();
    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    expect(find.text('删除这条待发送消息？删除后需要重新输入。'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await tester.pumpAndSettle();
    expect(frames.where((f) => f['type'] == 'queue_remove'), isEmpty);

    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '删除'));
    await tester.pumpAndSettle();
    expect(frames.where((f) => f['type'] == 'queue_remove'), hasLength(1));
    expect(find.text('已删除'), findsOneWidget);
  });

  testWidgets('⑦ 立即发送文案：running=插话发送，暂停=立即发送', (tester) async {
    await pumpChat(tester);
    hello();
    feedQueue(items: [hostItem()], running: true);
    await tester.pump();
    await tester.tap(dock());
    await tester.pumpAndSettle();
    expect(find.byTooltip('插话发送'), findsOneWidget);
    expect(find.byTooltip('立即发送'), findsNothing);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();

    feedQueue(items: [hostItem()], paused: true, running: false, revision: 2);
    await tester.pump();
    // 暂停态折叠卡是两行，摘要行仍然可点
    await tester.tap(dock());
    await tester.pumpAndSettle();
    expect(find.byTooltip('立即发送'), findsOneWidget);
    expect(find.byTooltip('插话发送'), findsNothing);
  });

  testWidgets('⑧ / 建议面板是浮层:折叠卡留在布局里(面板盖住,不让位/不跳动)', (tester) async {
    await pumpChat(tester);
    feedQueue(items: [hostItem()]);
    await tester.pump();
    expect(find.textContaining('条待发送'), findsOneWidget);

    await tester.enterText(find.byType(TextField).first, '/');
    await tester.pump();
    await tester.pump();
    expect(find.widgetWithText(ListTile, '/compact'), findsOneWidget, reason: '面板应打开');
    // 1.2.x:面板改为 Overlay 浮层,QueueDock 固定 hidden:false——面板覆盖在
    // 折叠卡之上,但折叠卡仍参与布局,开合面板不再引起 composer 上跳。
    expect(find.textContaining('条待发送'), findsOneWidget, reason: '折叠卡不再让位');

    await tester.enterText(find.byType(TextField).first, '');
    await tester.pump();
    expect(find.textContaining('条待发送'), findsOneWidget);
  });

  testWidgets('⑨ 4 张图片只显示 3 张 + 「+1」', (tester) async {
    await pumpChat(tester);
    final imgs = [
      for (var i = 0; i < 4; i++)
        {
          'attachmentId': 'a$i',
          'mediaType': 'image/jpeg',
          'bytes': 10,
          'width': 4,
          'height': 4,
          'name': 'p$i.jpg',
        },
    ];
    feedQueue(items: [hostItem(images: imgs)]);
    await tester.pump();
    await tester.tap(dock());
    await tester.pumpAndSettle();

    expect(find.text('+1'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(ListView),
        matching: find.byIcon(Icons.image_outlined),
      ),
      findsNWidgets(3),
    );
  });
}
