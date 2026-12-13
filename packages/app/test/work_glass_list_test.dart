// 全局毛玻璃 D 批（2026-12-11）：工作页会话列表 + 会话内气泡/折叠栏玻璃化。
//
// 覆盖：
// 1. 会话列表恢复普通样式（壁纸/玻璃只在会话页内，不进会话列表）；
// 2. 会话内：user 气泡有 flat 玻璃壳、assistant 正文去框，均在 ListView
//    子树内；列表内没有任何实时模糊（GlassBackdropGroup 已删，2026-12-12）；
// 3. 折叠栏（turnGroup）：work-group-glass 存在、走 flat 面；
// 4. 毛玻璃总开关关闭：气泡回退实色（无 AdaptiveGlass）、页面照常渲染。
//
// pump 基建沿用 work_tail_marquee_test / work_glass_global_test：
// WorkStore.instance + SharedPreferences mock + disableAnimations。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart'
    show AdaptiveGlass, GlassBackdropGroup;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart' show LensStore;
import 'package:lens_mate/features/work/work_screen.dart';
import 'package:lens_mate/features/work/work_store.dart';
import 'package:lens_mate/ui/theme_tokens.dart';

void main() {
  final work = WorkStore.instance;

  const userGlassKey = ValueKey('work-bubble-glass-user');
  const assistantGlassKey = ValueKey('work-bubble-glass-assistant');
  const groupGlassKey = ValueKey('work-group-glass');

  tearDown(() {
    work.sendSinkForTest = null;
    work.streamingText.value = '';
    work.streamingReasoning.value = '';
    work.processTail.value = '';
    work.agentRunning.value = false;
    work.detach();
  });

  Map<String, dynamic> userEvent(int seq, String text, String rpcId) => {
        'type': 'user/message',
        'seq': seq,
        'time': 1700000000000 + seq,
        'data': {
          'content': [
            {'type': 'text', 'text': text}
          ],
          'source': {'kind': 'user', 'rpcId': rpcId},
          'role': 'user',
          'id': rpcId,
        },
      };

  void ingest(int seq, String type, Map<String, dynamic> data) => work
      .debugIngestEventForTest({
        'type': type,
        'seq': seq,
        'time': 1700000000000 + seq,
        'data': data,
      });

  /// 一轮完整会话：user → turn/start → assistant/message → turn/end。
  /// turn/end 把答案提升成组外 assistant 气泡（与真机语义一致）。
  void injectCompletedTurn() {
    work.debugIngestEventForTest(userEvent(0, '这是用户消息', 'r0'));
    ingest(1, 'turn/start', {'turn': 1});
    ingest(2, 'assistant/message', {
      'message': {
        'content': [
          {'type': 'text', 'text': '这是助手回复正文'}
        ]
      },
      'turn': 1,
    });
    ingest(3, 'turn/end', {
      'turn': 1,
      'reason': {'kind': 'completed'}
    });
  }

  Future<LensStore> pumpApp(
    WidgetTester tester, {
    Map<String, Object> prefs = const {},
  }) async {
    SharedPreferences.setMockInitialValues(Map<String, Object>.from(prefs));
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
    return store;
  }

  // ── 会话列表 ───────────────────────────────────────────────────────────────

  testWidgets('会话列表：恢复普通样式（壁纸/玻璃只在会话页内）', (tester) async {
    await pumpApp(tester);
    await tester.pump();

    final ctx = tester.element(find.byType(Scaffold).first);
    final scaffold = tester.widget<Scaffold>(find.byType(Scaffold).first);
    expect(scaffold.backgroundColor, PLColors.of(ctx).scaffoldBg);

    expect(find.byType(AppBar), findsOneWidget);
    expect(find.byType(RefreshIndicator), findsOneWidget);
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.decoration?.fillColor, PLColors.of(ctx).containerBg,
        reason: '搜索框恢复原来的实色填充');

    expect(tester.takeException(), isNull);
  });

  // ── 会话内气泡 ─────────────────────────────────────────────────────────────

  testWidgets('会话内：user 气泡 flat 玻璃、assistant 正文去框，列表内无实时模糊', (tester) async {
    await pumpApp(tester);
    work.subscribe('S');
    await tester.pump();
    injectCompletedTurn();
    await tester.pumpAndSettle();

    expect(find.text('这是用户消息'), findsOneWidget);
    expect(find.text('这是助手回复正文'), findsOneWidget);

    final userGlass = find.byKey(userGlassKey);
    final assistantGlass = find.byKey(assistantGlassKey);
    expect(userGlass, findsOneWidget);
    expect(assistantGlass, findsOneWidget);

    // 气泡玻璃位于 ListView 子树内（装饰只在列表行上，不是浮层）。
    expect(
      find.descendant(of: find.byType(ListView), matching: userGlass),
      findsOneWidget,
    );
    expect(
      find.descendant(of: find.byType(ListView), matching: assistantGlass),
      findsOneWidget,
    );

    // 毛玻璃开启 → user 气泡用 flat 玻璃质感（无 BackdropFilter）。
    expect(
      find.descendant(of: userGlass, matching: find.byType(AdaptiveGlass)),
      findsNothing,
    );
    expect(
      find.descendant(of: assistantGlass, matching: find.byType(AdaptiveGlass)),
      findsNothing,
    );

    // 2026-12-12：模型正文字去掉框——assistant 正文节点下没有任何带底色
    // 的 DecoratedBox/半透明 Container（纯文字叠背景）；user 气泡仍保留壳。
    final assistantDeco = find.descendant(
      of: assistantGlass,
      matching: find.byWidgetPredicate(
        (w) =>
            w is DecoratedBox && w.decoration is BoxDecoration &&
            (w.decoration as BoxDecoration).color != null,
      ),
    );
    expect(assistantDeco, findsNothing,
        reason: '模型正文不再有半透明底色框（复制/分叉按钮仍在正文后）');
    expect(find.byIcon(Icons.copy_outlined), findsWidgets,
        reason: '复制副按钮保留');

    // 2026-12-12：列表内所有卡片都走 flat 面（无 BackdropFilter），原先包
    // 列表的 GlassBackdropGroup 已是空壳并被删除。这里反向断言，防止以后
    // 误把实时 blur 加回滚动列表。
    expect(
      find.descendant(
        of: find.byType(ListView),
        matching: find.byType(GlassBackdropGroup),
      ),
      findsNothing,
      reason: '滚动列表内不得再有 backdrop 共享组（成员已全是 flat 面）',
    );

    expect(tester.takeException(), isNull);
  });

  // ── 折叠栏 ─────────────────────────────────────────────────────────────────

  testWidgets('折叠栏：执行中 turnGroup 有玻璃壳且在列表组内', (tester) async {
    await pumpApp(tester);
    work.subscribe('S');
    await tester.pump();

    ingest(100, 'turn/start', {'turn': 1});
    await tester.pumpAndSettle();
    expect(find.text('执行中…'), findsOneWidget, reason: '前置：折叠组已渲染');

    final groupGlass = find.byKey(groupGlassKey);
    expect(groupGlass, findsOneWidget);
    expect(
      find.descendant(of: find.byType(ListView), matching: groupGlass),
      findsOneWidget,
      reason: '折叠栏是列表内容',
    );
    expect(
      find.descendant(of: groupGlass, matching: find.byType(AdaptiveGlass)),
      findsNothing,
      reason: '折叠栏用 flat 玻璃质感（列表内容不做实时 blur）',
    );
    expect(
      find.descendant(
        of: find.byType(ListView),
        matching: find.byType(GlassBackdropGroup),
      ),
      findsNothing,
      reason: '折叠栏在列表内，不得再有 backdrop 共享组',
    );

    // 组头折叠/展开逻辑原样：点击组头仍能切换（无详情时 onTap 为 null，
    // 这里只确认组头文案/图标仍在，不制造不存在的可点路径）。
    expect(find.byIcon(Icons.autorenew), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  // ── 总开关关闭：实色回退 ───────────────────────────────────────────────────

  testWidgets('毛玻璃关闭：气泡回退实色、列表照常渲染', (tester) async {
    await pumpApp(tester, prefs: {'lens.workGlassDock': false});
    work.subscribe('S');
    await tester.pump();
    injectCompletedTurn();
    await tester.pumpAndSettle();

    final userGlass = find.byKey(userGlassKey);
    final assistantGlass = find.byKey(assistantGlassKey);
    expect(userGlass, findsOneWidget, reason: '回退壳仍在，只是换回实色卡');
    expect(assistantGlass, findsOneWidget);
    expect(
      find.descendant(of: userGlass, matching: find.byType(AdaptiveGlass)),
      findsNothing,
      reason: '总开关关闭时气泡不得再有玻璃面',
    );
    expect(
      find.descendant(of: assistantGlass, matching: find.byType(AdaptiveGlass)),
      findsNothing,
    );

    // 回退外壳是 bubbleBg 实色 DecoratedBox（不是透明洞）。
    final ctx = tester.element(userGlass);
    final bubbleBg = PLColors.of(ctx).bubbleBg;
    final deco = tester.widget<DecoratedBox>(
      find
          .descendant(of: userGlass, matching: find.byType(DecoratedBox))
          .first,
    );
    expect((deco.decoration as BoxDecoration).color, bubbleBg);

    // 会话列表页不含壁纸/玻璃，页面无异常。
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
