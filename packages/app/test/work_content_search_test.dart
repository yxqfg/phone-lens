// 1.2.5 对话内容搜索(host `session_search`)回归。
// store 侧:能力位门禁、<2 字符不发请求、400ms 防抖、结果帧匹配 reqId、
// 旧 host 静默降级、清空。
// UI 侧:内容匹配分区渲染、snippet 关键词高亮、点击命中行进入会话。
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
    test('<2 字符不发请求,状态清空', () async {
      final sent = <Map<String, dynamic>>[];
      work.sendSinkForTest = sent.add;
      work.hostCapabilities.value = {'sessionSearch': true};
      work.searchContent('登');
      await tick();
      expect(searches(sent), isEmpty);
      expect(work.contentSearch.value.active, isFalse);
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

    test('400ms 防抖后发请求,结果帧按 reqId 落 items', () async {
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
          },
        ],
        'hasMore': false,
      });
      final st = work.contentSearch.value;
      expect(st.searching, isFalse);
      expect(st.error, isNull);
      expect(st.items.single.sessionId, 'S1');
      expect(st.items.single.title, '登录页崩溃');
      expect(st.items.single.cwd, 'C:\\demo\\app');
      expect(st.items.single.snippet, '修复登录页的空指针崩溃');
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
    });

    test('unavailable 帧 → 静默降级标记', () async {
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

    testWidgets('输入关键词 → 内容分区 + 高亮 + 点击进入会话', (tester) async {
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
          },
        ],
        'hasMore': false,
      });
      await tester.pump();

      expect(find.text('对话内容'), findsOneWidget);
      expect(find.text('登录页崩溃'), findsOneWidget);
      expect(find.textContaining('修复登录页'), findsOneWidget);

      await tester.tap(find.text('登录页崩溃'));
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
  });
}
