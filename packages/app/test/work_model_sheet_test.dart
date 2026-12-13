// 模型选择卡(_ModelSheet)溢出回归测试。
//
// 背景:标题 Row 里的裸 Text 横向无界,超长模型名撑爆整行(RenderFlex
// overflowed → testWidgets 以异常暴露)。修复后所有长文本都有 maxLines +
// ellipsis 约束。本文件在窄屏/宽屏/大字号三视口 pump modelSheetForTest 断言
// 无异常,并用 RenderParagraph.didExceedMaxLines 证明长模型名走的是 ellipsis
// 而非硬裁;另覆盖二级页(推理档位)与 provider 字符串传递(修复 _effortsGroup!
// 按对象身份反查的崩溃隐患)。
//
// catalog 直接灌 WorkStore.instance.catalog.value(不经 socket/loadCatalog),
// 同任务先例:模型类定义在 work_store.dart(WorkModelInfo/WorkEffortInfo/
// WorkModelGroup/WorkModelCatalog)。
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart' show LensStore;
import 'package:lens_mate/features/work/work_screen.dart';
import 'package:lens_mate/features/work/work_store.dart';

// 足够长:411 宽下 ListTile 标题区约 370px,两行容量 ~740px;测试字体(Ahem)
// 每字符宽=fontSize(14px),144 字符 ≈ 2016px,两行必装不下 → ellipsis 必触发。
const String kLongModelName = 'DeepSeek-V4.1-Flash · WorkBuddy Agentic Coding Preview — Extended Agentic Model Card Overflow Probe Edition with Extra Long Display Name Segment';
const String kLongDescription = '聚合推理与多步工具调用的一线旗舰预览版,长上下文窗口下保持稳定输出,适合复杂重构与跨文件任务,演示用超长描述再补一段文本以覆盖两行省略场景。';
const String kLongFailure = 'provider "long-tail" load failed: upstream catalog endpoint timeout after retries — failure 行 maxLines 约束回归用例文本';

WorkModelCatalog _catalog() => WorkModelCatalog(
      groups: [
        WorkModelGroup(
          id: 'deepseek',
          name: 'DeepSeek 官方',
          models: [
            WorkModelInfo(
              id: 'long-model',
              name: kLongModelName,
              description: kLongDescription,
              defaultEffort: 'low',
              efforts: [
                WorkEffortInfo(id: 'low', name: '低', description: '最快最省,日常问答首选'),
                WorkEffortInfo(id: 'high', name: '高', description: '更深思考,适合复杂推理与长链路智能体任务,耗时也更长,演示用超长档位描述以覆盖两行省略场景'),
              ],
            ),
            WorkModelInfo(id: 'plain-model', name: '无档位模型', description: '无推理档位的普通模型,一点就切'),
          ],
        ),
      ],
      defaultSelection: {'provider': 'deepseek', 'model': 'long-model'},
      failures: [kLongFailure],
    );

/// 毛玻璃关闭的真实 store(与其它测试同一套 mock prefs 方式)。
Future<LensStore> _store() async {
  SharedPreferences.setMockInitialValues({'lens.workGlassDock': false});
  return LensStore(await SharedPreferences.getInstance());
}

/// 与生产弹层相同的 _ModelSheet,按给定逻辑视口/字号缩放 pump。
/// MaterialApp 提供 Theme(PLColors.of 依赖)+ Directionality;Scaffold 提供
/// Material(ListTile/IconButton 的 InkWell 依赖);内层 MediaQuery copyWith
/// 只覆盖 textScaler(保住 size——_ModelSheet 用它算 maxHeight)。
Future<void> _pumpSheet(WidgetTester tester, {Size size = const Size(411, 891), double textScale = 1.0}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final store = await _store();
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
            // 毛玻璃关闭的实色样式(改造前的断言口径;磨砂嵌套层见
            // work_glass_overlays_test)。
            child: modelSheetForTest(WorkStore.instance, store: store),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  setUp(() {
    final work = WorkStore.instance;
    work.catalog.value = _catalog();
    work.currentModel.value = null; // 让 initState 走 defaultSelection
    work.subscribedId.value = null;
  });

  testWidgets('320x640 列表页无 RenderFlex 溢出', (tester) async {
    await _pumpSheet(tester, size: const Size(320, 640));
    expect(tester.takeException(), isNull, reason: '标题 Row 裸 Text 曾在此撑爆');
  });

  testWidgets('411x891 列表页无 RenderFlex 溢出', (tester) async {
    await _pumpSheet(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets('textScaler 1.6 列表页无 RenderFlex 溢出', (tester) async {
    await _pumpSheet(tester, textScale: 1.6);
    expect(tester.takeException(), isNull);
  });

  testWidgets('长模型名经 maxLines 省略(didExceedMaxLines),非硬裁', (tester) async {
    await _pumpSheet(tester);
    final rp = tester.renderObject<RenderParagraph>(find.text(kLongModelName));
    expect(rp.maxLines, 2);
    expect(rp.didExceedMaxLines, isTrue, reason: '两行装不下 → 必须走 ellipsis');
  });

  testWidgets('320x640 有推理档位的模型也直接切换(需求6:无二级档位页)', (tester) async {
    await _pumpSheet(tester, size: const Size(320, 640));
    expect(tester.takeException(), isNull);
    await tester.tap(find.text(kLongModelName));
    await tester.pump(); // _pick → 直接 _apply(subscribedId 为 null → 立即失败)
    expect(tester.takeException(), isNull);
    expect(find.text('$kLongModelName · 推理档位'), findsNothing, reason: '档位二级页已取消');
    expect(find.byIcon(Icons.arrow_back), findsNothing);
    expect(find.text('模型'), findsOneWidget, reason: '标题恒为「模型」');
  });

  testWidgets('点模型行:直接发 work_select_model,保留档位但支持才带上', (tester) async {
    final frames = <Map<String, dynamic>>[];
    WorkStore.instance.sendSinkForTest = frames.add;
    addTearDown(() {
      WorkStore.instance.sendSinkForTest = null;
      WorkStore.instance.subscribedId.value = null;
    });
    WorkStore.instance.subscribedId.value = 'test-session'; // 让 selectModel 真正发帧
    await _pumpSheet(tester, size: const Size(320, 640));
    await tester.tap(find.text(kLongModelName));
    await tester.pump(); // _apply 同步发 work_select_model 帧
    final select = frames.firstWhere((f) => f['type'] == 'work_select_model', orElse: () => <String, dynamic>{});
    expect(select['provider'], 'deepseek');
    expect(select['model'], 'long-model');
    // 当前档位未知(defaultSelection 不带 reasoningEffort)→ 默认档 = 不写 key
    // (绝不能传 'default' / 空串,dsh 会拒绝)。
    expect(select.containsKey('reasoningEffort'), isFalse);
    // selectModel 无 ack,_request 的 15s timeout Timer 挂着——fakeAsync 推进
    // 20s 触发它,避免测试结束报 "Timer is still pending";顺带覆盖错误文案行。
    await tester.pump(const Duration(seconds: 20));
    expect(tester.takeException(), isNull, reason: '超时路径(切换失败错误文案)也不溢出');
  });
}
