// 1.2.7 会话改名：长按会话行 → 改名框 → work_rename_session。
// - store 契约：发送帧形状 / 乐观更新 / ack 标题校准 / 失败与超时回滚；
// - UI 契约：长按弹框、取消不发帧、空名禁用保存、保存成功后标题更新。
// harness 同 work_workspace_rename_test：不起真实 socket（sendSinkForTest
// 驱动），LensStore 用 SharedPreferences mock。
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

  WorkSessionRow row(
    String id,
    String? title, {
    String cwd = 'C:/proj',
    bool running = false,
  }) =>
      WorkSessionRow(
        sessionId: id,
        title: title,
        cwd: cwd,
        updatedAt: 1,
        running: running,
      );

  Future<LensStore> pumpApp(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final store = LensStore(await SharedPreferences.getInstance());
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (c) => MediaQuery(
          data: MediaQuery.of(c).copyWith(disableAnimations: true),
          child: WorkScreen(store: store),
        ),
      ),
    ));
    return store;
  }

  group('WorkStore.renameSession', () {
    test('发 work_rename_session + 乐观更新 + ack 标题校准', () async {
      final frames = <Map<String, dynamic>>[];
      work.sendSinkForTest = frames.add;
      work.sessions.value = [row('S1', '旧标题')];

      final fut = work.renameSession('S1', '  新标题  ');
      // 发送与乐观更新都在第一个 await 之前同步完成
      expect(frames, hasLength(1));
      final frame = frames.single;
      expect(frame['type'], 'work_rename_session');
      expect(frame['sessionId'], 'S1');
      expect(frame['title'], '新标题', reason: '发送前必须 trim');
      expect(frame['reqId'], isA<String>());
      expect(work.sessions.value.single.title, '新标题',
          reason: '会话行应立即翻新');

      work.feedFrameForTest({
        'type': 'work_ack',
        'reqId': frame['reqId'],
        'ok': true,
        'data': {'sessionId': 'S1', 'title': '服务端标题'},
      });
      expect(await fut, isNull);
      expect(work.sessions.value.single.title, '服务端标题',
          reason: '以 host 回显为准');
    });

    test('ack 失败 → 回滚旧标题并返回 host reason', () async {
      final frames = <Map<String, dynamic>>[];
      work.sendSinkForTest = frames.add;
      work.sessions.value = [row('S1', '旧标题')];

      final fut = work.renameSession('S1', '新标题');
      work.feedFrameForTest({
        'type': 'work_ack',
        'reqId': frames.single['reqId'],
        'ok': false,
        'reason': '会话名称不能为空',
      });
      expect(await fut, '会话名称不能为空');
      expect(work.sessions.value.single.title, '旧标题');
    });

    test('超时 → 回滚旧标题并提示升级插件', () async {
      final frames = <Map<String, dynamic>>[];
      work.sendSinkForTest = frames.add;
      work.sessions.value = [row('S1', '旧标题')];

      final err = await work.renameSession('S1', '新标题',
          timeout: const Duration(milliseconds: 20));
      expect(err, contains('升级插件'), reason: '旧 host 静默丢弃未知帧的兜底文案');
      expect(work.sessions.value.single.title, '旧标题');
    });

    test('空名 / 不存在的会话在本地直接拒绝，不发帧', () async {
      final frames = <Map<String, dynamic>>[];
      work.sendSinkForTest = frames.add;
      work.sessions.value = [row('S1', '旧标题')];

      expect(await work.renameSession('S1', '   '), '会话名称不能为空');
      expect(await work.renameSession('missing', '新标题'), '会话不存在');
      expect(frames, isEmpty);
    });

    test('未命名会话（title=null）可以设置首个标题', () async {
      final frames = <Map<String, dynamic>>[];
      work.sendSinkForTest = frames.add;
      work.sessions.value = [row('S1', null)];

      final fut = work.renameSession('S1', '第一个标题');
      expect(work.sessions.value.single.title, '第一个标题');
      work.feedFrameForTest({
        'type': 'work_ack',
        'reqId': frames.single['reqId'],
        'ok': true,
        'data': {'sessionId': 'S1', 'title': '第一个标题'},
      });
      expect(await fut, isNull);
      expect(work.sessions.value.single.title, '第一个标题');
    });
  });

  group('会话改名 UI', () {
    testWidgets('长按会话行弹框：保存后发帧并更新标题', (tester) async {
      final frames = <Map<String, dynamic>>[];
      await pumpApp(tester);
      // 分组默认折叠（仅 running 的组自动展开）——无 registry 桶的会话落在
      // 「未分组」伪组，显式展开它才能长按会话行。
      work.setGroupExpanded(WorkStore.ungroupedGroupKey, true);
      work.sendSinkForTest = (frame) {
        frames.add(frame);
        if (frame['type'] == 'work_rename_session') {
          work.feedFrameForTest({
            'type': 'work_ack',
            'reqId': frame['reqId'],
            'ok': true,
            'data': {'sessionId': frame['sessionId'], 'title': frame['title']},
          });
        }
      };
      work.sessions.value = [row('S1', '旧标题')];
      await tester.pumpAndSettle();

      await tester.longPress(find.text('旧标题'));
      await tester.pumpAndSettle();
      expect(find.text('重命名会话'), findsOneWidget);

      await tester.enterText(find.byType(TextField).last, '新标题');
      await tester.pump();
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();

      final renames =
          frames.where((f) => f['type'] == 'work_rename_session').toList();
      expect(renames, hasLength(1));
      expect(renames.single['sessionId'], 'S1');
      expect(renames.single['title'], '新标题');
      expect(find.text('重命名会话'), findsNothing, reason: '成功后关闭对话框');
      expect(find.text('新标题'), findsOneWidget, reason: '会话行标题已更新');
    });

    testWidgets('取消不发帧', (tester) async {
      final frames = <Map<String, dynamic>>[];
      await pumpApp(tester);
      // 分组默认折叠（仅 running 的组自动展开）——无 registry 桶的会话落在
      // 「未分组」伪组，显式展开它才能长按会话行。
      work.setGroupExpanded(WorkStore.ungroupedGroupKey, true);
      work.sendSinkForTest = frames.add;
      work.sessions.value = [row('S1', '旧标题')];
      await tester.pumpAndSettle();

      await tester.longPress(find.text('旧标题'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      expect(
        frames.where((f) => f['type'] == 'work_rename_session'),
        isEmpty,
      );
      expect(find.text('旧标题'), findsOneWidget);
    });

    testWidgets('空名禁用保存并内联提示', (tester) async {
      await pumpApp(tester);
      // 分组默认折叠（仅 running 的组自动展开）——无 registry 桶的会话落在
      // 「未分组」伪组，显式展开它才能长按会话行。
      work.setGroupExpanded(WorkStore.ungroupedGroupKey, true);
      work.sendSinkForTest = (_) {};
      work.sessions.value = [row('S1', '旧标题')];
      await tester.pumpAndSettle();

      await tester.longPress(find.text('旧标题'));
      await tester.pumpAndSettle();

      FilledButton saveButton() => tester.widget<FilledButton>(
            find.widgetWithText(FilledButton, '保存'),
          );

      await tester.enterText(find.byType(TextField).last, '');
      await tester.pump();
      expect(saveButton().onPressed, isNull);
      expect(find.text('会话名称不能为空'), findsOneWidget);
    });
  });
}
