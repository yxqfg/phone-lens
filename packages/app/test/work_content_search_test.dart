// 1.2.5 / 1.3.8 对话内容搜索(host `session_search`)回归。
// store 侧:能力位门禁、单字可搜、400ms 防抖、结果帧匹配 reqId、
// 新字段(field/highlights/available/complete/indexState)、加载更多
// (expanded+seen+continuation)合并、旧 host 静默降级、清空。
// UI 侧:内容匹配分区渲染、字段标签、标题/摘要高亮、索引状态提示、
// 降级提示、加载更多按钮、点击命中行进入会话。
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

  Future<void> tick([int ms = 500]) =>
      Future<void>.delayed(Duration(milliseconds: ms));

  List<Map<String, dynamic>> searches(List<Map<String, dynamic>> sent) => [
    for (final f in sent)
      if (f['type'] == 'session_search') f,
  ];

  group('store: 内容搜索状态机', () {
    test('空串不发请求,状态清空', () async {
      final sent = <Map<String, dynamic>>[];
      work.sendSinkForTest = sent.add;
      work.hostCapabilities.value = {'sessionSearch': true};
      work.searchContent('   ');
      await tick();
      expect(searches(sent), isEmpty);
      expect(work.contentSearch.value.active, isFalse);
    });

    test('单字符也发请求(dsh 0.4.0 FTS 支持单字/CJK 单字)', () async {
      final sent = <Map<String, dynamic>>[];
      work.sendSinkForTest = sent.add;
      work.hostCapabilities.value = {'sessionSearch': true};
      work.searchContent('登');
      expect(work.contentSearch.value.searching, isTrue);
      expect(searches(sent), isEmpty, reason: '防抖窗口内不得发请求');
      await tick();
      final req = searches(sent).single;
      expect(req['query'], '登');
      expect(req.containsKey('expanded'), isFalse);
    });

    test('旧 host(无能力位)静默降级:不发请求、不显示内容区', () async {
      final sent = <Map<String, dynamic>>[];
      work.sendSinkForTest = sent.add;
      work.hostCapabilities.value = {};
      work.searchContent('登录');
      await tick();
      expect(searches(sent), isEmpty);
      expect(work.contentSearch.value.active, isFalse);
      expect(work.contentSearch.value.unavailable, isFalse);
    });

    test('400ms 防抖后发请求,结果帧解析 field/highlights/索引状态', () async {
      final sent = <Map<String, dynamic>>[];
      work.sendSinkForTest = sent.add;
      work.hostCapabilities.value = {'sessionSearch': true};
      work.searchContent('登录');
      expect(work.contentSearch.value.searching, isTrue);
      expect(searches(sent), isEmpty, reason: '防抖窗口内不得发请求');
      await tick();
      final req = searches(sent).single;
      expect(req['query'], '登录');

      work.feedFrameForTest({
        'type': 'session_search_result',
        'reqId': req['reqId'],
        'query': '登录',
        'items': [
          {
            'sessionId': 'S1',
            'title': '登录页崩溃',
            'cwd': 'C:\\demo\\app',
            'snippet': '修复登录页的空指针崩溃',
            'field': 'response',
            'highlights': [
              {'start': 2, 'end': 4},
            ],
          },
        ],
        'hasMore': true,
        'available': true,
        'complete': false,
        'indexState': 'indexing',
      });
      final st = work.contentSearch.value;
      expect(st.searching, isFalse);
      expect(st.error, isNull);
      expect(st.items.single.sessionId, 'S1');
      expect(st.items.single.title, '登录页崩溃');
      expect(st.items.single.cwd, 'C:\\demo\\app');
      expect(st.items.single.snippet, '修复登录页的空指针崩溃');
      expect(st.items.single.field, 'response');
      expect(st.items.single.highlights.single.start, 2);
      expect(st.items.single.highlights.single.end, 4);
      expect(st.hasMore, isTrue);
      expect(st.expanded, isFalse);
      expect(st.available, isTrue);
      expect(st.complete, isFalse);
      expect(st.indexState, 'indexing');
      expect(st.canLoadMore, isTrue, reason: '首屏 hasMore 且有 expanded 余量 → 可加载更多');
    });

    test('旧响应(被新 query 取代)不得覆盖新状态', () async {
      final sent = <Map<String, dynamic>>[];
      work.sendSinkForTest = sent.add;
      work.hostCapabilities.value = {'sessionSearch': true};
      work.searchContent('登录');
      await tick();
      final first = searches(sent).single;

      work.searchContent('崩溃'); // 新 query:旧 reqId 作废
      await tick();
      final all = searches(sent);
      expect(all.length, 2);
      final second = all.last;

      // 迟到的旧结果:reqId 不匹配 → 丢弃
      work.feedFrameForTest({
        'type': 'session_search_result',
        'reqId': first['reqId'],
        'query': '登录',
        'items': [
          {'sessionId': 'OLD', 'snippet': '旧结果'},
        ],
        'hasMore': false,
      });
      expect(work.contentSearch.value.query, '崩溃');
      expect(work.contentSearch.value.items, isEmpty);

      work.feedFrameForTest({
        'type': 'session_search_result',
        'reqId': second['reqId'],
        'query': '崩溃',
        'items': [
          {'sessionId': 'S2', 'snippet': '新结果'},
        ],
        'hasMore': false,
      });
      expect(work.contentSearch.value.items.single.sessionId, 'S2');
      // 未带 available/complete 的旧 host 帧按 available=true/complete=true 处理
      expect(work.contentSearch.value.available, isTrue);
      expect(work.contentSearch.value.complete, isTrue);
    });

    test('unavailable 帧 → 降级标记(available=false)', () async {
      final sent = <Map<String, dynamic>>[];
      work.sendSinkForTest = sent.add;
      work.hostCapabilities.value = {'sessionSearch': true};
      work.searchContent('登录');
      await tick();
      final req = searches(sent).single;
      work.feedFrameForTest({
        'type': 'session_search_result',
        'reqId': req['reqId'],
        'query': '登录',
        'items': const [],
        'hasMore': false,
        'unavailable': true,
      });
      expect(work.contentSearch.value.unavailable, isTrue);
      expect(work.contentSearch.value.available, isFalse);
      expect(work.contentSearch.value.active, isTrue);
      expect(work.contentSearch.value.canLoadMore, isFalse);
    });

    test('loadMoreContentSearch:发送 expanded/seen/continuation 并合并去重', () async {
      final sent = <Map<String, dynamic>>[];
      work.sendSinkForTest = sent.add;
      work.hostCapabilities.value = {'sessionSearch': true};
      work.searchContent('登录');
      await tick();
      final first = searches(sent).single;
      work.feedFrameForTest({
        'type': 'session_search_result',
        'reqId': first['reqId'],
        'query': '登录',
        'items': [
          {'sessionId': 'S1', 'title': '一', 'snippet': 'a', 'field': 'response'},
        ],
        'hasMore': true,
        'available': true,
        'complete': true,
      });
      expect(work.contentSearch.value.canLoadMore, isTrue);

      work.loadMoreContentSearch();
      final loading = work.contentSearch.value;
      expect(loading.loadingMore, isTrue);
      expect(loading.items.single.sessionId, 'S1', reason: '加载更多时现有结果保持可见');
      expect(loading.canLoadMore, isFalse, reason: '在途时不重复触发');
      final second = searches(sent).last;
      expect(second['query'], '登录');
      expect(second['expanded'], isTrue);
      expect(second['seen'], ['S1']);
      expect(second['continuation'], isTrue);

      // 结果页:重复的 S1 被去重,S2 追加;expanded 回显后不再显示「加载更多」
      work.feedFrameForTest({
        'type': 'session_search_result',
        'reqId': second['reqId'],
        'query': '登录',
        'items': [
          {'sessionId': 'S1', 'title': '一', 'snippet': 'dup'},
          {'sessionId': 'S2', 'title': '二', 'snippet': 'b', 'field': 'thinking'},
        ],
        'hasMore': true,
        'expanded': true,
        'continuation': true,
        'available': true,
        'complete': true,
      });
      final st = work.contentSearch.value;
      expect(st.loadingMore, isFalse);
      expect(st.items.map((e) => e.sessionId), ['S1', 'S2']);
      expect(st.expanded, isTrue);
      expect(st.hasMore, isTrue);
      expect(st.canLoadMore, isFalse, reason: '已取大窗口后 hasMore 只表示需缩小关键词');
    });

    test('clearContentSearch 作废在飞请求', () async {
      final sent = <Map<String, dynamic>>[];
      work.sendSinkForTest = sent.add;
      work.hostCapabilities.value = {'sessionSearch': true};
      work.searchContent('登录');
      await tick();
      final req = searches(sent).single;
      work.clearContentSearch();
      work.feedFrameForTest({
        'type': 'session_search_result',
        'reqId': req['reqId'],
        'query': '登录',
        'items': [
          {'sessionId': 'S1', 'snippet': 'x'},
        ],
        'hasMore': false,
      });
      expect(work.contentSearch.value.active, isFalse);
      expect(work.contentSearch.value.items, isEmpty);
    });
  });

  group('UI: 内容匹配分区', () {
    Future<void> pumpApp(WidgetTester tester) async {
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
      work.hostCapabilities.value = {'sessionSearch': true};
      await tester.pump();
    }

    testWidgets('输入关键词 → 内容分区 + 字段标签 + 高亮 + 点击进入会话', (tester) async {
      final sent = <Map<String, dynamic>>[];
      work.sendSinkForTest = sent.add;
      await pumpApp(tester);

      await tester.enterText(find.byType(TextField).first, '登录');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      final req = searches(sent).single;

      work.feedFrameForTest({
        'type': 'session_search_result',
        'reqId': req['reqId'],
        'query': '登录',
        'items': [
          {
            'sessionId': 'cold-1',
            'title': '登录页崩溃',
            'cwd': 'C:\\demo\\app',
            'snippet': '修复登录页的空指针崩溃',
            'field': 'response',
            'highlights': [
              {'start': 2, 'end': 4},
            ],
          },
        ],
        'hasMore': false,
        'available': true,
        'complete': true,
      });
      await tester.pump();

      expect(find.text('对话内容'), findsOneWidget);
      expect(find.text('回复'), findsOneWidget, reason: 'dsh field → 手机短标签');
      expect(find.textContaining('登录页崩溃'), findsOneWidget);
      expect(find.textContaining('修复登录页'), findsOneWidget);

      await tester.tap(find.textContaining('登录页崩溃').first);
      await tester.pump();
      expect(work.subscribedId.value, 'cold-1');
    });

    testWidgets('旧 host 不渲染内容分区', (tester) async {
      final sent = <Map<String, dynamic>>[];
      work.sendSinkForTest = sent.add;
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
      work.hostCapabilities.value = {};
      await tester.pump();

      await tester.enterText(find.byType(TextField).first, '登录');
      await tester.pump(const Duration(milliseconds: 500));
      expect(searches(sent), isEmpty);
      expect(find.text('对话内容'), findsNothing);
    });

    testWidgets('unavailable → 显示降级提示(而不是静默消失)', (tester) async {
      final sent = <Map<String, dynamic>>[];
      work.sendSinkForTest = sent.add;
      await pumpApp(tester);
      await tester.enterText(find.byType(TextField).first, '登录');
      await tester.pump(const Duration(milliseconds: 500));
      final req = searches(sent).single;
      work.feedFrameForTest({
        'type': 'session_search_result',
        'reqId': req['reqId'],
        'query': '登录',
        'items': const [],
        'hasMore': false,
        'unavailable': true,
      });
      await tester.pump();
      expect(find.text('对话内容'), findsOneWidget);
      expect(find.textContaining('未启用对话内容索引'), findsOneWidget);
      expect(find.text('没有匹配的对话内容'), findsNothing);
    });

    testWidgets('索引构建中(complete=false)→ 显示可能不完整提示', (tester) async {
      final sent = <Map<String, dynamic>>[];
      work.sendSinkForTest = sent.add;
      await pumpApp(tester);
      await tester.enterText(find.byType(TextField).first, '登录');
      await tester.pump(const Duration(milliseconds: 500));
      final req = searches(sent).single;
      work.feedFrameForTest({
        'type': 'session_search_result',
        'reqId': req['reqId'],
        'query': '登录',
        'items': [
          {
            'sessionId': 'S1',
            'title': '登录页崩溃',
            'snippet': '修复登录页',
            'field': 'response',
            'highlights': [
              {'start': 2, 'end': 4},
            ],
          },
        ],
        'hasMore': false,
        'available': true,
        'complete': false,
        'indexState': 'indexing',
      });
      await tester.pump();
      expect(find.textContaining('搜索索引构建中，结果可能不完整'), findsOneWidget);
      expect(find.textContaining('登录页崩溃'), findsOneWidget);
    });

    testWidgets('加载更多:按钮 → 追加结果 → 提示缩小关键词', (tester) async {
      final sent = <Map<String, dynamic>>[];
      work.sendSinkForTest = sent.add;
      await pumpApp(tester);
      await tester.enterText(find.byType(TextField).first, '登录');
      await tester.pump(const Duration(milliseconds: 500));
      final first = searches(sent).single;
      work.feedFrameForTest({
        'type': 'session_search_result',
        'reqId': first['reqId'],
        'query': '登录',
        'items': [
          {
            'sessionId': 'S1',
            'title': '登录页崩溃',
            'snippet': '修复登录页',
            'field': 'response',
            'highlights': [
              {'start': 2, 'end': 4},
            ],
          },
        ],
        'hasMore': true,
        'available': true,
        'complete': true,
      });
      await tester.pump();
      expect(find.text('加载更多'), findsOneWidget);
      await tester.tap(find.text('加载更多'));
      await tester.pump();
      final more = searches(sent).last;
      expect(more['expanded'], isTrue);
      expect(more['seen'], ['S1']);
      expect(more['continuation'], isTrue);
      expect(find.textContaining('正在加载更多'), findsOneWidget);
      work.feedFrameForTest({
        'type': 'session_search_result',
        'reqId': more['reqId'],
        'query': '登录',
        'items': [
          {
            'sessionId': 'S2',
            'title': '另一段会话',
            'cwd': 'C:\\demo\\other',
            'snippet': '登录相关讨论',
            'field': 'thinking',
            'highlights': [
              {'start': 0, 'end': 2},
            ],
          },
        ],
        'hasMore': true,
        'expanded': true,
        'continuation': true,
        'available': true,
        'complete': true,
      });
      await tester.pump();
      expect(find.textContaining('登录页崩溃'), findsOneWidget);
      expect(find.textContaining('另一段会话'), findsOneWidget);
      expect(find.text('思考'), findsOneWidget);
      expect(find.text('加载更多'), findsNothing);
      expect(find.textContaining('已显示 2 个会话，请缩小关键词范围'), findsOneWidget);
    });
  });
}
