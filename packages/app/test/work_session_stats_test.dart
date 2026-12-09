// 1.2.1 会话统计「上下文」卡:
// - WorkSessionStats 派生口径(上下文占比 / 缓存命中 / 输出速度)与桌面逐条对齐;
// - loadSessionStats 的 ack 解析 / detach 清理 / 旧 host 不 ack 的超时静默;
// - 会话设置第三张卡与点进去的上下文弹层(数据来自 host 原生投影)。
//
// harness 同 work_permission_test:sendSinkForTest 拦截出站帧、
// feedFrameForTest 注入 ack,不依赖 socket。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart' show LensStore;
import 'package:lens_mate/features/work/thinking_depth_bar.dart';
import 'package:lens_mate/features/work/work_screen.dart';
import 'package:lens_mate/features/work/work_store.dart';

void main() {
  group('WorkSessionStats 派生', () {
    test('① 上下文占比:projectedTokens 优先,clamp 100,缺一为 null', () {
      const projected = WorkSessionStats(contextWindow: 128000, pressureTokens: 26400, projectedTokens: 28160);
      expect(projected.usedTokens, 28160, reason: 'projected 含压缩后的 surface 重估,优先于采样值');
      expect(projected.contextPercent, 22);

      const pressureOnly = WorkSessionStats(contextWindow: 128000, pressureTokens: 26400);
      expect(pressureOnly.usedTokens, 26400);
      expect(pressureOnly.contextPercent, 21); // 20.625 → 21

      expect(const WorkSessionStats(contextWindow: 1000, pressureTokens: 5000).contextPercent, 100, reason: '超过容量 clamp 到 100');
      expect(const WorkSessionStats(pressureTokens: 100).contextPercent, isNull, reason: '没有容量就不显示占比');
      expect(const WorkSessionStats(contextWindow: 0, pressureTokens: 100).contextPercent, isNull);
    });

    test('② 缓存命中:整条日志口径;partial 不夸成 100;缺桶为 null', () {
      const s = WorkSessionStats(uncachedInputTokens: 184, cacheReadTokens: 9800, cacheWriteTokens: 16);
      expect(s.cacheHitPercent, 98); // 9800 / 10000

      const full = WorkSessionStats(uncachedInputTokens: 0, cacheReadTokens: 100, cacheWriteTokens: 0);
      expect(full.cacheHitPercent, 100);

      const almost = WorkSessionStats(uncachedInputTokens: 1, cacheReadTokens: 999, cacheWriteTokens: 0);
      expect(almost.cacheHitPercent, 99, reason: '99.9% 不能显示成 100%(桌面同一条铁律)');

      expect(const WorkSessionStats(cacheReadTokens: 5).cacheHitPercent, isNull, reason: '缺计费桶就不猜');
      expect(const WorkSessionStats(uncachedInputTokens: 0, cacheReadTokens: 0, cacheWriteTokens: 0).cacheHitPercent, isNull);
    });

    test('③ 输出速度 = decodeTokens / decodeMs;无计时为 null', () {
      const s = WorkSessionStats(decodeMs: 17500, decodeTokens: 3535);
      expect(s.tokensPerSecond, isNotNull);
      expect(s.tokensPerSecond!, closeTo(202.0, 0.001));
      expect(const WorkSessionStats(decodeMs: 0, decodeTokens: 100).tokensPerSecond, isNull);
      expect(const WorkSessionStats(decodeTokens: 100).tokensPerSecond, isNull);
    });

    test('④ fromJson 只吃非负有限数;isEmpty 覆盖「ack 成功但没数据」', () {
      final s = WorkSessionStats.fromJson({
        'contextWindow': 128000,
        'projectedTokens': 28160,
        'turns': -1,
        'decodeMs': double.infinity,
      });
      expect(s.contextWindow, 128000);
      expect(s.turns, isNull, reason: '负数不是合法计数');
      expect(s.decodeMs, isNull, reason: 'infinity 不是合法毫秒');
      expect(s.isEmpty, isFalse);
      expect(const WorkSessionStats().isEmpty, isTrue);
    });
  });

  group('loadSessionStats', () {
    final work = WorkStore.instance;

    tearDown(() {
      work.sendSinkForTest = null;
      work.detach();
    });

    test('⑤ ack 解析进 sessionStats;detach 清空(会话命名空间)', () async {
      final frames = <Map<String, dynamic>>[];
      work.sendSinkForTest = frames.add;
      work.subscribedId.value = 'S1';
      final fut = work.loadSessionStats();
      expect(frames.single['type'], 'session_stats_req');
      expect(frames.single['sessionId'], 'S1');
      expect(frames.single['reqId'], isNotEmpty);

      work.feedFrameForTest({
        'type': 'work_ack',
        'reqId': frames.single['reqId'],
        'ok': true,
        'data': {
          'contextWindow': 128000,
          'projectedTokens': 28160,
          'uncachedInputTokens': 184,
          'cacheReadTokens': 9800,
          'cacheWriteTokens': 16,
          'decodeMs': 17500,
          'decodeTokens': 3535,
        },
      });
      final s = await fut;
      expect(s, isNotNull);
      expect(work.sessionStats.value?.contextPercent, 22);
      expect(work.sessionStats.value?.cacheHitPercent, 98);

      work.detach();
      expect(work.sessionStats.value, isNull);
    });

    testWidgets('⑥ 旧 host 不 ack:6s 超时返回 null,不写 notifier', (tester) async {
      work.sendSinkForTest = (_) {}; // 静默丢弃(旧 host 对未知类型的行为)
      work.subscribedId.value = 'S1';
      WorkSessionStats? got;
      var done = false;
      work.loadSessionStats().then((v) {
        got = v;
        done = true;
      });
      await tester.pump(const Duration(seconds: 7));
      expect(done, isTrue);
      expect(got, isNull);
      expect(work.sessionStats.value, isNull);
    });
  });

  group('会话设置第三卡与上下文弹层', () {
    final work = WorkStore.instance;
    var statsAvailable = true;

    tearDown(() {
      work.sendSinkForTest = null;
      statsAvailable = true;
      work.detach();
    });

    void autoAck(Map<String, dynamic> frame) {
      switch (frame['type']) {
        case 'session_subscribe':
          // 空快照封口:撤掉加载转圈(无限动画会让 pumpAndSettle 不收敛)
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
            'reqId': frame['reqId'],
          });
          break;
        case 'model_catalog_req':
          work.feedFrameForTest({
            'type': 'work_ack',
            'reqId': frame['reqId'],
            'ok': true,
            'data': {
              'groups': <Map<String, dynamic>>[],
              'current': {'provider': 'p', 'model': 'm'},
            },
          });
          break;
        case 'permission_catalog_req':
          work.feedFrameForTest({
            'type': 'work_ack',
            'reqId': frame['reqId'],
            'ok': true,
            'data': {
              'options': [
                {'value': 'read-only', 'name': '仅可查看'}
              ],
              'current': 'read-only',
            },
          });
          break;
        // 需求5:入口 sheet 会预取子代理;不 ack 会留 6s 超时 Timer 挂在
        // testWidgets 尾部(「Timer is still pending」)。空列表即权威空态。
        case 'work_subagents':
        case 'subagents_req':
          work.feedFrameForTest({
            'type': 'work_ack',
            'reqId': frame['reqId'],
            'ok': true,
            'data': {'subagents': <Map<String, dynamic>>[]},
          });
          break;
        case 'session_stats_req':
          if (!statsAvailable) {
            work.feedFrameForTest({
              'type': 'work_ack',
              'reqId': frame['reqId'],
              'ok': false,
              'reason': '宿主未提供会话统计',
            });
            break;
          }
          work.feedFrameForTest({
            'type': 'work_ack',
            'reqId': frame['reqId'],
            'ok': true,
            'data': {
              'contextWindow': 128000,
              'projectedTokens': 28160,
              'uncachedInputTokens': 184,
              'cacheReadTokens': 9800,
              'cacheWriteTokens': 16,
              'outputTokens': 4320,
              'turns': 6,
              'steps': 11,
              'llmMs': 62000,
              'toolMs': 18000,
              'ttftMs': 3300,
              'ttftSteps': 11,
              'decodeMs': 17500,
              'decodeTokens': 3535,
            },
          });
          break;
      }
    }

    Future<void> pumpChat(
      WidgetTester tester, {
      void Function(Map<String, dynamic> frame)? ack,
    }) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final store = LensStore(await SharedPreferences.getInstance());
      work.sendSinkForTest = ack ?? autoAck;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (c) => MediaQuery(
            data: MediaQuery.of(c).copyWith(disableAnimations: true),
            child: WorkScreen(store: store),
          ),
        ),
      ));
      work.subscribe('S');
      await tester.pump();
      await tester.pump();
    }

    testWidgets('⑦ 三张卡都在;上下文副标题 = 22% · 98% · 202 tok/s', (tester) async {
      await pumpChat(tester);
      await tester.tap(find.byIcon(Icons.tune));
      await tester.pumpAndSettle();

      expect(find.text('会话设置'), findsOneWidget);
      expect(find.text('模型'), findsOneWidget);
      expect(find.text('权限'), findsOneWidget);
      expect(find.text('上下文'), findsOneWidget);
      expect(find.byIcon(Icons.donut_large), findsOneWidget);
      expect(find.text('22% · 98% · 202 tok/s'), findsOneWidget,
          reason: '入口卡直接展示三项紧凑读数(与桌面 pill 同口径)');
    });

    testWidgets('⑧ 点上下文卡 → 二级弹层显示占比条与命中/速度明细', (tester) async {
      await pumpChat(tester);
      await tester.tap(find.byIcon(Icons.tune));
      await tester.pumpAndSettle();
      await tester.tap(find.text('上下文'));
      await tester.pumpAndSettle();

      expect(find.text('22%'), findsOneWidget, reason: '大数字占比');
      expect(find.textContaining('已用 ~28.2K / 128K'), findsOneWidget);
      expect(find.text('缓存命中'), findsOneWidget);
      expect(find.text('98%'), findsOneWidget);
      expect(find.text('缓存读'), findsOneWidget);
      expect(find.text('9.8K'), findsOneWidget);
      expect(find.text('输出速度'), findsOneWidget);
      expect(find.text('202 tok/s'), findsOneWidget);
      expect(find.text('回合 / 步数'), findsOneWidget);
      expect(find.text('6 / 11'), findsOneWidget);
    });

    testWidgets('⑨ 旧 host 无统计:副标题「未获取」,弹层给提示而不是假 0', (tester) async {
      statsAvailable = false;
      await pumpChat(tester);
      await tester.tap(find.byIcon(Icons.tune));
      await tester.pumpAndSettle();
      expect(find.text('未获取'), findsOneWidget);

      await tester.tap(find.text('上下文'));
      await tester.pumpAndSettle();
      expect(find.textContaining('未获取到统计'), findsOneWidget);
      expect(find.text('0%'), findsNothing, reason: '缺数据绝不渲染成 0');
    });

    /// 带思考深度的模型目录(current = 模型 M / High)。
    Map<String, dynamic> effortCatalog() => <String, dynamic>{
      'groups': [
        {
          'id': 'p',
          'name': '提供商 P',
          'models': [
            {
              'id': 'm',
              'name': '模型 M',
              'reasoning': {
                'efforts': [
                  {'id': 'low', 'name': '低'},
                  {'id': 'medium', 'name': '中'},
                  {'id': 'high', 'name': '高'},
                  {'id': 'xhigh', 'name': '超高'},
                  {'id': 'max', 'name': '最大'},
                ],
              },
            },
            {
              'id': 'm2',
              'name': '模型 M2',
              'reasoning': {
                'efforts': [
                  {'id': 'low', 'name': '低'},
                  {'id': 'high', 'name': '高'},
                ],
              },
            },
          ],
        },
      ],
      'current': {'provider': 'p', 'model': 'm', 'reasoningEffort': 'high'},
    };

    testWidgets('⑩ 模型卡标题右侧显示档位 chip;进度条内不再有大字', (tester) async {
      void ack(Map<String, dynamic> frame) {
        if (frame['type'] == 'model_catalog_req') {
          work.feedFrameForTest({
            'type': 'work_ack',
            'reqId': frame['reqId'],
            'ok': true,
            'data': effortCatalog(),
          });
          return;
        }
        autoAck(frame);
      }

      await pumpChat(tester, ack: ack);
      await tester.tap(find.byIcon(Icons.tune));
      await tester.pumpAndSettle();

      expect(find.text('High'), findsOneWidget, reason: 'chip 显示当前档位名');
      expect(find.byType(ThinkingDepthBar), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(ThinkingDepthBar),
          matching: find.byType(Text),
        ),
        findsNothing,
        reason: '轨道内不再画档位大字',
      );
    });

    testWidgets('⑪ 选完模型后重新打开会话设置(不是直接回对话页)', (tester) async {
      void ack(Map<String, dynamic> frame) {
        switch (frame['type']) {
          case 'model_catalog_req':
            work.feedFrameForTest({
              'type': 'work_ack',
              'reqId': frame['reqId'],
              'ok': true,
              'data': effortCatalog(),
            });
            return;
          case 'work_select_model':
            work.feedFrameForTest({
              'type': 'work_ack',
              'reqId': frame['reqId'],
              'ok': true,
              'data': {
                'selected': {
                  'provider': 'p',
                  'model': 'm2',
                  'reasoningEffort': 'high',
                },
              },
            });
            return;
        }
        autoAck(frame);
      }

      await pumpChat(tester, ack: ack);
      await tester.tap(find.byIcon(Icons.tune));
      await tester.pumpAndSettle();
      expect(find.text('会话设置'), findsOneWidget);

      await tester.tap(find.text('模型'));
      await tester.pumpAndSettle();
      expect(find.text('搜索模型 / 提供商'), findsOneWidget, reason: '进入模型弹层');

      await tester.tap(find.text('模型 M2'));
      await tester.pumpAndSettle();

      expect(find.text('搜索模型 / 提供商'), findsNothing, reason: '模型弹层已关闭');
      expect(find.text('会话设置'), findsOneWidget, reason: '选完模型回到会话设置');
      expect(find.text('模型 M2'), findsOneWidget, reason: '副标题已是新模型');
      expect(find.text('High'), findsOneWidget, reason: 'chip 仍在,方便继续调深度');
    });

    testWidgets('⑫ 拖动未松手 chip 实时预览 Max;松手只发一次 work_select_model', (tester) async {
      var selectFrames = 0;
      void ack(Map<String, dynamic> frame) {
        switch (frame['type']) {
          case 'model_catalog_req':
            work.feedFrameForTest({
              'type': 'work_ack',
              'reqId': frame['reqId'],
              'ok': true,
              'data': effortCatalog(),
            });
            return;
          case 'work_select_model':
            selectFrames++;
            work.feedFrameForTest({
              'type': 'work_ack',
              'reqId': frame['reqId'],
              'ok': true,
              'data': {
                'selected': {
                  'provider': 'p',
                  'model': 'm',
                  'reasoningEffort': frame['reasoningEffort'],
                },
              },
            });
            return;
        }
        autoAck(frame);
      }

      await pumpChat(tester, ack: ack);
      await tester.tap(find.byIcon(Icons.tune));
      await tester.pumpAndSettle();
      expect(find.text('High'), findsOneWidget, reason: '当前档位 High(第 3 槽)');

      final rect = tester.getRect(find.byType(ThinkingDepthBar));
      // 6 槽:从 High 槽中心拖到最右槽中心、先不松手 → chip 应立即变成
      // Max(本地预览),不依赖 host ack;拖动中 host 请求必须为 0。
      final g = await tester.startGesture(
        Offset(rect.left + rect.width * 3.5 / 6, rect.center.dy),
      );
      await tester.pump();
      await g.moveTo(
        Offset(rect.left + rect.width * 5.5 / 6, rect.center.dy),
      );
      await tester.pump();
      expect(find.text('Max'), findsOneWidget, reason: '拖动中 chip 已实时预览 Max');
      expect(find.text('High'), findsNothing, reason: 'chip 不再停在旧档位');
      expect(selectFrames, 0, reason: '拖动中零 host 请求');

      await g.up();
      await tester.pumpAndSettle();
      expect(find.text('Max'), findsOneWidget, reason: '松手确认后仍是 Max');
      expect(selectFrames, 1, reason: '一次拖动只提交一次');
    });
  });
}
