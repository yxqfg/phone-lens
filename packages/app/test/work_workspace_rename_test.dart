// 工作区改名（2026-11-30 需求3）：长按组头 → 改名框 → work_rename_workspace。
// - store 契约：发送帧形状 / 乐观更新 / ack 校准 / 失败与超时回滚；
// - UI 契约：长按弹框、取消不发帧、空名与重名禁用保存、保存成功后标题更新、
//   未分组伪组不弹框。
// harness 同 work_interaction_test：不起真实 socket（sendSinkForTest 驱动），
// LensStore 用 SharedPreferences mock。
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

  WorkWorkspaceRow ws(String id, String path, [String? title]) =>
      WorkWorkspaceRow(workspaceId: id, path: path, title: title);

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

  group('WorkStore.renameWorkspace', () {
    test('发 work_rename_workspace + 乐观更新 + ack 标题校准', () async {
      final frames = <Map<String, dynamic>>[];
      work.sendSinkForTest = frames.add;
      work.workspaces.value = [ws('ws1', 'C:/a', '旧名')];

      final fut = work.renameWorkspace('ws1', '  新名  ');
      // 发送与乐观更新都在第一个 await 之前同步完成
      expect(frames, hasLength(1));
      final frame = frames.single;
      expect(frame['type'], 'work_rename_workspace');
      expect(frame['workspaceId'], 'ws1');
      expect(frame['title'], '新名', reason: '发送前必须 trim');
      expect(frame['reqId'], isA<String>());
      expect(work.workspaces.value.single.title, '新名', reason: '组头应立即翻新');

      work.feedFrameForTest({
        'type': 'work_ack',
        'reqId': frame['reqId'],
        'ok': true,
        'data': {'workspaceId': 'ws1', 'title': '服务端名'},
      });
      expect(await fut, isNull);
      expect(work.workspaces.value.single.title, '服务端名', reason: '以 host 回显为准');
    });

    test('ack 失败 → 回滚旧标题并返回 host reason', () async {
      final frames = <Map<String, dynamic>>[];
      work.sendSinkForTest = frames.add;
      work.workspaces.value = [ws('ws1', 'C:/a', '旧名')];

      final fut = work.renameWorkspace('ws1', '新名');
      work.feedFrameForTest({
        'type': 'work_ack',
        'reqId': frames.single['reqId'],
        'ok': false,
        'reason': '已存在名为“新名”的工作区。',
      });
      expect(await fut, '已存在名为“新名”的工作区。');
      expect(work.workspaces.value.single.title, '旧名');
    });

    test('超时 → 回滚旧标题并提示升级插件', () async {
      final frames = <Map<String, dynamic>>[];
      work.sendSinkForTest = frames.add;
      work.workspaces.value = [ws('ws1', 'C:/a', '旧名')];

      final err = await work.renameWorkspace('ws1', '新名',
          timeout: const Duration(milliseconds: 20));
      expect(err, contains('升级插件'), reason: '旧 host 静默丢弃未知帧的兜底文案');
      expect(work.workspaces.value.single.title, '旧名');
    });

    test('空名 / 不存在的工作区在本地直接拒绝，不发帧', () async {
      final frames = <Map<String, dynamic>>[];
      work.sendSinkForTest = frames.add;
      work.workspaces.value = [ws('ws1', 'C:/a', '旧名')];

      expect(await work.renameWorkspace('ws1', '   '), '工作区名称不能为空');
      expect(await work.renameWorkspace('missing', '新名'), '工作区不存在');
      expect(frames, isEmpty);
    });
  });

  group('工作区改名 UI', () {
    testWidgets('长按组头弹框：全选旧名，保存后发帧并更新标题', (tester) async {
      final frames = <Map<String, dynamic>>[];
      await pumpApp(tester);
      work.sendSinkForTest = (frame) {
        frames.add(frame);
        if (frame['type'] == 'work_rename_workspace') {
          work.feedFrameForTest({
            'type': 'work_ack',
            'reqId': frame['reqId'],
            'ok': true,
            'data': {'workspaceId': frame['workspaceId'], 'title': frame['title']},
          });
        }
      };
      work.workspaces.value = [ws('ws1', 'C:/proj', '旧名')];
      await tester.pumpAndSettle();

      await tester.longPress(find.text('旧名'));
      await tester.pumpAndSettle();
      expect(find.text('重命名工作区'), findsOneWidget);

      await tester.enterText(find.byType(TextField).last, '新名');
      await tester.pump();
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();

      final renames = frames.where((f) => f['type'] == 'work_rename_workspace').toList();
      expect(renames, hasLength(1));
      expect(renames.single['workspaceId'], 'ws1');
      expect(renames.single['title'], '新名');
      expect(find.text('重命名工作区'), findsNothing, reason: '成功后关闭对话框');
      expect(find.text('新名'), findsOneWidget, reason: '组头标题已更新');
    });

    testWidgets('取消不发帧', (tester) async {
      final frames = <Map<String, dynamic>>[];
      await pumpApp(tester);
      work.sendSinkForTest = frames.add;
      work.workspaces.value = [ws('ws1', 'C:/proj', '旧名')];
      await tester.pumpAndSettle();

      await tester.longPress(find.text('旧名'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      expect(frames.where((f) => f['type'] == 'work_rename_workspace'), isEmpty);
      expect(find.text('旧名'), findsOneWidget);
    });

    testWidgets('空名与重名禁用保存并内联提示', (tester) async {
      await pumpApp(tester);
      work.sendSinkForTest = (_) {};
      work.workspaces.value = [ws('ws1', 'C:/a', '甲'), ws('ws2', 'C:/b', '乙')];
      await tester.pumpAndSettle();

      await tester.longPress(find.text('甲'));
      await tester.pumpAndSettle();

      FilledButton saveButton() =>
          tester.widget<FilledButton>(find.widgetWithText(FilledButton, '保存'));

      await tester.enterText(find.byType(TextField).last, '');
      await tester.pump();
      expect(saveButton().onPressed, isNull);
      expect(find.text('工作区名称不能为空'), findsOneWidget);

      await tester.enterText(find.byType(TextField).last, '乙');
      await tester.pump();
      expect(saveButton().onPressed, isNull);
      expect(find.text('已存在名为“乙”的工作区。'), findsOneWidget);
    });

    testWidgets('未分组伪组长按不弹改名框', (tester) async {
      await pumpApp(tester);
      work.sendSinkForTest = (_) {};
      work.sessions.value = [
        WorkSessionRow(sessionId: 'S1', cwd: 'D:/bare/proj', updatedAt: 1),
      ];
      await tester.pumpAndSettle();

      await tester.longPress(find.text('未分组'));
      await tester.pumpAndSettle();

      expect(find.text('重命名工作区'), findsNothing);
      expect(find.text('未分组不能重命名'), findsOneWidget);
    });
  });
}
