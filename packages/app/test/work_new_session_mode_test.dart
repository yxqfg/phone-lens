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

  WorkWorkspaceRow workspace(String id, String path, [String? title]) =>
      WorkWorkspaceRow(workspaceId: id, path: path, title: title);

  Future<LensStore> pumpApp(
    WidgetTester tester, {
    Map<String, Object> seed = const {},
    List<Map<String, dynamic>>? frames,
    Map<String, dynamic> createAck = const {'sessionId': 'new-session'},
  }) async {
    SharedPreferences.setMockInitialValues(Map<String, Object>.from(seed));
    final store = LensStore(await SharedPreferences.getInstance());
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: true),
            child: WorkScreen(store: store),
          ),
        ),
      ),
    );
    work.workspaces.value = [workspace('ws1', 'C:/demo', '演示项目')];
    work.sendSinkForTest = (frame) {
      frames?.add(frame);
      if (frame['type'] == 'session_create') {
        work.feedFrameForTest({
          'type': 'work_ack',
          'reqId': frame['reqId'],
          'ok': true,
          'data': createAck,
        });
      }
    };
    await tester.pump();
    return store;
  }

  Finder plusButton() => find.byTooltip('在此工作区新建对话');

  testWidgets('ask 默认：点加号先弹四模式，选择前不发送创建请求', (tester) async {
    final frames = <Map<String, dynamic>>[];
    final store = await pumpApp(tester, frames: frames);
    expect(store.workNewSessionMode, LensStore.workNewSessionAsk);

    await tester.tap(plusButton());
    await tester.pumpAndSettle();
    expect(find.text('选择模式'), findsOneWidget);
    for (final name in ['标准模式', 'PTC模式', '极简模式', '创造模式']) {
      expect(find.text(name), findsOneWidget);
    }
    expect(frames, isEmpty);

    await tester.tap(find.text('PTC模式'));
    await tester.pumpAndSettle();
    final create = frames.singleWhere(
      (frame) => frame['type'] == 'session_create',
    );
    expect(create['cwd'], 'C:/demo');
    expect(create['preset'], 'ptc');
    expect(work.subscribedId.value, 'new-session');
  });

  testWidgets('direct：点加号不弹模式，发送保存的默认 preset', (tester) async {
    final frames = <Map<String, dynamic>>[];
    await pumpApp(
      tester,
      seed: {
        'lens.workNewSessionMode': 'direct',
        'lens.workDefaultPreset': 'cordis',
      },
      frames: frames,
    );

    await tester.tap(plusButton());
    await tester.pumpAndSettle();
    expect(find.text('选择模式'), findsNothing);
    final create = frames.singleWhere(
      (frame) => frame['type'] == 'session_create',
    );
    expect(create['preset'], 'cordis');
    expect(work.subscribedId.value, 'new-session');
  });

  testWidgets('旧宿主无模式回显：非标准默认模式给出未应用提示', (tester) async {
    await pumpApp(
      tester,
      seed: {
        'lens.workNewSessionMode': 'direct',
        'lens.workDefaultPreset': 'minimal',
      },
    );

    await tester.tap(plusButton());
    await tester.pumpAndSettle();
    expect(find.text('选择模式'), findsNothing);
    expect(work.sessionPreset.value, isNull);
  });

  testWidgets('宿主回退到另一模式：明确提示实际使用的模式', (tester) async {
    await pumpApp(
      tester,
      seed: {
        'lens.workNewSessionMode': 'direct',
        'lens.workDefaultPreset': 'cordis',
      },
      createAck: const {'sessionId': 'new-session', 'preset': 'standard'},
    );

    await tester.tap(plusButton());
    await tester.pumpAndSettle();
    expect(find.text('选择模式'), findsNothing);
    expect(work.sessionPreset.value, 'standard');
  });

  testWidgets('取消模式选择不发送创建请求', (tester) async {
    final frames = <Map<String, dynamic>>[];
    await pumpApp(tester, frames: frames);

    await tester.tap(plusButton());
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();
    expect(frames, isEmpty);
    expect(work.subscribedId.value, isNull);
  });
}
