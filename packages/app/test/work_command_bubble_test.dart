// 需求5 命令气泡与 compact 单测 —— send() 的乐观命令行必须"立即"出现在
// items（改动1：send 里的 _publishItems → _refold，命令没有 host live 回显，
// _publishItems 不折 _pendingRows，旧实现命令气泡永远等不到第一次 refold）；
// ack 回 commandId 后仍只有一条命令行（ValueKey 不冲突）；durable
// command/run + command/done 按 commandId 合并（用例③），compact 的 done
// 文案带「已压缩对话」字样（改动4）。
// harness 仿 work_interaction_test 的 sendSinkForTest/debugIngestEventForTest
// 范式。差异：send() 入口有 isConnected 守卫（work_store:2158），测试缝替代
// 不了这一项 —— 用例①②在本地回环起一个只做 ws 握手升级的 HttpServer，
// LensStore mock prefs 指向它，attach 后 send() 守卫真实通过；store 的发送
// 全部被 sendSinkForTest 拦截（sink 优先于 socket），ack 经 feedFrameForTest
// 注入，不依赖服务端收发任何业务帧。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart' show LensStore;
import 'package:lens_mate/features/work/work_store.dart';

void main() {
  final work = WorkStore.instance;
  HttpServer? wsServer;

  setUpAll(() async {
    // 只做握手升级的 ws 服务端：isConnected => _ws != null（work_socket:66），
    // _ws 在 await ws.ready 成功后赋值（work_socket:111）——握手完成即满足
    // send() 守卫。业务帧一来一回都走测试缝，服务端保持静默即可。
    wsServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    wsServer!.listen((req) async {
      try {
        if (WebSocketTransformer.isUpgradeRequest(req)) {
          final ws = await WebSocketTransformer.upgrade(req); // 握手后保持连接不关
          ws.listen((_) {}); // 保持引用，防握手对象静默回收
        } else {
          req.response.statusCode = 404;
          await req.response.close();
        }
      } catch (_) {
        // 单个升级失败不影响其他用例（tearDownAll force close 兜底）
      }
    });
  });

  tearDownAll(() async {
    await wsServer?.close(force: true);
  });

  tearDown(() {
    work.sendSinkForTest = null;
    work.detach(); // cancel snapshot/ping timers + 清全部 in-memory 状态
  });

  /// send() 的自动 ack 响应器：每个 work_send 立即回 ok（不带 command 字段
  /// → 行停在 'sent'）。让 _request 的 completer 同步完成，避免 300s
  /// Future.timeout timer 泄漏到 FakeAsync 的 pending-timer 检查。
  void autoAckSink(Map<String, dynamic> frame) {
    if (frame['type'] == 'work_send') {
      work.feedFrameForTest({
        'type': 'work_ack',
        'reqId': frame['reqId'],
        'ok': true,
        'data': {'requestId': frame['requestId']},
      });
    }
  }

  /// mock prefs 指向回环服务 → attach → 探针轮询等握手。探针 send('/...')
  /// 返回 '未连接接收端' = 守卫未过（无副作用）；返回 null = 守卫已过且
  /// 探针命令行已乐观插入 —— abandonSend 清掉探针行再交还用例。
  Future<void> attachAndAwaitLink(WidgetTester tester) async {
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
      final store = LensStore(await SharedPreferences.getInstance());
      work.sendSinkForTest = autoAckSink;
      work.attach(store);
      // 守卫的第一项是 subscribedId == null（send:2158）——先 subscribe，
      // 探针的 '未连接接收端' 才唯一对应握手未完成
      work.subscribe('S');
      for (var i = 0; i < 200; i++) {
        final r = await work.send('/__probe__');
        if (r == null) {
          // 探针行已折入 items（sendState='sent'）——abandon 还原干净现场
          final row = work.items.value
              .firstWhere((it) => it.kind == 'command' && it.text == '/__probe__');
          work.abandonSend(row);
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20)); // 真实握手等待
      }
      fail('本地回环 work websocket 未能在 4s 内握手（send 守卫未通过）');
    });
  }

  testWidgets('① send 命令后 items 立刻含 kind==command 行（乐观插入即 refold）', (tester) async {
    await attachAndAwaitLink(tester);
    work.sendSinkForTest = autoAckSink;
    final fut = work.send('/fold-flag');
    // send() 的同步段已完成乐观插入 + _refold（改动1），无需 pump —— 旧实现
    // 这里 items 为空（_publishItems 只拷贝列表不折 _pendingRows）。
    final cmds = work.items.value.where((it) => it.kind == 'command').toList();
    expect(cmds, hasLength(1), reason: '改动1：send 同步段即折入乐观命令行');
    expect(cmds.single.text, '/fold-flag');
    expect(cmds.single.commandName, 'fold-flag');
    expect(cmds.single.sendState, 'sent', reason: 'sink 自动 ack 已同步消化');
    await fut; // ack 已回，Future 立即完成（无 timeout timer 泄漏）
    await tester.pump();
  });

  testWidgets('② ack 回 commandId 后仍只有一条命令行（items key 无重复）', (tester) async {
    await attachAndAwaitLink(tester);
    Map<String, dynamic>? sentFrame;
    work.sendSinkForTest = (frame) {
      if (frame['type'] == 'work_send') {
        sentFrame = frame;
        // 形状按 _ingestAck 消费端：data.requestId 定位乐观行，data.command
        // 携带 commandId/kind/text（work_store:855-859）
        work.feedFrameForTest({
          'type': 'work_ack',
          'reqId': frame['reqId'],
          'ok': true,
          'data': {
            'requestId': frame['requestId'],
            'command': {'commandId': 'cid-a', 'kind': 'success', 'text': '压缩完成'},
          },
        });
      }
    };
    final r = await work.send('/compact');
    expect(r, isNull, reason: 'ack ok:true → send 无错误');
    expect(sentFrame, isNotNull);
    final cmds = work.items.value.where((it) => it.kind == 'command').toList();
    expect(cmds, hasLength(1), reason: 'ack settle + _refold 不复制命令行');
    expect(cmds.single.commandId, 'cid-a');
    expect(cmds.single.sendState, 'delivered', reason: '命令 ack 即终态（work_store:852-859）');
    // 列表 ValueKey 不冲突 ⇔ items 全部 key 唯一
    final keys = work.items.value.map((it) => it.key).toList();
    expect(keys.length, keys.toSet().length, reason: 'ValueKey 冲突会让 ListView 直接抛异常');
  });

  test('③ durable command/run + command/done 按 commandId 合并；compact 文案带「已压缩对话」', () {
    work.sendSinkForTest = (_) {};
    work.subscribe('S');
    // 形状仿真实宿主 durable journal（command/run 先行，done 随后；seq>=0）
    work.debugIngestEventForTest({
      'type': 'command/run',
      'seq': 10,
      'time': 1700000000010,
      'data': {'commandId': 'cid-9', 'name': 'compact', 'args': ''},
    });
    work.debugIngestEventForTest({
      'type': 'command/done',
      'seq': 11,
      'time': 1700000000011,
      'data': {'commandId': 'cid-9', 'kind': 'success', 'text': '压缩完成'},
    });
    final cmds = work.items.value.where((it) => it.kind == 'command').toList();
    expect(cmds, hasLength(1), reason: 'run+done 按 commandId 合并为一行，不重复');
    expect(cmds.single.commandId, 'cid-9');
    expect(cmds.single.key, 'cmd-cid-9', reason: 'journal 折叠行的稳定 key');
    expect(cmds.single.commandName, 'compact');
    expect(cmds.single.commandKind, 'success');
    // 改动4：compact 的 done 行文案带「已压缩对话」字样（_CommandBubble 成功
    // 态展示 commandText，非空时覆盖兜底的「已执行」）
    expect(cmds.single.commandText, contains('已压缩对话'));
  });

  testWidgets('④ 技能发送失败后重试:asPrompt 与 slashKind=skill 都不丢', (tester) async {
    await attachAndAwaitLink(tester);
    final sent = <Map<String, dynamic>>[];
    var fail = true;
    work.sendSinkForTest = (frame) {
      if (frame['type'] != 'work_send') return;
      sent.add(Map<String, dynamic>.from(frame));
      work.feedFrameForTest({
        'type': 'work_ack',
        'reqId': frame['reqId'],
        'ok': !fail,
        if (fail) 'reason': '发送失败',
        'data': {'requestId': frame['requestId']},
      });
      fail = false;
    };

    final err = await work.send('/code-review 看下', asPrompt: true, slashKind: 'skill');
    expect(err, '发送失败');
    final row = work.items.value.firstWhere((i) => i.slashKind == 'skill');
    expect(row.asPrompt, isTrue, reason: '乐观技能行必须保留 asPrompt');
    expect(row.kind, 'user', reason: '技能是普通 user 行,不是 command');

    await work.retry(row);
    expect(sent, hasLength(2));
    expect(sent[1]['asPrompt'], isTrue, reason: '重试不能退化成命令执行');
    expect(sent[1]['slashKind'], 'skill', reason: '重试必须保留技能身份');
  });
}
