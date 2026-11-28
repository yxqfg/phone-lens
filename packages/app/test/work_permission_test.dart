// 需求2 App 侧单测:权限快照解析 / permission_changed 广播路由 / 切换失败
// reason 透传与成功并入 / 旧 host 无 ack 超时兜底 / WorkModelCatalog.search。
//
// harness 同 work_model_sheet_test 范式,不经 socket:sendSinkForTest 拦截出站
// 帧,ack 经 feedFrameForTest 注入(_request 的 completer 即刻完成,timeout
// Timer 随 future 完成自动取消);超时用例在 testWidgets 的 FakeAsync 里 pump
// 推进 6s 计时器(work_model_sheet_test:134 先例)。
import 'package:flutter_test/flutter_test.dart';

import 'package:lens_mate/features/work/work_store.dart';

WorkPermissionState _state({String current = 'read-only', bool writable = true}) => WorkPermissionState(
      options: [
        WorkPermissionOption(value: 'read-only', name: '仅可查看'),
        WorkPermissionOption(value: 'workspace-write', name: '工作区内修改', description: '可修改工作区内文件'),
        WorkPermissionOption(value: 'danger-full-access', name: '完全权限'),
      ],
      current: current,
      defaultPreset: 'workspace-write',
      writable: writable,
    );

void main() {
  final work = WorkStore.instance;

  tearDown(() {
    work.sendSinkForTest = null;
    work.detach(); // 清全部内存态(含 permissionState/挂起的 ack 表)
  });

  test('① permission_catalog_req ack → permissionState 解析(options/current/writable/defaultPreset)', () async {
    final frames = <Map<String, dynamic>>[];
    work.sendSinkForTest = frames.add;
    work.subscribedId.value = 'S1';
    final fut = work.loadPermission();
    // 出站帧:类型/会话/reqId 都要带
    expect(frames, hasLength(1), reason: 'loadPermission 同步段即发 permission_catalog_req');
    final req = frames.single;
    expect(req['type'], 'permission_catalog_req');
    expect(req['sessionId'], 'S1');
    expect(req['reqId'], isNotEmpty);
    // host ack(ok:true + PermissionSnapshot)
    work.feedFrameForTest({
      'type': 'work_ack',
      'reqId': req['reqId'],
      'ok': true,
      'data': {
        'options': [
          {'value': 'read-only', 'name': '仅可查看'},
          {'value': 'workspace-write', 'name': '工作区内修改', 'description': '可修改工作区内文件'},
          {'value': 'danger-full-access', 'name': '完全权限'},
        ],
        'current': 'workspace-write',
        'defaultPreset': 'workspace-write',
        'writable': true,
      },
    });
    final res = await fut;
    expect(res, isNotNull);
    expect(work.permissionState.value, same(res), reason: 'loadPermission 成功即写入 notifier');
    expect(res!.options, hasLength(3));
    expect(res.options[1].value, 'workspace-write');
    expect(res.options[1].name, '工作区内修改');
    expect(res.options[1].description, '可修改工作区内文件');
    expect(res.current, 'workspace-write');
    expect(res.defaultPreset, 'workspace-write');
    expect(res.writable, isTrue);
  });

  test('② permission_changed 更新 current;错误 sessionId 不串台', () {
    work.subscribedId.value = 'S1';
    work.permissionState.value = _state(current: 'read-only');
    // 错误会话的广播:快照纹丝不动
    work.feedFrameForTest({'type': 'permission_changed', 'sessionId': 'S2', 'permission': 'danger-full-access'});
    expect(work.permissionState.value!.current, 'read-only');
    // 本会话:current 并入,options/writable 原样保留(copyWith)
    work.feedFrameForTest({'type': 'permission_changed', 'sessionId': 'S1', 'permission': 'danger-full-access'});
    final st = work.permissionState.value!;
    expect(st.current, 'danger-full-access');
    expect(st.options, hasLength(3));
    expect(st.writable, isTrue);
    expect(st.defaultPreset, 'workspace-write');
    // 空/缺 permission 字段不覆盖
    work.feedFrameForTest({'type': 'permission_changed', 'sessionId': 'S1', 'permission': ''});
    expect(work.permissionState.value!.current, 'danger-full-access');
  });

  test('③ work_select_permission ok:false → 返回 host reason;快照不变', () async {
    final frames = <Map<String, dynamic>>[];
    work.sendSinkForTest = frames.add;
    work.subscribedId.value = 'S1';
    work.permissionState.value = _state(current: 'read-only');
    final fut = work.selectPermission('danger-full-access');
    final req = frames.singleWhere((f) => f['type'] == 'work_select_permission');
    expect(req['sessionId'], 'S1');
    expect(req['permission'], 'danger-full-access');
    expect(req['reqId'], isNotEmpty);
    work.feedFrameForTest({
      'type': 'work_ack',
      'reqId': req['reqId'],
      'ok': false,
      'reason': '会话尚未激活，请先发送一条消息后再切换权限',
    });
    final err = await fut;
    expect(err, '会话尚未激活，请先发送一条消息后再切换权限', reason: '失败原因必须原样透传给 UI');
    expect(work.permissionState.value!.current, 'read-only', reason: '失败不覆盖本地快照');

    // 同一路径的反面:ok:true → copyWith(current: data['selected'])
    frames.clear();
    final fut2 = work.selectPermission('auto');
    final req2 = frames.singleWhere((f) => f['type'] == 'work_select_permission');
    work.feedFrameForTest({
      'type': 'work_ack',
      'reqId': req2['reqId'],
      'ok': true,
      'data': {
        'options': [
          {'value': 'auto', 'name': '自动审查'},
        ],
        'current': 'auto',
        'selected': 'auto',
        'writable': true,
      },
    });
    expect(await fut2, isNull);
    expect(work.permissionState.value!.current, 'auto', reason: '成功时 selected 并入快照 current');
    // ok:true 的 ack 带完整快照:options 整体替换 —— 宿主的档位目录可能随时增删
    // (实验插件挂载/卸载 auto),只并 current 会让卡片里的可选项长期陈旧。
    expect(work.permissionState.value!.options, hasLength(1), reason: 'ok:true 采纳 ack 的完整 options');
    expect(work.permissionState.value!.options.single.value, 'auto');
    expect(work.permissionState.value!.writable, isTrue);

    // 旧 host 的 ack 不带 options → 退回只并 current,已有档位列表保持
    frames.clear();
    final fut3 = work.selectPermission('read-only');
    final req3 = frames.singleWhere((f) => f['type'] == 'work_select_permission');
    work.feedFrameForTest({
      'type': 'work_ack',
      'reqId': req3['reqId'],
      'ok': true,
      'data': {'selected': 'read-only'},
    });
    expect(await fut3, isNull);
    expect(work.permissionState.value!.current, 'read-only');
    expect(work.permissionState.value!.options, hasLength(1), reason: '无 options 的 ack 不覆盖已有档位列表');
  });

  testWidgets('④ 旧 host 无 ack → 6s 超时返回 null,permissionState 保持 null 且不抛', (tester) async {
    final frames = <Map<String, dynamic>>[];
    work.sendSinkForTest = frames.add;
    work.subscribedId.value = 'S1';
    final fut = work.loadPermission();
    expect(frames, hasLength(1));
    // 不喂任何 ack——pump 推进超过 6s 触发 _request 的超时 Timer,onTimeout
    // 返回 null(FakeAsync 里 Timer 由 pump 驱动,见 work_model_sheet_test:134)
    await tester.pump(const Duration(seconds: 7));
    final res = await fut;
    expect(res, isNull);
    expect(work.permissionState.value, isNull, reason: '超时不许写脏快照');
  });

  test('⑤ WorkModelCatalog.search:空 query 原样 / 模型名命中 / provider 命中整组 / 无命中', () {
    final catalog = WorkModelCatalog(
      groups: [
        WorkModelGroup(id: 'deepseek', name: 'DeepSeek 官方', models: [
          WorkModelInfo(id: 'deepseek-chat', name: 'DeepSeek Chat', description: '日常问答首选'),
          WorkModelInfo(id: 'deepseek-reasoner', name: 'DeepSeek 推理', description: '复杂推理链路'),
        ]),
        WorkModelGroup(id: 'openai', name: 'OpenAI', models: [
          WorkModelInfo(id: 'gpt-5o', name: 'GPT-5o', description: '多模态旗舰'),
        ]),
      ],
    );
    // (1) 空/纯空白 query:返回原 groups(同一实例,顺序不变)
    expect(catalog.search(''), same(catalog.groups));
    expect(catalog.search('   '), same(catalog.groups));
    // (2) 模型名/描述命中:只保留命中 model,组内无关 model 被滤掉
    final byName = catalog.search('gpt');
    expect(byName, hasLength(1), reason: 'deepseek 组全不命中 → 整组不出现');
    expect(byName.single.id, 'openai');
    expect(byName.single.models.map((m) => m.id), ['gpt-5o']);
    final byDesc = catalog.search('复杂推理');
    expect(byDesc.single.id, 'deepseek');
    expect(byDesc.single.models.map((m) => m.id), ['deepseek-reasoner']);
    // (3) provider 的 name/id 命中:保留整组(含组内全部 model)
    final byProviderName = catalog.search('官方');
    expect(byProviderName.single.id, 'deepseek');
    expect(byProviderName.single.models, hasLength(2), reason: 'provider 命中 → 整组保留');
    final byProviderId = catalog.search('OPENAI'); // 大小写不敏感
    expect(byProviderId.single.id, 'openai');
    expect(byProviderId.single.models, hasLength(1));
    // (4) 无命中:只返回非空组 → 空列表
    expect(catalog.search('claude'), isEmpty);
  });
}
