// 1.4.0 会话内搜索导航回归：
// - store：能力位门禁 / 会话内检索请求 / seq+field 排序与初始命中 / 上下循环 /
//   退出 / unavailable 自动本地扫描回退 / tool-result 的 resultSeq 映射；
// - 纯函数：resolveWorkSearchTarget 的字段→行匹配；
// - widget：进入会话后顶部搜索导航条（x/N、上一处/下一处/退出）、定位到
//   指定轮次、嵌套目标自动展开、退出留在本会话并恢复普通定位条。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart' show LensStore;
import 'package:lens_mate/features/work/work_screen.dart';
import 'package:lens_mate/features/work/work_store.dart';

void main() {
  final work = WorkStore.instance;

  tearDown(() {
    work.sendSinkForTest = null;
    work.detach();
  });

  List<Map<String, dynamic>> withinSearches(List<Map<String, dynamic>> sent) => [
    for (final f in sent)
      if (f['type'] == 'session_search' && f['sessionId'] != null) f,
  ];

  group('store: 会话内搜索导航状态机', () {
    test('旧 host（无 sessionSearchWithin）：不发会话内请求，走本地回退', () {
      final sent = <Map<String, dynamic>>[];
      work.sendSinkForTest = sent.add;
      work.hostCapabilities.value = {'sessionSearch': true};
      work.openContentHit(
        hit: const WorkContentHit(
          sessionId: 'S1',
          snippet: '登录报错',
          field: 'response',
        ),
        query: '登录',
      );
      expect(work.subscribedId.value, 'S1');
      expect(withinSearches(sent), isEmpty);
      final nav = work.contentSearchNav.value!;
      expect(nav.sessionId, 'S1');
      expect(nav.localFallback, isTrue);
      expect(nav.loading, isTrue);
    });

    test('sessionSearchWithin：发 sessionId 请求，解析按 seq/field 排序并按 initialSeq 选中', () {
      final sent = <Map<String, dynamic>>[];
      work.sendSinkForTest = sent.add;
      work.hostCapabilities.value = {
        'sessionSearch': true,
        'sessionSearchWithin': true,
      };
      work.openContentHit(
        hit: const WorkContentHit(
          sessionId: 'S1',
          snippet: '登录结果',
          field: 'response',
          seq: 10,
        ),
        query: '登录',
      );
      final req = withinSearches(sent).single;
      expect(req['query'], '登录');
      expect(work.contentSearchNav.value!.loading, isTrue);

      work.feedFrameForTest({
        'type': 'session_search_result',
        'reqId': req['reqId'],
        'query': '登录',
        'sessionId': 'S1',
        'within': true,
        'available': true,
        'complete': true,
        'hasMore': false,
        'items': [
          {
            'sessionId': 'S1',
            'field': 'response',
            'seq': 10,
            'time': 200,
            'snippet': '登录结果',
            'highlights': [
              {'start': 0, 'end': 2},
            ],
          },
          {
            'sessionId': 'S1',
            'field': 'prompt',
            'seq': 3,
            'time': 100,
            'snippet': '登录吗',
          },
          {
            'sessionId': 'S1',
            'field': 'thinking',
            'seq': 10,
            'time': 200,
            'snippet': '登录思考',
          },
          {
            'sessionId': 'S1',
            'field': 'response',
            'seq': -1,
            'snippet': '非法 seq 丢弃',
          },
        ],
      });
      final nav = work.contentSearchNav.value!;
      expect(nav.loading, isFalse);
      expect(
        nav.matches.map((m) => '${m.seq}|${m.field}').toList(),
        ['3|prompt', '10|thinking', '10|response'],
      );
      expect(nav.index, 2, reason: 'initialSeq=10 + initialField=response 命中第三处');
      expect(nav.current!.highlights.single.start, 0);

      work.stepSearchNav(1);
      expect(work.contentSearchNav.value!.index, 0, reason: '末尾下一处回绕到第一处');
      work.stepSearchNav(-1);
      expect(work.contentSearchNav.value!.index, 2, reason: '开头上一处回绕到末尾');
      work.setSearchNavIndex(1);
      expect(work.contentSearchNav.value!.index, 1);

      work.exitSearchNav();
      expect(work.contentSearchNav.value, isNull);
    });

    test('initialSnippet 兜底：无 initialSeq 时按 field + snippet 选中', () {
      final sent = <Map<String, dynamic>>[];
      work.sendSinkForTest = sent.add;
      work.hostCapabilities.value = {'sessionSearchWithin': true};
      work.openContentHit(
        hit: const WorkContentHit(
          sessionId: 'S1',
          snippet: '第二段的登录片段',
          field: 'prompt',
        ),
        query: '登录',
      );
      final req = withinSearches(sent).single;
      work.feedFrameForTest({
        'type': 'session_search_result',
        'reqId': req['reqId'],
        'query': '登录',
        'sessionId': 'S1',
        'within': true,
        'items': [
          {'sessionId': 'S1', 'field': 'prompt', 'seq': 3, 'snippet': '第一段的登录片段'},
          {
            'sessionId': 'S1',
            'field': 'prompt',
            'seq': 8,
            'snippet': '第二段 的登录片段',
          },
        ],
        'hasMore': false,
        'complete': true,
        'available': true,
      });
      expect(work.contentSearchNav.value!.index, 1);
    });

    test('会话内检索不可用 → 自动回退本地扫描，按事件 seq/field 产出匹配', () {
      final sent = <Map<String, dynamic>>[];
      work.sendSinkForTest = sent.add;
      work.hostCapabilities.value = {
        'sessionSearch': true,
        'sessionSearchWithin': true,
      };
      work.openContentHit(
        hit: const WorkContentHit(
          sessionId: 'S1',
          snippet: '登录失败',
          field: 'prompt',
        ),
        query: '登录',
      );
      final req = withinSearches(sent).single;
      work.feedFrameForTest({
        'type': 'session_search_result',
        'reqId': req['reqId'],
        'query': '登录',
        'unavailable': true,
        'sessionId': 'S1',
        'within': true,
      });
      expect(work.contentSearchNav.value!.localFallback, isTrue);
      expect(work.contentSearchNav.value!.loading, isTrue);

      work.debugIngestEventForTest({
        'type': 'user/message',
        'seq': 3,
        'time': 100,
        'data': {
          'content': [
            {'type': 'text', 'text': '登录失败怎么办'},
          ],
          'source': {'kind': 'user', 'rpcId': 'r1'},
        },
      });
      work.debugIngestEventForTest({
        'type': 'tool/call',
        'seq': 5,
        'time': 110,
        'data': {
          'callId': 'c1',
          'name': 'read',
          'arguments': '{"path":"lib/登录.dart"}',
        },
      });
      work.debugIngestEventForTest({
        'type': 'tool/result',
        'seq': 6,
        'time': 120,
        'data': {
          'message': {
            'role': 'tool',
            'source': {'kind': 'tool', 'callId': 'c1'},
            'toolCallId': 'c1',
            'content': [
              {'type': 'text', 'text': 'class 登录Page {}'},
            ],
            'isError': false,
          },
        },
      });
      work.debugIngestEventForTest({
        'type': 'assistant/message',
        'seq': 10,
        'time': 200,
        'data': {
          'message': {
            'role': 'assistant',
            'content': [
              {'type': 'reasoning', 'text': '先看登录逻辑'},
              {'type': 'text', 'text': '已修复登录页'},
            ],
          },
          'step': 1,
        },
      });
      work.runLocalSearchNav();
      final nav = work.contentSearchNav.value!;
      expect(nav.loading, isFalse);
      expect(
        nav.matches.map((m) => '${m.seq}|${m.field}').toList(),
        [
          '3|prompt',
          '5|tool-call',
          '6|tool-result',
          '10|thinking',
          '10|response',
        ],
      );
      expect(nav.index, 0, reason: 'initialField=prompt → 第一处 prompt');

      // tool-result 配对后 resultSeq 记在 tool 行上
      final toolRow = work.items.value
          .where((it) => it.kind == 'tool')
          .firstWhere((it) => it.key.isNotEmpty);
      expect(toolRow.resultSeq, 6);
      expect(toolRow.seq, 5);
    });

    test('切换会话 / leaveSession 清掉导航状态', () {
      work.hostCapabilities.value = {'sessionSearchWithin': true};
      work.sendSinkForTest = (_) {};
      work.openContentHit(
        hit: const WorkContentHit(sessionId: 'S1', field: 'prompt'),
        query: 'q',
      );
      expect(work.contentSearchNav.value, isNotNull);
      work.subscribe('S2');
      expect(work.contentSearchNav.value, isNull);
      work.openContentHit(
        hit: const WorkContentHit(sessionId: 'S2', field: 'prompt'),
        query: 'q',
      );
      expect(work.contentSearchNav.value, isNotNull);
      work.leaveSession();
      expect(work.contentSearchNav.value, isNull);
    });
  });

  group('resolveWorkSearchTarget 纯函数', () {
    test('按 field 精确映射到顶层行 / 嵌套组内行及 blockId', () {
      final user = WorkItem(key: 'u', kind: 'user', seq: 3);
      final answer = WorkItem(key: 'a', kind: 'assistant', seq: 10);
      final tool = WorkItem(key: 't', kind: 'tool', seq: 5)..resultSeq = 6;
      final reasoning = WorkItem(key: 'r', kind: 'reasoning', seq: 10);
      final note = WorkItem(key: 'n', kind: 'assistant', seq: 12);
      final group = WorkTurnGroup(key: 't1', startSeq: 4)
        ..reasoningRows.add(reasoning)
        ..notes.add(note)
        ..segments = [
          WorkProcessBlock(
            id: 'p1',
            step: 1,
            parts: [
              WorkProcessBlockPart(step: 1, rows: [reasoning]),
            ],
          ),
          WorkSecondaryOutput(id: 's1', step: 1, rows: [note]),
        ];
      final wrap = WorkItem(key: 'turnwrap-t1', kind: 'turnGroup', seq: 4, group: group);
      final items = [user, wrap, answer, tool];

      var t = resolveWorkSearchTarget(items, seq: 3, field: 'prompt');
      expect(t.found, isTrue);
      expect(t.anchorKey, 'u');
      expect(t.groupKey, isNull);

      t = resolveWorkSearchTarget(items, seq: 10, field: 'response');
      expect(t.found, isTrue);
      expect(t.anchorKey, 'a');

      t = resolveWorkSearchTarget(items, seq: 10, field: 'thinking');
      expect(t.found, isTrue);
      expect(t.groupKey, 't1');
      expect(t.blockId, 'p1');
      expect(t.anchorKey, 'turnwrap-t1');

      t = resolveWorkSearchTarget(items, seq: 5, field: 'tool-call');
      expect(t.found, isTrue);
      expect(t.anchorKey, 't');

      t = resolveWorkSearchTarget(items, seq: 6, field: 'tool-result');
      expect(t.found, isTrue);
      expect(t.anchorKey, 't', reason: 'tool-result 经 resultSeq 落到同一 tool 行');

      t = resolveWorkSearchTarget(items, seq: 12, field: 'response');
      expect(t.found, isTrue);
      expect(t.groupKey, 't1');
      expect(t.blockId, 's1');
      expect(t.rowKey, 'n');

      t = resolveWorkSearchTarget(items, seq: 999, field: 'response');
      expect(t.found, isFalse);
    });
  });

  group('UI: 搜索导航浮层与跳转', () {
    Map<String, dynamic> userEvent(int seq, String text, String rpcId) => {
      'type': 'user/message',
      'seq': seq,
      'time': 1700000000000 + seq,
      'data': {
        'content': [
          {'type': 'text', 'text': text},
        ],
        'source': {'kind': 'user', 'rpcId': rpcId},
        'role': 'user',
        'id': rpcId,
      },
    };

    void ingest(int seq, String type, Map<String, dynamic> data) =>
        work.debugIngestEventForTest({
          'type': type,
          'seq': seq,
          'time': 1700000000000 + seq,
          'data': data,
        });

    Future<LensStore> pumpChat(WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      final store = LensStore(await SharedPreferences.getInstance());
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
      work.hostCapabilities.value = {
        'sessionSearch': true,
        'sessionSearchWithin': true,
      };
      work.subscribe('S');
      await tester.pump();
      return store;
    }

    void injectRounds() {
      for (var i = 0; i < 6; i++) {
        work.debugIngestEventForTest(
          userEvent(i * 4, '第$i轮用户提问 ' * 12, 'r$i'),
        );
        ingest(i * 4 + 1, 'turn/start', {'turn': i + 1});
        ingest(i * 4 + 2, 'assistant/message', {
          'message': {
            'content': [
              {'type': 'text', 'text': '第$i轮回复正文 ' * 20},
            ],
          },
          'turn': i + 1,
        });
        ingest(i * 4 + 3, 'turn/end', {
          'turn': i + 1,
          'reason': {'kind': 'completed'},
        });
      }
    }

    testWidgets('点内容命中 → 顶部导航条 + 跳到指定轮次 + 上下切换 + 退出留在本会话', (tester) async {
      final sent = <Map<String, dynamic>>[];
      work.sendSinkForTest = sent.add;
      await pumpChat(tester);
      injectRounds();
      await tester.pumpAndSettle();

      // 列表页内容命中点击后的等价动作（openContentHit 是点击回调的实现）。
      work.openContentHit(
        hit: const WorkContentHit(
          sessionId: 'S',
          snippet: '第4轮用户提问',
          field: 'prompt',
        ),
        query: '第4轮',
      );
      await tester.pump();
      final req = withinSearches(sent).last;
      expect(req['sessionId'], 'S');

      // 进入会话后 items 仍在（同会话 subscribe 不重建）→ feed 会话内结果
      work.feedFrameForTest({
        'type': 'session_search_result',
        'reqId': req['reqId'],
        'query': '第4轮',
        'sessionId': 'S',
        'within': true,
        'available': true,
        'complete': true,
        'hasMore': false,
        'items': [
          {
            'sessionId': 'S',
            'field': 'prompt',
            'seq': 16,
            'time': 1,
            'snippet': '第4轮用户提问',
            'highlights': [
              {'start': 0, 'end': 3},
            ],
          },
          {
            'sessionId': 'S',
            'field': 'response',
            'seq': 18,
            'time': 2,
            'snippet': '第4轮回复正文',
            'highlights': [
              {'start': 0, 'end': 3},
            ],
          },
        ],
      });
      await tester.pump();
      await tester.pumpAndSettle();

      expect(find.text('退出'), findsOneWidget);
      expect(find.text('1/2'), findsOneWidget);
      expect(find.text('第4轮'), findsWidgets);
      expect(work.contentSearchNav.value!.index, 0);
      final pos = tester
          .state<ScrollableState>(
            find
                .descendant(
                  of: find.byType(ListView),
                  matching: find.byType(Scrollable),
                )
                .first,
          )
          .position;
      expect(pos.pixels, greaterThan(0), reason: '已从底部跳到第 4 轮附近');
      expect(
        find.textContaining('第4轮用户提问'),
        findsWidgets,
        reason: '目标行已滚入视口（被 ListView 物化）+ 导航条摘要也含该词',
      );

      // 下一处 → 响应命中（top-level 提升的答案行）
      await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
      await tester.pumpAndSettle();
      expect(work.contentSearchNav.value!.index, 1);
      expect(find.text('2/2'), findsOneWidget);
      expect(find.textContaining('第4轮回复正文'), findsWidgets);

      // 上一处 → 回到第一处
      await tester.tap(find.byIcon(Icons.keyboard_arrow_up));
      await tester.pumpAndSettle();
      expect(work.contentSearchNav.value!.index, 0);

      // 退出 → 留在本会话、导航条消失
      await tester.tap(find.text('退出'));
      await tester.pumpAndSettle();
      expect(work.contentSearchNav.value, isNull);
      expect(work.subscribedId.value, 'S');
      expect(find.text('退出'), findsNothing);
    });

    testWidgets('嵌套命中（思考）→ 自动展开组与块', (tester) async {
      final sent = <Map<String, dynamic>>[];
      work.sendSinkForTest = sent.add;
      await pumpChat(tester);
      work.debugIngestEventForTest(userEvent(0, '登录问题', 'r0'));
      ingest(1, 'turn/start', {'turn': 1});
      ingest(3, 'assistant/message', {
        'message': {
          'content': [
            {'type': 'reasoning', 'text': '先看登录逻辑'},
            {'type': 'text', 'text': '已修复登录页'},
          ],
        },
        'turn': 1,
        'step': 2,
      });
      ingest(4, 'turn/end', {
        'turn': 1,
        'reason': {'kind': 'completed'},
      });
      await tester.pumpAndSettle();

      final group = work.items.value
          .firstWhere((it) => it.kind == 'turnGroup')
          .group!;
      expect(work.isTurnExpanded(group), isFalse, reason: '前置：默认收起');
      work.openContentHit(
        hit: const WorkContentHit(
          sessionId: 'S',
          snippet: '先看登录逻辑',
          field: 'thinking',
          seq: 3,
        ),
        query: '登录',
      );
      await tester.pump();
      final req = withinSearches(sent).last;
      work.feedFrameForTest({
        'type': 'session_search_result',
        'reqId': req['reqId'],
        'query': '登录',
        'sessionId': 'S',
        'within': true,
        'items': [
          {
            'sessionId': 'S',
            'field': 'thinking',
            'seq': 3,
            'snippet': '先看登录逻辑',
            'highlights': [
              {'start': 2, 'end': 4},
            ],
          },
        ],
        'hasMore': false,
        'complete': true,
        'available': true,
      });
      await tester.pump();
      await tester.pumpAndSettle();

      final g2 = work.items.value
          .firstWhere((it) => it.kind == 'turnGroup')
          .group!;
      expect(work.isTurnExpanded(g2), isTrue, reason: '命中在折叠组内 → 自动展开');
      expect(
        g2.segments.any((s) => work.isBlockExpanded(g2.key, s.id)),
        isTrue,
        reason: '命中在过程块内 → 自动展开块',
      );
      expect(find.text('1/1'), findsOneWidget);
      expect(find.textContaining('先看登录逻辑'), findsWidgets);
    });

    testWidgets('标题命中且正文无匹配 → 提示标题命中，不跳底', (tester) async {
      final sent = <Map<String, dynamic>>[];
      work.sendSinkForTest = sent.add;
      await pumpChat(tester);
      injectRounds();
      await tester.pumpAndSettle();
      work.openContentHit(
        hit: const WorkContentHit(
          sessionId: 'S',
          title: '登录页崩溃',
          field: 'title',
          snippet: '',
        ),
        query: '登录',
      );
      await tester.pump();
      final req = withinSearches(sent).last;
      work.feedFrameForTest({
        'type': 'session_search_result',
        'reqId': req['reqId'],
        'query': '登录',
        'sessionId': 'S',
        'within': true,
        'items': const [],
        'hasMore': false,
        'complete': true,
        'available': true,
      });
      await tester.pump();
      await tester.pumpAndSettle();
      expect(find.textContaining('命中位于会话标题'), findsOneWidget);
      expect(find.text('退出'), findsOneWidget);
      expect(work.contentSearchNav.value!.titleOnly, isTrue);
      expect(work.contentSearchNav.value!.index, -1);
    });
  });
}
