// 需求 A4/A6 store 层单测(跨流契约 #1/#2/#3):
// · 块分层 WorkBlock:同 step 的思考链+工具合并成过程块、notes 全量进次级
//   输出块、liveKey 口径(`<sid>:<owner>:r|t:<step>`)、durable 定稿单调提升
//   且不重复、tool-only 块不挂 liveKey、空块不生成;
// · 块级展开态:占位组 handoff 双写 t<turn>、主折叠收起按两个前缀清块、
//   会话命名空间隔离、detach 全清;
// · 会话完成事件:首帧不发 / true→false 发一次 / 重复 false 不发 /
//   registry→cwd basename→未分组 标题回退 / detach 后不发。
//
// 除 attach 用例(本地回环 WS,同 work_pending_process_test 的思路)外,全部
// 经 feedFrameForTest / debugIngestEventForTest 驱动,不起 dsh、不连真机。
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

  // ── helpers ─────────────────────────────────────────────────────────────

  Map<String, dynamic> event(int seq, String type, Map<String, dynamic> data) =>
      {'type': type, 'seq': seq, 'time': 1700000000000 + seq, 'data': data};

  void ingest(int seq, String type, Map<String, dynamic> data) =>
      work.debugIngestEventForTest(event(seq, type, data));

  void turnStart(int seq, int turn) =>
      ingest(seq, 'turn/start', {'turn': turn});

  void turnEnd(int seq, int turn) => ingest(seq, 'turn/end', {
    'turn': turn,
    'reason': {'kind': 'completed'},
  });

  Map<String, dynamic> assistantData(
    int seq, {
    required int step,
    String text = '',
    String reasoning = '',
    bool toolCall = false,
  }) => {
    'turn': 1,
    'step': step,
    'message': {
      'role': 'assistant',
      'content': [
        if (reasoning.isNotEmpty) {'type': 'reasoning', 'text': reasoning},
        if (text.isNotEmpty) {'type': 'text', 'text': text},
        if (toolCall) {'type': 'tool-call', 'callId': 'c$seq', 'name': 'read'},
      ],
    },
  };

  void toolCall(int seq, String callId, int step) => ingest(seq, 'tool/call', {
    'callId': callId,
    'name': 'read',
    'arguments': '{"path":"a.txt"}',
    'step': step,
    'turn': 1,
  });

  List<WorkTurnGroup> groups() => [
    for (final r in work.items.value)
      if (r.kind == 'turnGroup' && r.group != null) r.group!,
  ];

  WorkTurnGroup groupOf(String key) => groups().firstWhere((g) => g.key == key);

  void streamStart(String sid, int turn, int step) => work.feedFrameForTest({
    'type': 'stream_frame',
    'sessionId': sid,
    'frame': {
      'type': 'start',
      'attemptId': 'a$turn-$step',
      'revision': 1,
      'turn': turn,
      'step': step,
    },
  });

  void reasoningChunk(String sid, String text) => work.feedFrameForTest({
    'type': 'stream_frame',
    'sessionId': sid,
    'frame': {
      'type': 'chunk',
      'chunk': {'type': 'reasoning-delta', 'text': text},
    },
  });

  /// 等 50ms flush 定时器真的跑一拍(plain test 用真实时间)。
  Future<void> flushTick() =>
      Future<void>.delayed(const Duration(milliseconds: 90));

  Map<String, dynamic> sessionList(
    List<Map<String, dynamic>> rows, {
    List<Map<String, dynamic>> workspaces = const [],
  }) => {'type': 'session_list', 'sessions': rows, 'workspaces': workspaces};

  /// 本地回环 attach(只为 send 链路与会话完成事件需要 _detached=false)。
  Future<void> attach() async {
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
      if (frame['type'] == 'work_send') {
        work.feedFrameForTest({
          'type': 'work_ack',
          'reqId': frame['reqId'],
          'ok': true,
          'data': {'requestId': frame['requestId']},
        });
      }
    };
    work.attach(store);
    work.subscribe('S');
  }

  // ── 块分层(契约 #1)─────────────────────────────────────────────────────

  group('A4 块分层', () {
    test('① 同 step 思考链+工具合并成过程块;notes 全量进次级输出块', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      turnStart(1, 1);
      ingest(
        2,
        'assistant/message',
        assistantData(
          2,
          step: 3,
          reasoning: '先想一想',
          text: '我这就去查',
          toolCall: true,
        ),
      );
      // 同回合还有一条真正的回答正文(无 tool-call):它被提升成组外答案,
      // 上面那条带 tool-call 的过程叙述留在 notes → 次级输出块。
      ingest(3, 'assistant/message', assistantData(3, step: 5, text: '答案正文'));
      toolCall(4, 'c2', 3);
      ingest(5, 'tool/result', {
        'callId': 'c2',
        'step': 3,
        'turn': 1,
        'message': {
          'content': [
            {'type': 'text', 'text': '文件内容'},
          ],
        },
      });
      turnEnd(6, 1);

      final g = groupOf('t1');
      expect(g.segments.map((b) => b.id), [
        'p3',
        's3',
      ], reason: '同 step:过程块在前、次级输出段在后;段 id p<step>/s<step>');
      final process = g.segments[0];
      expect(
        process,
        isA<WorkProcessBlock>(),
        reason: '思考链+工具 = 过程块(可折叠)',
      );
      expect(process.step, 3);
      expect(process.rows.map((r) => r.kind), [
        'reasoning',
        'tool',
      ], reason: '过程块 = 思考链 + 工具调用(durable 按 seq,reasoning 在前)');
      expect(process.liveKey, 'S:turn:1:r:3', reason: '过程块含 reasoning → 挂 r 键');
      final secondary = g.segments[1];
      expect(
        secondary,
        isA<WorkSecondaryOutput>(),
        reason: '次级输出 = 独立形态(不可折叠)',
      );
      expect(secondary.rows.single.text, '我这就去查');
      expect(
        secondary.liveKey,
        'S:turn:1:t:3',
        reason: 'notes 全量进次级输出段(带 tool-call 的正文也不排除)',
      );
      expect(secondary.synthetic, isFalse);
    });

    test('② tool-only step:过程块不挂 liveKey;无正文不生成次级段', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      turnStart(1, 1);
      toolCall(2, 'c1', 5);
      turnEnd(3, 1);

      final g = groupOf('t1');
      expect(g.segments.map((b) => b.id), ['p5']);
      expect(g.segments.single.liveKey, isNull, reason: '没有 reasoning 行就没有 r 键');
      expect(g.segments.single.rows.single.kind, 'tool');
    });

    test('③ assistant/attempt 的思考链同样带 step,落进同 step 过程块', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      turnStart(1, 1);
      ingest(2, 'assistant/attempt', {
        'turn': 1,
        'step': 4,
        'message': {
          'role': 'assistant',
          'content': [
            {'type': 'reasoning', 'text': 'attempt 思考'},
          ],
        },
      });
      turnEnd(3, 1);

      final g = groupOf('t1');
      expect(g.segments.single.id, 'p4');
      expect(g.segments.single.rows.single.text, 'attempt 思考');
      expect(g.segments.single.rows.single.step, 4);
    });

    test('④ durable 定稿:notifier 单调提升,后续 live delta 丢弃且不重复', () async {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      turnStart(1, 1);
      streamStart('S', 1, 3);
      reasoningChunk('S', 'live-think');
      await flushTick();

      const key = 'S:turn:1:r:3';
      expect(
        work.blockText(key)?.value,
        'live-think',
        reason: 'live 段首个 delta 建块 notifier',
      );
      expect(groupOf('t1').segments.single.id, 'p3');
      expect(groupOf('t1').segments.single.rows.single.step, 3);

      // durable 思考链更长 → 提升 notifier(只长不短)
      ingest(
        2,
        'assistant/message',
        assistantData(2, step: 3, reasoning: 'live-think + durable detail'),
      );
      expect(work.blockText(key)?.value, 'live-think + durable detail');
      expect(
        groupOf('t1').reasoningRows.length,
        1,
        reason: 'durable 已承载该 step → live 段不再并入(不重复)',
      );

      // durable 定稿后同 step 的 live delta 一律丢弃
      reasoningChunk('S', ' stale');
      await flushTick();
      expect(
        work.blockText(key)?.value,
        'live-think + durable detail',
        reason: '命中 durable 标记的 step 丢弃后续 live delta',
      );
      expect(groupOf('t1').reasoningRows.length, 1);
    });

    test('⑤ 电脑端发起的回合:owner 回退 turn:<turn>,live 段照样挂段', () async {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      turnStart(1, 1); // 没有本地发送
      streamStart('S', 1, 2);
      reasoningChunk('S', 'pc-live');
      await flushTick();

      final g = groupOf('t1');
      expect(
        g.segments.single.liveKey,
        'S:turn:1:r:2',
        reason: '无本地发送 → owner=turn:<turn>',
      );
      expect(g.segments.single.rows.single.kind, 'reasoning');
      expect(g.segments.single.rows.single.step, 2);
      expect(work.blockText('S:turn:1:r:2')?.value, 'pc-live');
    });

    test('⑥ 空回合不生成任何段', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      turnStart(1, 1);
      turnEnd(2, 1);
      expect(groupOf('t1').segments, isEmpty);
    });

    test('⑦ live tool/call:正文搬进 synthetic 次级块,主输出流清空', () async {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      turnStart(1, 1);
      streamStart('S', 1, 3);
      // 先流一段正文(此刻还是主输出候选)
      work.feedFrameForTest({
        'type': 'stream_frame',
        'sessionId': 'S',
        'frame': {
          'type': 'chunk',
          'chunk': {'type': 'text-delta', 'text': '先看看'},
        },
      });
      await flushTick();
      expect(work.streamingText.value, '先看看');

      // 同 step 的 tool/call live 回声:该 step 的正文转为次级输出
      work.feedFrameForTest({
        'type': 'session_event',
        'sessionId': 'S',
        'event': {
          'type': 'tool/call',
          'seq': -1,
          'data': {'callId': 'c1', 'name': 'read', 'arguments': '{}'},
        },
      });
      const key = 'S:turn:1:t:3';
      expect(work.streamingText.value, '', reason: '正文流清空,不再进主输出气泡');
      expect(
        work.blockText(key)?.value,
        '先看看',
        reason: '已流出的正文搬进块 notifier(不丢字)',
      );
      final g = groupOf('t1');
      expect(g.segments.map((b) => b.id), ['p3', 's3']);
      expect(
        g.segments[1],
        isA<WorkSecondaryOutput>(),
        reason: '次级输出是独立形态(不可折叠)',
      );
      expect(
        g.segments[1].synthetic,
        isTrue,
        reason: 'durable 正文未到 → synthetic 段',
      );
      expect(g.segments[1].rows, isEmpty);
      expect(g.segments[1].liveKey, key);

      // 之后的正文 delta 直接写块,主输出流保持空
      work.feedFrameForTest({
        'type': 'stream_frame',
        'sessionId': 'S',
        'frame': {
          'type': 'chunk',
          'chunk': {'type': 'text-delta', 'text': '继续'},
        },
      });
      await flushTick();
      expect(work.blockText(key)?.value, '先看看继续');
      expect(work.streamingText.value, '');

      // durable 正文落地:synthetic 块转正,文本以 durable 为准(单调提升)
      ingest(
        4,
        'assistant/message',
        assistantData(4, step: 3, text: '先看看继续，最终答案', toolCall: true),
      );
      final s = groupOf('t1').segments.firstWhere((b) => b.id == 's3');
      expect(s.synthetic, isFalse, reason: 'durable 正文到达 → 不再是 synthetic');
      expect(s.rows.single.text, '先看看继续，最终答案');
      expect(work.blockText(key)?.value, '先看看继续，最终答案');
    });

    test('⑬ durable 先到:迟到 live delta 不建块 notifier、不重复', () async {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      turnStart(1, 1);
      // durable 思考链+正文先落地(此前没有任何 live 段)
      ingest(
        2,
        'assistant/message',
        assistantData(2, step: 3, reasoning: 'dur-think', text: 'dur-text', toolCall: true),
      );
      const rKey = 'S:turn:1:r:3';
      const tKey = 'S:turn:1:t:3';
      expect(work.blockText(rKey), isNull, reason: '无 live 段 → 不建 r notifier');
      expect(work.blockText(tKey), isNull);

      // 迟到的 live 思考链/正文:命中 durable 标记,不得追加出第二份文本
      streamStart('S', 1, 3);
      reasoningChunk('S', 'late-live');
      work.feedFrameForTest({
        'type': 'stream_frame',
        'sessionId': 'S',
        'frame': {
          'type': 'chunk',
          'chunk': {'type': 'text-delta', 'text': 'late-text'},
        },
      });
      await flushTick();
      expect(work.blockText(rKey), isNull, reason: 'durable 已定稿 → 迟到 live 不建 notifier');
      expect(work.blockText(tKey), isNull);
      final g = groupOf('t1');
      expect(g.reasoningRows.length, 1, reason: 'durable 已有该 step → live 段不并入');
      expect(g.notes.length, 1);
      expect(g.notes.single.text, 'dur-text');
    });

    test('⑭ live tool/call 定不了块时正文不丢(留在主输出)', () async {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      // 不发 stream start:没有 step、没有 turn,块 key 组不出来。
      work.feedFrameForTest({
        'type': 'stream_frame',
        'sessionId': 'S',
        'frame': {
          'type': 'chunk',
          'chunk': {'type': 'text-delta', 'text': '草稿'},
        },
      });
      await flushTick();
      expect(work.streamingText.value, '草稿');

      work.feedFrameForTest({
        'type': 'session_event',
        'sessionId': 'S',
        'event': {
          'type': 'tool/call',
          'seq': -1,
          'data': {'callId': 'c1', 'name': 'read', 'arguments': '{}'},
        },
      });
      expect(
        work.streamingText.value,
        '草稿',
        reason: '无法定块 → 正文既不搬走也不清空',
      );

      work.feedFrameForTest({
        'type': 'stream_frame',
        'sessionId': 'S',
        'frame': {
          'type': 'chunk',
          'chunk': {'type': 'text-delta', 'text': '续'},
        },
      });
      await flushTick();
      expect(work.streamingText.value, '草稿续', reason: '后续正文仍进主输出');
    });
  });

  // ── 块展开态(契约 #2)──────────────────────────────────────────────────

  group('A4 块展开态', () {
    test('⑧ 占位组 handoff 双写 t<turn>;主折叠收起清两个块前缀', () async {
      await attach();
      final err = await work.send('分析一下', requestId: 'r1');
      expect(err, isNull, reason: 'ack 后乐观行不失败,占位组才会渲染');
      const placeholderKey = 'pending-process-r1';
      expect(groupOf(placeholderKey).placeholder, isTrue);

      // stream start 认领 turn 2 → 占位组 turn 已知;turn/end 让 _liveTurn 退役,
      // 占位组重新以 pending 键渲染(handoff 场景)。
      streamStart('S', 2, 1);
      turnEnd(1, 2);
      final g = groupOf(placeholderKey);
      expect(g.turn, 2);
      expect(g.localRequestId, 'r1');

      work.setTurnExpanded(placeholderKey, true);
      expect(
        work.isTurnExpanded(WorkTurnGroup(key: 't2', startSeq: -1, turn: 2)),
        isTrue,
        reason: '占位组 turn 已知 → 同时写 <sid>:t<turn>,durable 组继承展开态',
      );

      work.setBlockExpanded(placeholderKey, 'p1', true);
      work.setBlockExpanded('t2', 'p1', true);
      expect(work.isBlockExpanded(placeholderKey, 'p1'), isTrue);
      expect(work.isBlockExpanded('t2', 'p1'), isTrue);

      work.setTurnExpanded(placeholderKey, false);
      expect(
        work.isBlockExpanded(placeholderKey, 'p1'),
        isFalse,
        reason: '收起清 <sid>:<groupKey># 前缀',
      );
      expect(
        work.isBlockExpanded('t2', 'p1'),
        isFalse,
        reason: '收起清 <sid>:t<turn># 前缀(主折叠收起 → 过程块折叠全部重置)',
      );
    });

    test('⑧b 次级输出段同样可折叠:读写展开态对 s* 生效(1.3.8)', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      // 次级输出段 id 是 `s<step>`:与过程块一样有展开态、默认收起。
      expect(work.isBlockExpanded('t1', 's3'), isFalse);
      work.setBlockExpanded('t1', 's3', true);
      expect(
        work.isBlockExpanded('t1', 's3'),
        isTrue,
        reason: '次级输出可折叠 → setBlockExpanded 写入展开态',
      );
      // 过程块照旧可折叠
      work.setBlockExpanded('t1', 'p3', true);
      expect(work.isBlockExpanded('t1', 'p3'), isTrue);
      // 未知 id 仍忽略
      work.setBlockExpanded('t1', 'q3', true);
      expect(work.isBlockExpanded('t1', 'q3'), isFalse);
    });

    test('⑨ 块展开态按会话命名空间隔离,detach 全清', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('A');
      work.setBlockExpanded('t1', 'p1', true);
      expect(work.isBlockExpanded('t1', 'p1'), isTrue);
      work.subscribe('B');
      expect(
        work.isBlockExpanded('t1', 'p1'),
        isFalse,
        reason: 'A 的块展开态不得串进 B(<sid>: 前缀过滤)',
      );
      work.detach();
      work.subscribe('A');
      expect(
        work.isBlockExpanded('t1', 'p1'),
        isFalse,
        reason: 'detach 重置一切内存态',
      );
    });
  });

  // ── 会话完成事件(契约 #3)──────────────────────────────────────────────

  group('A6 会话完成事件', () {
    test('⑩ 首帧不发,true→false 发一次,重复 false 不发,再次完成再发', () async {
      await attach();
      final events = <WorkSessionDoneEvent>[];
      final sub = work.sessionDoneEvents.listen(events.add);
      final workspaces = [
        {'workspaceId': 'w1', 'path': 'C:/work/alpha', 'title': 'Alpha 工作区'},
      ];
      Map<String, dynamic> frame(bool running) => sessionList([
        {
          'sessionId': 's1',
          'title': '一号',
          'updatedAt': 2,
          'running': running,
          'cwd': 'C:/work/alpha',
        },
      ], workspaces: workspaces);

      work.feedFrameForTest(frame(true));
      await Future<void>.delayed(Duration.zero);
      expect(events, isEmpty, reason: '首帧只立基线,不发');

      work.feedFrameForTest(frame(false));
      await Future<void>.delayed(Duration.zero);
      expect(events, hasLength(1));
      expect(events.single.sessionId, 's1');
      expect(events.single.sessionTitle, '一号');
      expect(
        events.single.workspaceTitle,
        'Alpha 工作区',
        reason: 'registry title 优先',
      );
      expect(events.single.cwd, 'C:/work/alpha');
      expect(events.single.at, isA<DateTime>());

      work.feedFrameForTest(frame(false));
      await Future<void>.delayed(Duration.zero);
      expect(events, hasLength(1), reason: '重复 false 不再发');

      work.feedFrameForTest(frame(true));
      await Future<void>.delayed(Duration.zero);
      work.feedFrameForTest(frame(false));
      await Future<void>.delayed(Duration.zero);
      expect(events, hasLength(2), reason: '下一次 true→false 再发一次');
      await sub.cancel();
    });

    test('⑪ 工作区名回退:cwd basename → 未分组', () async {
      await attach();
      final events = <WorkSessionDoneEvent>[];
      final sub = work.sessionDoneEvents.listen(events.add);
      Map<String, dynamic> frame(bool running) => sessionList([
        {
          'sessionId': 's2',
          'title': '二号',
          'updatedAt': 2,
          'running': running,
          'cwd': 'D:/code/proj',
        },
        {'sessionId': 's3', 'title': '三号', 'updatedAt': 1, 'running': running},
      ]);

      work.feedFrameForTest(frame(true));
      await Future<void>.delayed(Duration.zero);
      work.feedFrameForTest(frame(false));
      await Future<void>.delayed(Duration.zero);

      expect(events, hasLength(2));
      final byId = {for (final e in events) e.sessionId: e};
      expect(
        byId['s2']!.workspaceTitle,
        'proj',
        reason: '无 registry 命中 → cwd basename',
      );
      expect(byId['s3']!.workspaceTitle, '未分组', reason: '无 cwd → 未分组');
      expect(byId['s3']!.cwd, isNull);
      await sub.cancel();
    });

    test('⑫ detach 后不发', () async {
      await attach();
      final events = <WorkSessionDoneEvent>[];
      final sub = work.sessionDoneEvents.listen(events.add);
      Map<String, dynamic> frame(bool running) => sessionList([
        {
          'sessionId': 's1',
          'title': '一号',
          'updatedAt': 2,
          'running': running,
          'cwd': 'C:/work/alpha',
        },
      ]);

      work.feedFrameForTest(frame(true));
      await Future<void>.delayed(Duration.zero);
      work.detach();
      // detach 后即使收到 true→false 的迟到帧也不发(基线已清 + 断开态门)。
      work.feedFrameForTest(frame(true));
      work.feedFrameForTest(frame(false));
      await Future<void>.delayed(Duration.zero);
      expect(events, isEmpty, reason: 'detach 后不发');
      await sub.cancel();
    });
  });
}
