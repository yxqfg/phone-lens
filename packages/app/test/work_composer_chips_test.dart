// 1.2.1 composer 原子 chip:选中的 / 命令与 @ 引用不再作为普通字符混进正文,
// 而是前置成整块 chip(在输入框最前、光标进不去、只能整块删),发送时按
// 「命令 → 引用 → 正文」拼回原文。
//
// harness 同 work_command_bubble_test:send() 有 isConnected 守卫,所以本地
// 回环起一个只做 websocket 握手的 HttpServer,attach 后轮询探针等链路可用;
// 业务帧全部走 sendSinkForTest / feedFrameForTest 测试缝。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
// 相册超选兜底测试要替换 ImagePickerPlatform 单例;它是 image_picker 的
// 传递依赖,这里只为测试替身直接 import,不新增运行时依赖。
// ignore: depend_on_referenced_packages
import 'package:image_picker_platform_interface/image_picker_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart' show LensStore;
import 'package:lens_mate/core/global_link.dart' show homeTab, pendingWorkCapture;
import 'package:lens_mate/features/camera/crop_screen.dart' show CropScreen;
import 'package:lens_mate/features/work/work_screen.dart';
import 'package:lens_mate/features/work/work_store.dart';

/// 假相册:无视 `limit` 返回预置张数(模拟 iOS/部分 ROM 的真实行为),
/// 用来验证 [_ChatViewState._pickFromGallery] 的循环硬截断。
class _GalleryPicker extends ImagePickerPlatform {
  _GalleryPicker(this.files);
  final List<XFile> files;
  MultiImagePickerOptions? lastOptions;

  @override
  Future<List<XFile>> getMultiImageWithOptions({
    MultiImagePickerOptions options = const MultiImagePickerOptions(),
  }) async {
    lastOptions = options;
    return files;
  }
}

void main() {
  final work = WorkStore.instance;
  final frames = <Map<String, dynamic>>[];
  HttpServer? wsServer;
  // 可配置的 host 应答(1.2.0 回归:残缺目录 / 冷会话降级 / ack 失败)
  var hostCommands = <String>['compact'];
  // 1.2.3:host 在 commands_list 里声明的 inputMode(standalone/parameter/…)
  var hostCommandModes = <String, String>{};
  // 1.2.3 拆分/拦截:前 N 个 work_send 直接失败(可带 host 的 commandPlan)
  var failSends = 0;
  Map<String, dynamic>? nextSendPlan;
  // 技能目录:与 commands 同一条 ack(data.skills)。null = 旧 host(无该键);
  // skillsError 非空 = host 暂时读不到(不能当权威空缓存)。
  List<Map<String, dynamic>>? hostSkills = const [
    {'kind': 'skill', 'name': 'code-review', 'description': '审查改动', 'modelInvocable': true},
    {'kind': 'skill', 'name': 'english-phrase', 'description': '英语笔记本', 'modelInvocable': false},
  ];
  String? hostSkillsError;
  var mentionDegraded = false;
  var mentionFails = false;

  setUpAll(() async {
    wsServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    wsServer!.listen((req) async {
      try {
        if (WebSocketTransformer.isUpgradeRequest(req)) {
          final ws = await WebSocketTransformer.upgrade(req); // 握手后保持连接
          ws.listen((_) {});
        } else {
          req.response.statusCode = 404;
          await req.response.close();
        }
      } catch (_) {
        // 单个升级失败不影响用例(tearDownAll force close 兜底)
      }
    });
  });

  tearDownAll(() async {
    await wsServer?.close(force: true);
  });

  tearDown(() {
    work.sendSinkForTest = null;
    frames.clear();
    hostCommands = ['compact'];
    hostCommandModes = <String, String>{};
    failSends = 0;
    nextSendPlan = null;
    hostSkills = const [
      {'kind': 'skill', 'name': 'code-review', 'description': '审查改动', 'modelInvocable': true},
      {'kind': 'skill', 'name': 'english-phrase', 'description': '英语笔记本', 'modelInvocable': false},
    ];
    hostSkillsError = null;
    mentionDegraded = false;
    mentionFails = false;
    pendingWorkCapture.value = null;
    homeTab.value = 0;
    work.detach();
  });

  /// 自动应答器:命令目录 / mention 候选 / 发送 ack 全部即时回。
  void autoAck(Map<String, dynamic> frame) {
    frames.add(frame);
    switch (frame['type']) {
      case 'commands_list':
        work.feedFrameForTest({
          'type': 'work_ack',
          'reqId': frame['reqId'],
          'ok': true,
          'data': {
            'commands': [
              for (final name in hostCommands)
                {
                  'name': name,
                  'description': '$name 说明',
                  'aliases': <String>[],
                  'attachments': false,
                  if (hostCommandModes[name] != null) 'inputMode': hostCommandModes[name],
                },
            ],
            if (hostSkills != null) 'skills': hostSkills,
            if (hostSkillsError != null) 'skillsError': hostSkillsError,
          },
        });
        break;
      case 'mention_query':
        if (mentionFails) {
          work.feedFrameForTest({
            'type': 'work_ack',
            'reqId': frame['reqId'],
            'ok': false,
            'reason': '尚未连接该会话(请先进入会话)',
          });
          break;
        }
        work.feedFrameForTest({
          'type': 'work_ack',
          'reqId': frame['reqId'],
          'ok': true,
          'data': {
            'files': [
              {'path': 'lib/main.dart', 'kind': 'file'},
              {'path': 'lib', 'kind': 'directory'},
            ],
            'sessions': <Map<String, dynamic>>[],
            if (mentionDegraded) 'degraded': 'no-agent',
          },
        });
        break;
      case 'work_send':
        if (failSends > 0) {
          failSends--;
          work.feedFrameForTest({
            'type': 'work_ack',
            'reqId': frame['reqId'],
            'ok': false,
            'reason': '发送失败',
            'data': {
              'requestId': frame['requestId'],
              if (nextSendPlan != null) 'commandPlan': nextSendPlan,
            },
          });
          nextSendPlan = null;
          break;
        }
        work.feedFrameForTest({
          'type': 'work_ack',
          'reqId': frame['reqId'],
          'ok': true,
          'data': {'requestId': frame['requestId']},
        });
        break;
    }
  }

  Future<void> pumpChat(
    WidgetTester tester, {
    Size? surfaceSize,
    EdgeInsets viewInsets = EdgeInsets.zero,
  }) async {
    if (surfaceSize != null) {
      tester.view.physicalSize = surfaceSize;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
    }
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
      // 探针:send('/__probe__') 返回 null = 握手完成且守卫通过;探针行随即
      // abandon 还原现场(同 work_command_bubble_test 的 attachAndAwaitLink)。
      for (var i = 0; i < 200; i++) {
        final r = await work.send('/__probe__');
        if (r == null) {
          final row = work.items.value.firstWhere((it) => it.kind == 'command' && it.text == '/__probe__');
          work.abandonSend(row);
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final subs = frames.where((f) => f['type'] == 'session_subscribe').toList();
      if (subs.isNotEmpty) subReq = subs.last['reqId'] as String?;
    });
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (c) => MediaQuery(
          // 光标无限 repeat 动画会让 pumpAndSettle 不收敛(同 iteration_ui_test)
          data: MediaQuery.of(c).copyWith(
            disableAnimations: true,
            viewInsets: viewInsets,
          ),
          child: WorkScreen(store: store),
        ),
      ),
    ));
    await tester.pump();
    // 空快照封口:撤掉「电脑端正在读取会话」加载态——加载转圈是无限动画,
    // 不喂快照的话后面每个 pumpAndSettle 都会超时。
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

  /// 输入框最前的原子 chip(私有类,按 runtimeType 观测)。
  Finder chips() => find.byWidgetPredicate((w) => w.runtimeType.toString() == '_ComposerTokenChip');

  Finder field() => find.byType(TextField).first;

  String fieldText(WidgetTester tester) => tester.widget<TextField>(field()).controller!.text;

  Future<void> pickCommand(WidgetTester tester) async {
    await tester.enterText(field(), '/com');
    await tester.pump(); // controller listener → 弹面板
    await tester.pump(); // commands_list ack 注入后的 setState
    expect(find.widgetWithText(ListTile, '/compact'), findsOneWidget, reason: '命令目录应从 host ack 渲染');
    await tester.tap(find.widgetWithText(ListTile, '/compact'));
    await tester.pumpAndSettle();
  }

  Future<void> pickCommandNamed(WidgetTester tester, String query, String name) async {
    await tester.enterText(field(), query);
    await tester.pump();
    await tester.pump();
    expect(find.widgetWithText(ListTile, '/$name'), findsOneWidget, reason: '命令目录应渲染 /$name');
    await tester.tap(find.widgetWithText(ListTile, '/$name'));
    await tester.pumpAndSettle();
  }

  Future<void> pickSkill(WidgetTester tester) async {    await tester.enterText(field(), '/code');
    await tester.pump(); // controller listener → 弹面板
    await tester.pump(); // commands_list ack 注入后的 setState
    expect(find.text('/code-review'), findsOneWidget, reason: '技能目录应从 host ack 渲染');
    await tester.tap(find.text('/code-review'));
    await tester.pumpAndSettle();
  }

  Future<void> pickFile(WidgetTester tester) async {    await tester.enterText(field(), '@main');
    await tester.pump(const Duration(milliseconds: 260)); // mention debounce 200ms
    await tester.pump();
    expect(find.textContaining('main.dart'), findsWidgets, reason: '文件候选应从 host ack 渲染');
    await tester.tap(find.textContaining('main.dart').last);
    await tester.pumpAndSettle();
  }

  // 探针帧不算业务发送(attach 握手时打过 /__probe__)
  Iterable<Map<String, dynamic>> sends() =>
      frames.where((f) => f['type'] == 'work_send' && f['text'] != '/__probe__');

  testWidgets('① 选命令 → 整块 chip 前置,正文不含 /compact;发送拼回「命令 + 正文」', (tester) async {
    hostCommandModes['compact'] = 'parameter';
    await pumpChat(tester);
    await pickCommand(tester);

    expect(chips(), findsOneWidget, reason: '选中的命令应变成原子 chip');
    expect(fieldText(tester).trim(), isEmpty, reason: '触发 token /com 已从正文移除');
    expect(find.descendant(of: chips().first, matching: find.text('compact')), findsOneWidget);

    await tester.enterText(field(), '补充说明');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();

    expect(sends().single['text'], '/compact 补充说明', reason: '命令必须永远在消息最前');
    expect(chips(), findsNothing, reason: '发送后 chip 随草稿一起清空');
  });

  testWidgets('② @ 引用选中 → chip 前置(正文只剩普通文字)', (tester) async {
    await pumpChat(tester);
    await pickFile(tester);

    expect(chips(), findsOneWidget);
    expect(fieldText(tester).trim(), isEmpty);
    expect(find.descendant(of: chips().first, matching: find.text('@lib/main.dart')), findsOneWidget);

    await tester.enterText(field(), '看看这个文件');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();

    expect(sends().single['text'], '@lib/main.dart 看看这个文件');
  });

  testWidgets('③ 命令 chip 永远插在第 0 位(即使先选了引用)', (tester) async {
    hostCommandModes['compact'] = 'parameter';
    await pumpChat(tester);
    await pickFile(tester);
    await pickCommand(tester);

    expect(chips(), findsNWidgets(2));
    expect(find.descendant(of: chips().first, matching: find.text('compact')), findsOneWidget,
        reason: '命令必须排在所有引用之前');
    expect(find.descendant(of: chips().at(1), matching: find.text('@lib/main.dart')), findsOneWidget);

    await tester.enterText(field(), '整理');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();
    expect(sends().single['text'], '/compact @lib/main.dart 整理');
  });

  testWidgets('④ chip 只能整块删(X);删掉命令后 / 可重新弹面板', (tester) async {
    await pumpChat(tester);
    await pickCommand(tester);
    expect(chips(), findsOneWidget);

    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    expect(chips(), findsNothing, reason: 'X 一次删掉整块(不能只删 /compact 的某个字符)');
    expect(fieldText(tester).trim(), isEmpty);

    // 命令 chip 删掉后,/ 应重新打开目录面板
    await tester.enterText(field(), '/com');
    await tester.pump();
    await tester.pump();
    expect(find.widgetWithText(ListTile, '/compact'), findsOneWidget);
  });

  testWidgets('⑤ 只有 chip 没有正文时发送按钮可用,payload 就是命令本身', (tester) async {
    await pumpChat(tester);
    await pickCommand(tester);
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();
    expect(sends().single['text'], '/compact');
  });

  testWidgets('⑥ 目录候选保持正文文本(继续下钻),不立刻 chip 化', (tester) async {
    await pumpChat(tester);
    await tester.enterText(field(), '@lib');
    await tester.pump(const Duration(milliseconds: 260));
    await tester.pump();
    await tester.tap(find.text('lib/').last);
    await tester.pumpAndSettle();

    expect(chips(), findsNothing, reason: '目录只是补全中间态');
    expect(fieldText(tester).trim(), '@lib/', reason: '目录引用留在正文里以便接着输');
  });

  // ── 1.2.0 回归:命令目录残缺 / 删了再打 / 冷会话 @ 空 ──────────────────

  testWidgets('⑦ host 只返回部分命令时,内置六命令仍然可发现(compact 不消失)', (tester) async {
    hostCommands = ['goal']; // 模拟冷会话/注册表未就绪时的残缺返回
    await pumpChat(tester);
    await tester.enterText(field(), '/');
    await tester.pump();
    await tester.pump();

    // 面板视口只懒构建前几条,断言状态里的完整目录(不依赖滚动)
    final state = tester.state<State>(find.byWidgetPredicate((w) => w.runtimeType.toString() == '_ChatView'));
    final names = ((state as dynamic).debugCommandListForTest() as List<WorkCommandInfo>)
        .map((c) => c.name)
        .toList();
    expect(names, containsAll(<String>['goal', 'compact', 'export', 'feedback', 'permission', 'plan']),
        reason: '客户端必须补齐内置命令,不能把残缺列表当权威');
    expect(find.widgetWithText(ListTile, '/compact'), findsOneWidget, reason: 'compact 排序靠前,首屏必须可见');
  });

  testWidgets('⑧ 选过命令 → 整块删掉 → 再打 / 仍能看到 compact(用户报的 bug)', (tester) async {
    await pumpChat(tester);
    await pickCommand(tester);
    expect(chips(), findsOneWidget);

    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    expect(chips(), findsNothing);

    await tester.enterText(field(), '/');
    await tester.pump();
    await tester.pump();
    expect(find.widgetWithText(ListTile, '/compact'), findsOneWidget, reason: '重复打开面板必须重新要目录,不能复用一次残缺缓存');
  });

  testWidgets('⑨ 会话未激活:host 降级返回工作目录文件,面板显示原因', (tester) async {
    mentionDegraded = true; // degraded:"no-agent" + files
    await pumpChat(tester);
    await tester.enterText(field(), '@main');
    await tester.pump(const Duration(milliseconds: 260));
    await tester.pump();

    expect(find.textContaining('尚未激活该会话'), findsOneWidget, reason: '降级必须告诉用户原因');
    expect(find.textContaining('main.dart'), findsWidgets, reason: '工作目录文件仍要列出来(不再是空面板)');
  });

  testWidgets('⑩ mention ack 失败不再伪装成「无匹配」', (tester) async {
    mentionFails = true;
    await pumpChat(tester);
    await tester.enterText(field(), '@main');
    await tester.pump(const Duration(milliseconds: 260));
    await tester.pump();

    expect(find.textContaining('候选读取失败'), findsOneWidget);
    expect(find.text('无匹配'), findsNothing);
  });

  testWidgets('⑪ chip 条在输入框外(正文独占整行,不再被挤到右侧)', (tester) async {
    await pumpChat(tester);
    await pickCommand(tester);

    expect(chips(), findsOneWidget);
    // ① chip 不是输入框的后代:占用输入框内宽度就会把正文挤成窄条(用户实测
    //    报的排版 bug)
    expect(find.descendant(of: field(), matching: chips()), findsNothing,
        reason: 'chip 不能再排在 TextField 内部与正文争宽');
    // ② chip 在输入框上方、左缘与输入框同栏对齐(不是被挤到右侧)
    final chipRect = tester.getRect(chips().first);
    final fieldRect = tester.getRect(field());
    expect(chipRect.bottom, lessThanOrEqualTo(fieldRect.top), reason: 'chip 条应位于输入框上方(附件缩略图之下)');
    expect(chipRect.left, lessThan(fieldRect.left), reason: 'chip 条左缘应贴 composer 左栏,而不是从输入框中部起算');
    // ③ 正文拿到整个输入框宽度:n 个 chip 也不影响
    await tester.enterText(field(), '补充说明');
    await tester.pump();
    expect(tester.getRect(field()).left, fieldRect.left, reason: '正文左缘不随 chip 数量偏移');
    expect(tester.getRect(field()).width, fieldRect.width, reason: '正文宽度不随 chip 数量收窄');
  });

  // ── 1.2.0 附件入口:+ 号二级菜单 / 文件草稿条 / 文件随发送上送 ────────────

  /// 「+」入口按钮(常驻 + 号,不再是图片图标)
  Finder plusButton() => find.byIcon(Icons.add_circle_outline);

  testWidgets('⑫ 「+」弹出两个子选项:添加图片 / 添加文件', (tester) async {
    await pumpChat(tester);
    expect(plusButton(), findsOneWidget, reason: 'composer 左下角应只有一个 + 号入口');

    await tester.tap(plusButton());
    await tester.pumpAndSettle();

    expect(find.widgetWithText(ListTile, '添加图片'), findsOneWidget);
    expect(find.widgetWithText(ListTile, '添加文件'), findsOneWidget);
    // 需求1:弹层上方提示长按 1 秒可直达取景拍照。
    expect(find.text('长按 + 1 秒，直接进入取景页拍照'), findsOneWidget);
    // 图片的两个来源不该出现在第一层(避免三类来源混在一张列表里)
    expect(find.widgetWithText(ListTile, '从相册选图'), findsNothing);
    expect(find.widgetWithText(ListTile, '取景拍一张'), findsNothing);
  });

  testWidgets('⑫-a 长按「+」1 秒直拍:未到阈值不触发,到 1s 直接 arm 取景回调', (tester) async {
    await pumpChat(tester);
    homeTab.value = 99; // 任意非取景页签,验证长按会切到取景 tab
    pendingWorkCapture.value = null;

    final g = await tester.startGesture(tester.getCenter(plusButton()));
    await tester.pump(const Duration(milliseconds: 900));
    expect(pendingWorkCapture.value, isNull, reason: '未到 1s 阈值不能 arm 取景回调');
    expect(homeTab.value, 99, reason: '未到阈值不应切 tab');
    expect(find.widgetWithText(ListTile, '添加图片'), findsNothing,
        reason: '长按不能弹出附件菜单');

    await tester.pump(const Duration(milliseconds: 100)); // 累计 1s
    expect(pendingWorkCapture.value, isNotNull, reason: '1s 长按应直接 arm 取景拍照');
    expect(homeTab.value, 0, reason: '长按应直接切到取景页');
    expect(find.widgetWithText(ListTile, '添加图片'), findsNothing,
        reason: '长按直达取景,不经过附件弹层');

    await g.up();
    await tester.pumpAndSettle();
    pendingWorkCapture.value = null;
    homeTab.value = 0;
  });

  testWidgets('⑬ 「添加图片」进第二层:相册 / 取景两个来源都还在', (tester) async {
    await pumpChat(tester);
    await tester.tap(plusButton());
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, '添加图片'));
    await tester.pumpAndSettle();

    expect(find.widgetWithText(ListTile, '从相册选图'), findsOneWidget, reason: '原有的相册来源不能丢');
    expect(find.widgetWithText(ListTile, '取景拍一张'), findsOneWidget, reason: '原有的取景来源不能丢');
  });

  testWidgets('⑭ 文件草稿进缩略图条、并随发送上送 files[]', (tester) async {
    await pumpChat(tester);

    // 直接注入草稿:文件选择器要走系统 UI,测试里没有可点路径,这里只锁
    // 草稿条→发送帧这一段(选择动作本身由 _pickFiles 负责,不在 widget 层测)
    final state = tester.state<State>(find.byWidgetPredicate((w) => w.runtimeType.toString() == '_ChatView'));
    (state as dynamic).debugAddDraftFileForTest(
      Uint8List.fromList(List<int>.filled(12, 65)),
      'spec.pdf',
    );
    await tester.pump();

    expect(find.text('spec.pdf'), findsOneWidget, reason: '文件应在缩略图条里出现');
    // 只有文件没有正文也能发
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();

    final sent = sends().single;
    expect(sent['text'], isEmpty);
    final files = (sent['files'] as List).cast<Map>();
    expect(files.length, 1);
    expect(files.single['name'], 'spec.pdf');
    expect(base64Decode(files.single['data'] as String).length, 12);
    // 草稿条清空——但文件名字仍可见:它已经在乐观消息气泡的文件卡片里了
    expect(
      find.byWidgetPredicate((w) => w.runtimeType.toString() == '_AttachmentBar'),
      findsNothing,
      reason: '发送后草稿条必须清空',
    );
    expect(find.byWidgetPredicate((w) => w.runtimeType.toString() == '_BubbleFile'), findsOneWidget,
        reason: '文件应作为消息气泡里的附件卡片出现');
  });

  testWidgets('⑮ 命令与文件互斥(命令消息不能带附件)', (tester) async {
    await pumpChat(tester);
    final state = tester.state<State>(find.byWidgetPredicate((w) => w.runtimeType.toString() == '_ChatView'));
    (state as dynamic).debugAddDraftFileForTest(Uint8List.fromList([1, 2, 3]), 'a.txt');
    await tester.pump();
    await pickCommand(tester);

    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();

    expect(sends(), isEmpty, reason: '命令 + 附件必须被拦下,不能把附件塞进命令消息');
    expect(find.textContaining('不能附带附件'), findsOneWidget);
    expect(find.text('a.txt'), findsOneWidget, reason: '被拦下时草稿必须保留');
  });

  testWidgets('⑯ 「+」圆心与输入框中线、发送按钮同轴(不再偏高)', (tester) async {
    await pumpChat(tester);
    final plus = tester.getCenter(plusButton());
    final fieldCenter = tester.getCenter(field());
    // 输入框上下 contentPadding 对称,TextField 中心即胶囊中线;修复前 + 偏上
    // 5.75dp(48 触控盒贴底 + bottom:4),这里锁住二者 1dp 内的同轴关系。
    expect((plus.dy - fieldCenter.dy).abs(), lessThan(1.0),
        reason: '+ 圆心必须落在输入框垂直中线上');
    final send = tester.getCenter(find.byIcon(Icons.arrow_upward));
    expect((plus.dy - send.dy).abs(), lessThan(0.5),
        reason: '+ 与发送按钮应完全同轴');
  });

  testWidgets('⑰ 「/」同时列出命令与技能,用户专属技能带「仅用户」', (tester) async {
    await pumpChat(tester);
    await tester.enterText(field(), '/');
    await tester.pump();
    await tester.pump();

    expect(find.text('命令'), findsOneWidget);
    // 面板 maxHeight=244,技能组在底部可能未滚入视口 → 关闭 offstage 过滤。
    expect(find.text('技能', skipOffstage: false), findsOneWidget);
    expect(find.text('/compact'), findsOneWidget);
    expect(find.text('/code-review', skipOffstage: false), findsOneWidget);
    expect(find.text('/english-phrase', skipOffstage: false), findsOneWidget);
    expect(find.text('仅用户', skipOffstage: false), findsOneWidget, reason: 'modelInvocable:false 的技能必须有徽章');
  });

  testWidgets('⑱ 选技能 → 独立绿色 chip(正文留在输入框),发送 asPrompt+slashKind=skill 并落技能气泡', (tester) async {
    await pumpChat(tester);
    await pickSkill(tester);

    expect(chips(), findsOneWidget, reason: '技能必须是独立 chip,不再只往正文插 /name');
    expect(find.descendant(of: chips().first, matching: find.text('code-review')), findsOneWidget);
    expect(fieldText(tester).trim(), isEmpty, reason: '触发 token /code 已从正文移除');

    await tester.enterText(field(), '看下改动');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();

    final sent = sends().last;
    expect(sent['text'], '/code-review 看下改动');
    expect(sent['asPrompt'], isTrue, reason: 'host 必须按 prompt 处理,不能走 commands.execute');
    expect(sent['slashKind'], 'skill', reason: '技能身份必须显式带给 host/store');
    expect(
      work.items.value.any((i) => i.text.contains('看下改动') && i.kind == 'command'),
      isFalse,
      reason: '技能是 prompt,乐观行不能是 command',
    );
    final skillRow = work.items.value.where((i) => i.slashKind == 'skill').toList();
    expect(skillRow, hasLength(1), reason: '乐观行必须保留 slashKind=skill(不能只剩 asPrompt)');
    expect(skillRow.single.asPrompt, isTrue);
    // UI:绿色技能气泡独立存在,正文在标题下方(同一气泡)。
    expect(find.byWidgetPredicate((w) => w.runtimeType.toString() == '_SkillBubble'), findsOneWidget);
    expect(find.descendant(
      of: find.byWidgetPredicate((w) => w.runtimeType.toString() == '_SkillBubble'),
      matching: find.text('code-review'),
    ), findsOneWidget, reason: '技能气泡标题不带 /');
    expect(find.descendant(
      of: find.byWidgetPredicate((w) => w.runtimeType.toString() == '_SkillBubble'),
      matching: find.text('看下改动'),
    ), findsOneWidget, reason: '正文保留在技能气泡下方');
  });

  testWidgets('⑲ 旧 host(ack 无 skills 键)→ 只显示命令组,不报错', (tester) async {
    hostSkills = null;
    await pumpChat(tester);
    await tester.enterText(field(), '/');
    await tester.pump();
    await tester.pump();

    expect(find.text('命令'), findsOneWidget);
    expect(find.text('技能'), findsNothing);
    expect(find.text('无匹配'), findsNothing);
    expect(find.text('/compact'), findsOneWidget);
  });

  testWidgets('⑳ skillsError 视为暂时失败:再次打开「/」必须重新请求,不缓存空技能', (tester) async {
    hostSkills = null;
    hostSkillsError = 'list-failed';
    await pumpChat(tester);

    await tester.enterText(field(), '/');
    await tester.pump();
    await tester.pump();
    expect(frames.where((f) => f['type'] == 'commands_list').length, 1);

    // 关面板再开(清空正文 → 面板隐藏)
    await tester.enterText(field(), '');
    await tester.pump();
    await tester.enterText(field(), '/');
    await tester.pump();
    await tester.pump();
    expect(frames.where((f) => f['type'] == 'commands_list').length, 2,
        reason: '暂时失败不能被钉成权威空目录');
  });

  // ── 1.2.3:技能/命令独立 chip + 发送期仲裁 ────────────────────────────────

  testWidgets('㉑ 指令 chip 唯一、可整块点掉;有指令 chip 时不再弹 / 面板', (tester) async {
    await pumpChat(tester);
    await pickSkill(tester);
    expect(chips(), findsOneWidget);

    // 已有技能 chip → 再输 / 不应弹面板(唯一:不能再叠加第二个指令)
    await tester.enterText(field(), '/');
    await tester.pump();
    await tester.pump();
    expect(find.widgetWithText(ListTile, '/compact'), findsNothing);
    expect(chips(), findsOneWidget);

    // 点掉技能 → / 面板恢复,可选命令
    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    expect(chips(), findsNothing);
    await pickCommand(tester);
    expect(chips(), findsOneWidget);
    expect(find.descendant(of: chips().first, matching: find.text('compact')), findsOneWidget);
  });

  testWidgets('㉒ standalone + 正文 → 先裸命令、再正文,同一 clientGroupId,ordinal 0/1', (tester) async {
    hostCommandModes['compact'] = 'standalone';
    await pumpChat(tester);
    await pickCommand(tester);
    await tester.enterText(field(), '整理一下');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();
    await tester.pump();

    final sent = sends().toList();
    expect(sent, hasLength(2), reason: 'standalone 必须拆成两条:裸命令 + 正文');
    expect(sent[0]['text'], '/compact');
    expect(sent[0]['slashKind'], 'command');
    expect(sent[0]['clientOrdinal'], 0);
    expect(sent[1]['text'], '整理一下');
    expect(sent[1]['asPrompt'], isNot(true));
    expect(sent[1]['clientOrdinal'], 1);
    expect(sent[0]['clientGroupId'], isNotNull);
    expect(sent[1]['clientGroupId'], sent[0]['clientGroupId']);

    final cmd = work.items.value.firstWhere((i) => i.kind == 'command');
    final bodyRow = work.items.value.firstWhere((i) => i.kind == 'user');
    expect(cmd.clientGroupId, isNotNull);
    expect(bodyRow.clientGroupId, cmd.clientGroupId, reason: '两条乐观行必须同组,列表按 ordinal 排');
    expect(cmd.clientOrdinal, 0);
    expect(bodyRow.clientOrdinal, 1);
  });

  testWidgets('㉓ standalone 裸命令失败 → 正文回草稿、失败行撤掉、不重复发送', (tester) async {
    hostCommandModes['compact'] = 'standalone';
    await pumpChat(tester);
    failSends = 1;
    await pickCommand(tester);
    await tester.enterText(field(), '重要正文');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();
    await tester.pump();

    expect(sends(), hasLength(1), reason: '裸命令失败后不能再发正文');
    expect(fieldText(tester), '重要正文', reason: '正文必须回到输入框');
    expect(chips(), findsOneWidget, reason: '命令 chip 也回到草稿,便于重发');
    expect(find.descendant(of: chips().first, matching: find.text('compact')), findsOneWidget);
    expect(work.items.value.where((i) => i.kind == 'command'), isEmpty,
        reason: '失败的裸命令乐观行必须撤掉,避免重发双份');
  });

  testWidgets('㉔ 手选 compact 即使 host 未声明 inputMode,也按内置 standalone 本地拆分', (tester) async {
    await pumpChat(tester);
    failSends = 1;
    await pickCommand(tester); // host 未声明 inputMode
    await tester.enterText(field(), '整理一下');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();
    await tester.pump();

    final sent = sends().toList();
    expect(sent, hasLength(1), reason: '先发裸命令;它失败后正文不能继续发');
    expect(sent[0]['text'], '/compact');
    expect(fieldText(tester), '整理一下', reason: '裸命令失败必须把正文还回草稿');
    expect(find.descendant(of: chips().first, matching: find.text('compact')), findsOneWidget);
    expect(work.items.value.where((i) => i.kind == 'command'), isEmpty,
        reason: '失败的裸命令乐观行必须撤掉');
  });

  testWidgets('㉔-a 手输 /compact 正文且 host 无 inputMode → 内置规则先裸命令再正文', (tester) async {
    await pumpChat(tester);
    await tester.enterText(field(), '/compact 整理一下');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();

    final sent = sends().toList();
    expect(sent, hasLength(2), reason: '手输命令没有 chip,也必须命中内置 standalone 规则');
    expect(sent[0]['text'], '/compact');
    expect(sent[0]['clientOrdinal'], 0);
    expect(sent[1]['text'], '整理一下');
    expect(sent[1]['clientOrdinal'], 1);
    expect(sent[0]['clientGroupId'], sent[1]['clientGroupId']);
  });

  testWidgets('㉔-b 未知第三方命令仍走 host commandPlan 兜底拆分', (tester) async {
    hostCommands = ['deploy'];
    await pumpChat(tester);
    failSends = 1;
    nextSendPlan = {'action': 'split', 'command': '/deploy', 'prompt': '整理一下'};
    await pickCommandNamed(tester, '/dep', 'deploy');
    await tester.enterText(field(), '整理一下');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();
    await tester.pump();

    final sent = sends().toList();
    expect(sent, hasLength(3), reason: '整条(失败) + 裸命令 + 正文');
    expect(sent[0]['text'], '/deploy 整理一下');
    expect(sent[1]['text'], '/deploy');
    expect(sent[1]['clientOrdinal'], 0);
    expect(sent[2]['text'], '整理一下');
    expect(sent[2]['clientOrdinal'], 1);
    expect(sent[1]['clientGroupId'], sent[2]['clientGroupId']);
    expect(work.items.value.where((i) => i.text == '/deploy 整理一下'), isEmpty,
        reason: '被拒的整条乐观行必须撤掉,不能和拆分后的裸命令重复');
  });

  testWidgets('㉕ permission + 未知 preset(目录已加载)→ toast 拦截并保留草稿', (tester) async {
    hostCommands = ['permission'];
    hostCommandModes['permission'] = 'parameter';
    await pumpChat(tester);
    work.permissionState.value = WorkPermissionState(
      options: [
        WorkPermissionOption(value: 'auto', name: '自动'),
        WorkPermissionOption(value: 'read-only', name: '只读'),
      ],
      current: 'auto',
    );
    await pickCommandNamed(tester, '/perm', 'permission');
    await tester.enterText(field(), 'nope');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();

    expect(sends(), isEmpty, reason: '目录已知且 preset 不在 value 集合时必须拦下');
    expect(find.textContaining('未知权限档位'), findsOneWidget);
    expect(fieldText(tester), 'nope', reason: '拦截必须保留草稿');
    expect(chips(), findsOneWidget);
  });

  testWidgets('㉕-a permission + 已知 preset → 整条发送(正文就是参数)', (tester) async {
    hostCommands = ['permission'];
    hostCommandModes['permission'] = 'parameter';
    await pumpChat(tester);
    work.permissionState.value = WorkPermissionState(
      options: [WorkPermissionOption(value: 'auto', name: '自动')],
      current: 'auto',
    );
    await pickCommandNamed(tester, '/perm', 'permission');
    await tester.enterText(field(), 'auto');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();

    expect(sends(), hasLength(1));
    expect(sends().single['text'], '/permission auto');
  });

  testWidgets('㉕-b permission 目录未加载 → 不盲拦,整条发送交给宿主校验', (tester) async {
    hostCommands = ['permission'];
    hostCommandModes['permission'] = 'parameter';
    await pumpChat(tester);
    expect(work.permissionState.value, isNull);
    await pickCommandNamed(tester, '/perm', 'permission');
    await tester.enterText(field(), 'whatever');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();

    expect(sends(), hasLength(1), reason: '目录未加载时不能盲拦合法/非法参数');
    expect(sends().single['text'], '/permission whatever');
  });

  testWidgets('㉕-d 手输 /permission 参数也先剥命令前缀再校验', (tester) async {
    hostCommands = ['permission'];
    hostCommandModes['permission'] = 'parameter';
    await pumpChat(tester);
    work.permissionState.value = WorkPermissionState(
      options: [
        WorkPermissionOption(value: 'auto', name: '自动'),
        WorkPermissionOption(value: 'read-only', name: '只读'),
      ],
      current: 'auto',
    );

    await tester.enterText(field(), '/permission auto');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();
    expect(sends(), hasLength(1));
    expect(sends().single['text'], '/permission auto');

    await tester.enterText(field(), '/permission nope');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();
    expect(sends(), hasLength(1), reason: '未知 preset 必须就地拦下');
    expect(find.textContaining('未知权限档位'), findsOneWidget);
    expect(fieldText(tester), '/permission nope', reason: '拦截后整行草稿保留');
  });

  testWidgets('㉕-c parameter 命令(goal)+ 正文 → 整条发送,正文就是参数', (tester) async {    hostCommands = ['goal'];
    hostCommandModes['goal'] = 'parameter';
    await pumpChat(tester);
    await pickCommandNamed(tester, '/go', 'goal');
    await tester.enterText(field(), '把首页改深色');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();

    expect(sends(), hasLength(1), reason: 'parameter 默认整条发送,不能误杀合法参数');
    expect(sends().single['text'], '/goal 把首页改深色');
  });

  testWidgets('㉖ commandWithPrompt 整条发送(不拆分);气泡标题去 /、参数保留', (tester) async {
    hostCommands = ['plan'];
    hostCommandModes['plan'] = 'commandWithPrompt';
    await pumpChat(tester);
    await pickCommandNamed(tester, '/pl', 'plan');
    await tester.enterText(field(), '做一个计划');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();

    expect(sends(), hasLength(1), reason: 'commandWithPrompt 必须整条发送');
    expect(sends().single['text'], '/plan 做一个计划');
    expect(sends().single['slashKind'], 'command');
    // store 给所有本地命令默认 clientOrdinal=0(裸命令排序修复);正文不拆分。
    expect(sends().single['clientOrdinal'], 0);
    // 命令气泡:标题 = plan(不带 /),参数另起一行保留
    expect(find.text('plan'), findsOneWidget);
    expect(find.text('/plan'), findsNothing);
    expect(find.text('做一个计划'), findsOneWidget);
  });

  testWidgets('㉗ 命令失败:红底仍保留 terminal 图标与去 / 标题(类型色可辨)', (tester) async {
    await pumpChat(tester);
    failSends = 1;
    await pickCommand(tester);
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();

    final bubble = find.byWidgetPredicate((w) => w.runtimeType.toString() == '_CommandBubble');
    expect(bubble, findsOneWidget);
    expect(find.descendant(of: bubble, matching: find.byIcon(Icons.terminal)), findsOneWidget,
        reason: '错误态类型图标仍在,类型色可辨');
    expect(find.descendant(of: bubble, matching: find.text('compact')), findsOneWidget);
    expect(find.text('/compact'), findsNothing);
    expect(find.text('失败 · 重发'), findsOneWidget);
  });

  testWidgets('㉘ 手输别名 /压缩 → 气泡标题去 / 显示「压缩」', (tester) async {
    await pumpChat(tester);
    await tester.enterText(field(), '/压缩');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();

    expect(sends(), hasLength(1));
    expect(sends().single['text'], '/压缩');
    final bubble = find.byWidgetPredicate((w) => w.runtimeType.toString() == '_CommandBubble');
    expect(find.descendant(of: bubble, matching: find.text('压缩')), findsOneWidget);
    expect(find.text('/压缩'), findsNothing);
    expect(find.text('//压缩'), findsNothing);
  });

  testWidgets('㉙ 手输 //compact → 只规范化一次,绝不出现 //compact', (tester) async {
    await pumpChat(tester);
    await tester.enterText(field(), '//compact');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward));
    await tester.pumpAndSettle();

    expect(sends(), hasLength(1));
    expect(sends().single['text'], '//compact');
    final bubble = find.byWidgetPredicate((w) => w.runtimeType.toString() == '_CommandBubble');
    expect(find.descendant(of: bubble, matching: find.text('compact')), findsOneWidget,
        reason: 'store 已剥一层 + 气泡再规范化一次 → compact');
    expect(find.text('//compact'), findsNothing);
  });

  // ── 1.2.x:/ @ 面板改浮层 + 图片上限 10 的验收 ────────────────────────────
  testWidgets('㉚ 命令面板是浮层:开合不改变列表尺寸,点面板外空白收起', (tester) async {
    await pumpChat(tester);
    // 空态不渲染时间线;注入一条 durable 用户消息,让列表真的存在。
    work.debugIngestEventForTest({
      'type': 'user/message',
      'seq': 1,
      'time': 1700000000001,
      'data': {
        'content': [
          {'type': 'text', 'text': '你好'}
        ],
        'source': {'kind': 'user', 'rpcId': 'rpc-seed'},
        'role': 'user',
        'id': 'm-seed',
      },
    });
    await tester.pump();
    // 时间线是唯一 reverse 的 ListView(附件条/面板都是正向列表)。
    Finder timeline() =>
        find.byWidgetPredicate((w) => w is ListView && w.reverse);
    expect(timeline(), findsOneWidget, reason: '空会话只有时间线一个 reverse ListView');
    final listSizeBefore = tester.getSize(timeline());
    final composerTopBefore = tester.getTopLeft(find.byType(TextField).first).dy;

    await tester.enterText(field(), '/');
    await tester.pump(); // controller listener → show overlay
    await tester.pump(); // commands_list ack → 面板内容

    expect(find.widgetWithText(ListTile, '/compact'), findsOneWidget, reason: '命令目录应渲染');
    expect(find.byType(ListView), findsNWidgets(2), reason: '时间线 + 面板各一个 ListView');
    expect(tester.getSize(timeline()), listSizeBefore,
        reason: '面板必须不占布局:开面板前后列表尺寸一致');
    expect(tester.getTopLeft(find.byType(TextField).first).dy, composerTopBefore,
        reason: '面板不能顶起输入框/composer');

    final panel = find.byWidgetPredicate((w) => w.runtimeType.toString() == '_SuggestPanel');
    expect(panel, findsOneWidget);
    final panelRect = tester.getRect(panel);
    expect(panelRect.bottom, lessThanOrEqualTo(composerTopBefore),
        reason: '面板底边锚定在 composer 顶部上方');
    // 输入区圆角卡左右各 6 margin → 卡宽 = 屏宽 - 12;composer 内容宽再减
    // 边框 0.5×2(decoration 的 padding)。可见卡片宽 = composer 实测宽 - 20
    // (面板自身左右各 10 留白),不再沿用旧的 800 - 20。
    final dockFinder = find.byKey(const ValueKey('work-composer-dock'));
    expect(dockFinder, findsOneWidget, reason: '底部输入区应包在圆角卡里');
    final composerFinder =
        find.byWidgetPredicate((w) => w.runtimeType.toString() == '_Composer');
    final composerWidth = tester.getSize(composerFinder).width;
    expect(composerWidth, lessThanOrEqualTo(800 - 12),
        reason: '卡左右各 6 margin 后 composer 不得占满屏宽');
    expect(composerWidth, greaterThan(800 - 15),
        reason: '只允许 0.5×2 边框内缩,不能额外变窄');
    final card = find.descendant(of: panel, matching: find.byType(Material)).first;
    expect(tester.getSize(card).width,
        moreOrLessEquals(composerWidth - 20, epsilon: 0.5),
        reason: '面板左右各留 10,不能贴边');

    // 点面板外空白(列表区)→ 面板收起,列表尺寸仍不变
    await tester.tapAt(const Offset(400, 120));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ListTile, '/compact'), findsNothing, reason: '点空白应收起面板');
    expect(find.byType(ListView), findsOneWidget, reason: '浮层已移除');
    expect(tester.getSize(timeline()), listSizeBefore, reason: '收起后列表尺寸仍不变');
  });

  testWidgets('㉛ 相册超选:硬截断到 10 张,只 toast 一次「已忽略 N 张」', (tester) async {
    await pumpChat(tester);
    final original = ImagePickerPlatform.instance;
    final png = Uint8List.fromList(
      img.encodePng(img.Image(width: 2, height: 2)),
    );
    final fake = _GalleryPicker([
      for (var i = 0; i < 12; i++)
        XFile.fromData(png, name: 'p$i.png', mimeType: 'image/png'),
    ]);
    ImagePickerPlatform.instance = fake;
    addTearDown(() => ImagePickerPlatform.instance = original);

    await tester.tap(plusButton());
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加图片'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('从相册选图'));
    await tester.pump(); // 关闭来源弹层,_pickFromGallery 启动

    // 每张图的压缩走 compute(isolate):fake async 下 pump(刷微任务)与
    // runAsync(让 isolate 真正跑完)交替推进。
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(milliseconds: 20));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
    }
    await tester.pumpAndSettle();

    expect(fake.lastOptions?.limit, 10, reason: '相册选择器应收到剩余额度 10');
    expect(find.text('最多 10 张，已忽略 2 张'), findsOneWidget,
        reason: '超出的 2 张只提示一次,不能逐张弹');
    final barFinder =
        find.byWidgetPredicate((w) => w.runtimeType.toString() == '_AttachmentBar');
    expect(barFinder, findsOneWidget);
    final dynamic bar = tester.widget(barFinder);
    expect((bar.attachments as List).length, 10,
        reason: '选 12 张只能进 10 张,绝不能 12 张全部进 _attachments');
  });

  // ── 1.2.5:输入区圆角卡 + 附件内嵌 + 点击编辑 + 图片总预算 ─────────────────

  State chatState(WidgetTester tester) => tester.state<State>(
        find.byWidgetPredicate((w) => w.runtimeType.toString() == '_ChatView'),
      );

  Uint8List testPng({int w = 18, int h = 12}) =>
      Uint8List.fromList(img.encodePng(img.Image(width: w, height: h)));

  void addDraftImage(WidgetTester tester, Uint8List bytes, String name) {
    (chatState(tester) as dynamic).debugAddDraftImageForTest(bytes, name);
  }

  Finder composerDock() => find.byKey(const ValueKey('work-composer-dock'));

  Finder attachmentBar() => find.byKey(const ValueKey('work-attachment-bar'));

  /// 私有 widget 本体(读 attachments 字段;byKey 命中的是它内部的 SizedBox)。
  Finder attachmentBarWidget() => find.byWidgetPredicate(
        (w) => w.runtimeType.toString() == '_AttachmentBar',
      );

  /// compute(isolate) 走真实时间:fake async 的 pump 与 runAsync 交替推进。
  Future<void> settleAsyncWork(WidgetTester tester, {int rounds = 40}) async {
    for (var i = 0; i < rounds; i++) {
      await tester.pump(const Duration(milliseconds: 20));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
    }
    await tester.pumpAndSettle();
  }

  testWidgets('㉜ 输入区圆角卡:四块都在 dock 内;附件条 64 高、48×48 缩略图、文件名可见', (tester) async {
    await pumpChat(tester);
    expect(composerDock(), findsOneWidget, reason: '输入区应有圆角卡容器');
    final composerFinder =
        find.byWidgetPredicate((w) => w.runtimeType.toString() == '_Composer');
    expect(
      find.ancestor(
        of: composerFinder,
        matching: find.byType(OverlayPortal),
      ),
      findsOneWidget,
      reason: 'OverlayPortal 必须仍是 composer 的祖先(锚点不变)',
    );
    expect(
      find.descendant(
        of: composerDock(),
        matching:
            find.byWidgetPredicate((w) => w.runtimeType.toString() == '_QueueDock'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: composerDock(),
        matching:
            find.byWidgetPredicate((w) => w.runtimeType.toString() == '_Composer'),
      ),
      findsOneWidget,
    );

    addDraftImage(tester, testPng(), 'p.png');
    await tester.pump();

    expect(attachmentBar(), findsOneWidget);
    expect(find.descendant(of: composerDock(), matching: attachmentBar()),
        findsOneWidget);
    expect(tester.getSize(attachmentBar()).height, 64,
        reason: '附件条内嵌后总高 64');
    final thumb =
        find.descendant(of: attachmentBar(), matching: find.byType(Image));
    expect(thumb, findsOneWidget);
    expect(tester.getSize(thumb).width, 48);
    expect(tester.getSize(thumb).height, 48);
    expect(
      find.descendant(of: attachmentBar(), matching: find.text('p.png')),
      findsOneWidget,
      reason: '48 缩略图旁必须能看到文件名',
    );

    await pickCommand(tester);
    expect(
      find.descendant(
        of: composerDock(),
        matching: find.byWidgetPredicate(
          (w) => w.runtimeType.toString() == '_ComposerTokenBar',
        ),
      ),
      findsOneWidget,
      reason: 'chip 条也应在卡内',
    );
  });

  testWidgets('㉝ 附件条 X 删除草稿,不触发编辑页', (tester) async {
    await pumpChat(tester);
    addDraftImage(tester, testPng(), 'x.png');
    await tester.pump();

    final close = find.descendant(
      of: attachmentBar(),
      matching: find.byIcon(Icons.close),
    );
    expect(close, findsOneWidget);
    await tester.tap(close);
    await tester.pumpAndSettle();

    expect(attachmentBar(), findsNothing, reason: 'X 删除整张草稿');
    expect(find.byType(CropScreen), findsNothing, reason: '删除不能顺手打开编辑页');
  });

  testWidgets('㉞ 点图片 chip 进 CropScreen;完成后替换 bytes/mediaType,name 与数量不变', (tester) async {
    await pumpChat(tester);
    final png = testPng();
    addDraftImage(tester, png, 'pic.png');
    await tester.pump();

    await tester.tap(
      find.descendant(of: attachmentBar(), matching: find.byType(Image)),
    );
    await tester.pump();
    await tester.pump();
    expect(find.byType(CropScreen), findsOneWidget, reason: '点缩略图应进编辑页');

    await settleAsyncWork(tester, rounds: 10); // 等 CropScreen 解出图片
    expect(find.text('加载图片失败', skipOffstage: false), findsNothing);
    await tester.tap(find.text('完成'));
    await settleAsyncWork(tester);

    expect(find.byType(CropScreen), findsNothing);
    final dynamic bar = tester.widget(attachmentBarWidget());
    final List atts = bar.attachments as List;
    expect(atts.length, 1, reason: '编辑只替换,不能增减数量');
    expect(atts.single.name, 'pic.png', reason: '文件名保持不变');
    expect(atts.single.mediaType, 'image/jpeg', reason: 'CropScreen 导出 JPEG');
    expect(atts.single.bytes, isNot(equals(png)), reason: '裁剪/重压后 bytes 必须变化');
  });

  testWidgets('㉟ 编辑期间草稿被清空:返回后不复活', (tester) async {
    await pumpChat(tester);
    addDraftImage(tester, testPng(), 'gone.png');
    await tester.pump();

    await tester.tap(
      find.descendant(of: attachmentBar(), matching: find.byType(Image)),
    );
    await tester.pump();
    await tester.pump();
    expect(find.byType(CropScreen), findsOneWidget);

    // 模拟编辑期间发送/清空(附件列表对象已换)
    (chatState(tester) as dynamic).debugClearDraftAttachmentsForTest();
    await tester.pump();

    await settleAsyncWork(tester, rounds: 10);
    await tester.tap(find.text('完成'));
    await settleAsyncWork(tester);

    expect(find.byType(CropScreen), findsNothing);
    expect(attachmentBarWidget(), findsNothing,
        reason: '编辑结果必须按对象身份丢弃,不能复活已清空的草稿');
  });

  testWidgets('㊱ 10 张图片横向滚动可到最后一张,无 overflow', (tester) async {
    await pumpChat(tester);
    for (var i = 0; i < 10; i++) {
      addDraftImage(tester, testPng(w: 4 + i), 'img$i.png');
    }
    await tester.pump();

    final dynamic bar = tester.widget(attachmentBarWidget());
    expect((bar.attachments as List).length, 10);
    expect(find.text('img9.png'), findsNothing, reason: '初始视口装不下第 10 张');
    await tester.drag(attachmentBar(), const Offset(-2200, 0));
    await tester.pumpAndSettle();
    expect(find.text('img9.png'), findsOneWidget, reason: '横向滚动应能到最后一张');
    final scrollable = tester.state<ScrollableState>(
      find.descendant(
        of: attachmentBar(),
        matching: find.byType(Scrollable),
      ),
    );
    expect(scrollable.position.pixels, greaterThan(0));
    expect(tester.takeException(), isNull);
  });

  testWidgets('㊲ 360×640 + 键盘 300 + 10 图 + 5 行文本 + 暂停队列:无 overflow', (tester) async {
    await pumpChat(
      tester,
      surfaceSize: const Size(360, 640),
      viewInsets: const EdgeInsets.only(bottom: 300),
    );
    for (var i = 0; i < 10; i++) {
      addDraftImage(tester, testPng(w: 4 + i), 'n$i.png');
    }
    await tester.enterText(field(), '第一行\n第二行\n第三行\n第四行\n第五行');
    await tester.pump();
    work.feedFrameForTest({
      'type': 'queue_state',
      'sessionId': 'S',
      'items': [
        {
          'id': 'h1',
          'placement': 'queued',
          'text': '排队消息',
          'preview': '排队消息',
          'requestId': 'rid1',
          'images': <Map<String, dynamic>>[],
          'files': <Map<String, dynamic>>[],
          'editable': true,
        },
      ],
      'paused': true,
      'running': false,
      'revision': 1,
    });
    await tester.pump();

    expect(find.text('由于你中断了当前响应，队列已暂停'), findsOneWidget,
        reason: '前置:暂停队列卡确实在场');
    expect(composerDock(), findsOneWidget);
    expect(attachmentBar(), findsOneWidget);
    expect(tester.widget<TextField>(field()).maxLines, 3,
        reason: '矮视口 + 键盘时输入框降为 3 行,避免顶破 body Column');
    expect(tester.takeException(), isNull,
        reason: '键盘 + 10 图 + 多行 + 暂停队列不得溢出');
  });

  testWidgets('㊳ 面板与附件条共存:时间线尺寸与 composer 位置不变', (tester) async {
    await pumpChat(tester);
    work.debugIngestEventForTest({
      'type': 'user/message',
      'seq': 1,
      'time': 1700000000002,
      'data': {
        'content': [
          {'type': 'text', 'text': '你好'}
        ],
        'source': {'kind': 'user', 'rpcId': 'rpc-seed-2'},
        'role': 'user',
        'id': 'm-seed-2',
      },
    });
    await tester.pump();
    addDraftImage(tester, testPng(), 'panel.png');
    await tester.pump();

    Finder timeline() =>
        find.byWidgetPredicate((w) => w is ListView && w.reverse);
    expect(timeline(), findsOneWidget);
    final listSizeBefore = tester.getSize(timeline());
    final composerTopBefore = tester.getTopLeft(find.byType(TextField).first).dy;

    await tester.enterText(field(), '/');
    await tester.pump();
    await tester.pump();

    expect(find.widgetWithText(ListTile, '/compact'), findsOneWidget);
    expect(tester.getSize(timeline()), listSizeBefore,
        reason: '面板是浮层,附件条在场时开面板不能改变时间线尺寸');
    expect(tester.getTopLeft(find.byType(TextField).first).dy, composerTopBefore,
        reason: '输入框位置也不能被面板顶起');
    final panel = find.byWidgetPredicate((w) => w.runtimeType.toString() == '_SuggestPanel');
    expect(panel, findsOneWidget);
    final card = find.descendant(of: panel, matching: find.byType(Material)).first;
    final composerWidth = tester
        .getSize(find.byWidgetPredicate((w) => w.runtimeType.toString() == '_Composer'))
        .width;
    expect(tester.getSize(card).width,
        moreOrLessEquals(composerWidth - 20, epsilon: 0.5));
  });

  testWidgets('㊴ 时间线整体 ExcludeFocus:正文选区不会把焦点还给 composer 弹键盘', (tester) async {
    await pumpChat(tester);
    work.debugIngestEventForTest({
      'type': 'user/message',
      'seq': 1,
      'time': 1700000000003,
      'data': {
        'content': [
          {'type': 'text', 'text': '你好'}
        ],
        'source': {'kind': 'user', 'rpcId': 'rpc-seed-3'},
        'role': 'user',
        'id': 'm-seed-3',
      },
    });
    await tester.pump();
    final timeline = find.byWidgetPredicate((w) => w is ListView && w.reverse);
    expect(timeline, findsOneWidget);
    // SelectionArea/SelectableText 在触摸时会 requestFocus;流式行在输出结束
    // 被卸载时 FocusScope 会把 composer 作为 previousFocusedChild 恢复并带
    // keyboard token → Android 自动弹 IME。时间线整体 ExcludeFocus 后,
    // SelectableRegion 的 requestFocus 直接 no-op,根断这条链。
    expect(
      find.ancestor(of: timeline, matching: find.byType(ExcludeFocus)),
      findsOneWidget,
      reason: '消息时间线必须被 ExcludeFocus 包住(见 work_screen 注释)',
    );
  });
}
