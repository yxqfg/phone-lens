// Split-send / optimistic-row ordering tests.
//
// Covers the three behaviours the work_send contract gained:
//   ① a split send (bare `/command` + trailing body, or a skill prompt) keeps
//      its rows adjacent in clientOrdinal order no matter which ack lands
//      first — and the pending block anchors BEFORE the durable row of a later
//      local send (a command's run/ack routinely lands after its own body);
//   ② an ack that carries an EMPTY commandId settles/twin-joins the durable
//      command/run through the requestId instead of duplicating the row;
//   ③ an explicit `slashKind: 'skill'` optimistic bubble survives the durable
//      echo (still kind=user + slashKind=skill, asPrompt rides the frame).
//
// Harness mirrors work_command_bubble_test: a loopback ws server only for the
// `isConnected` guard, sendSinkForTest captures every outgoing frame, acks are
// injected through feedFrameForTest (never a real server round-trip).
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
    wsServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    wsServer!.listen((req) async {
      try {
        if (WebSocketTransformer.isUpgradeRequest(req)) {
          final ws = await WebSocketTransformer.upgrade(req);
          ws.listen((_) {}); // keep the handshake object referenced
        } else {
          req.response.statusCode = 404;
          await req.response.close();
        }
      } catch (_) {
        // a single failed upgrade must not fail the suite
      }
    });
  });

  tearDownAll(() async {
    await wsServer?.close(force: true);
  });

  tearDown(() {
    work.sendSinkForTest = null;
    work.detach();
  });

  void ack(
    Map<String, dynamic> frame, {
    bool ok = true,
    String? reason,
    Map<String, dynamic>? data,
  }) {
    work.feedFrameForTest({
      'type': 'work_ack',
      'reqId': frame['reqId'],
      'ok': ok,
      if (reason != null) 'reason': reason,
      'data': {'requestId': frame['requestId'], ...?data},
    });
  }

  /// Attach against the loopback socket, subscribe, and wait until send()'s
  /// connection guard passes (probe row is abandoned afterwards).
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
          },
        ]),
      });
      final store = LensStore(await SharedPreferences.getInstance());
      work.sendSinkForTest = (frame) {
        if (frame['type'] == 'work_send') ack(frame);
      };
      work.attach(store);
      work.subscribe('S');
      for (var i = 0; i < 200; i++) {
        final r = await work.send('/__probe__');
        if (r == null) {
          final row = work.items.value.firstWhere(
            (it) => it.kind == 'command' && it.text == '/__probe__',
          );
          work.abandonSend(row);
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      fail('本地回环 work websocket 未能在 4s 内握手');
    });
  }

  List<WorkItem> bodyRows() => work.items.value
      .where((it) => it.kind == 'user' || it.kind == 'command')
      .toList();

  testWidgets('① 同组乐观行按 ordinal 相邻，后发的正文 ack 先到也不漂移', (tester) async {
    await attachAndAwaitLink(tester);
    Map<String, dynamic>? heldCommand;
    work.sendSinkForTest = (frame) {
      if (frame['type'] != 'work_send') return;
      if (frame['clientOrdinal'] == 0) {
        heldCommand = frame; // hold the command's ack until after the body's
        return;
      }
      ack(frame);
    };

    final f0 = work.send(
      '/deploy',
      slashKind: 'command',
      clientGroupId: 'g1',
      clientOrdinal: 0,
    );
    final f1 = work.send('正文说明', clientGroupId: 'g1', clientOrdinal: 1);
    await f1; // body ack settled first

    var rows = bodyRows();
    expect(rows, hasLength(2), reason: '两条乐观行都应存在');
    expect(rows[0].kind, 'command');
    expect(rows[0].text, '/deploy');
    expect(rows[1].kind, 'user');
    expect(rows[1].text, '正文说明', reason: '正文 ack 先到也不得跑到命令上方');

    // frame passthrough: split identity rides work_send
    expect(heldCommand, isNotNull);
    expect(heldCommand!['clientGroupId'], 'g1');
    expect(heldCommand!['clientOrdinal'], 0);
    expect(heldCommand!['slashKind'], 'command');

    ack(heldCommand!);
    await f0;
    rows = bodyRows();
    expect(rows.map((r) => r.text).toList(), ['/deploy', '正文说明']);
    final keys = work.items.value.map((it) => it.key).toList();
    expect(keys.length, keys.toSet().length, reason: 'items key 必须唯一');
  });

  testWidgets('② 命令仍待确认时，其正文的 durable echo 已到：命令锚定在正文之前', (tester) async {
    await attachAndAwaitLink(tester);
    Map<String, dynamic>? heldCommand;
    String? bodyRid;
    work.sendSinkForTest = (frame) {
      if (frame['type'] != 'work_send') return;
      if (frame['clientOrdinal'] == 0) {
        heldCommand = frame;
        return;
      }
      bodyRid = frame['requestId']?.toString();
      ack(frame);
    };

    final f0 = work.send(
      '/deploy',
      slashKind: 'command',
      clientGroupId: 'g2',
      clientOrdinal: 0,
    );
    final f1 = work.send('被命令带上的正文', clientGroupId: 'g2', clientOrdinal: 1);
    await f1;
    expect(bodyRid, isNotNull);

    // durable user/message echo for the BODY lands while the command is still
    // pending (no durable command/run yet) — the old tail-append put the
    // command BELOW this durable row.
    work.debugIngestEventForTest({
      'type': 'user/message',
      'seq': 7,
      'time': 1700000000007,
      'data': {
        'message': {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': '被命令带上的正文'},
          ],
          'source': {'kind': 'user', 'rpcId': bodyRid},
        },
      },
    });

    var rows = bodyRows();
    expect(rows, hasLength(2), reason: '正文被 durable echo 收编，命令仍在待确认，不重复');
    expect(rows[0].kind, 'command');
    expect(rows[0].text, '/deploy');
    expect(rows[1].kind, 'user');
    expect(rows[1].seq, 7, reason: '正文已是 durable 行');
    expect(
      work.items.value.indexOf(rows[0]) < work.items.value.indexOf(rows[1]),
      isTrue,
      reason: '待确认命令必须锚定在后续本地发送产生的 durable 行之前',
    );

    ack(heldCommand!);
    await f0;
    rows = bodyRows();
    expect(rows.map((r) => r.text).toList(), [
      '/deploy',
      '被命令带上的正文',
    ], reason: '命令 ack 到达后顺序不得翻转');
  });

  testWidgets('③ ack 的 commandId 为空：command/run 用 requestId 配对，不产生重复行', (
    tester,
  ) async {
    await attachAndAwaitLink(tester);
    String? cmdRid;
    work.sendSinkForTest = (frame) {
      if (frame['type'] != 'work_send') return;
      cmdRid = frame['requestId']?.toString();
      // Real hosts may ack a command with an empty commandId (window-clipped
      // CommandRuntime). The row must still settle without a duplicate later.
      ack(
        frame,
        data: {
          'command': {'commandId': '', 'kind': 'success', 'text': '压缩完成'},
        },
      );
    };

    final err = await work.send(
      '/compact',
      slashKind: 'command',
      clientGroupId: 'g3',
    );
    expect(err, isNull);
    expect(cmdRid, isNotNull);
    // Empty id collapses to null, never the literal "" (pairing keys ignore it)
    expect(bodyRows().single.commandId, isNull);

    work.debugIngestEventForTest({
      'type': 'command/run',
      'seq': 10,
      'time': 1700000000010,
      'data': {
        'commandId': '',
        'name': 'compact',
        'args': '',
        'requestId': cmdRid,
      },
    });
    var cmds = work.items.value.where((it) => it.kind == 'command').toList();
    expect(cmds, hasLength(1), reason: 'run 必须配对 pending 行而不是新增一行');
    expect(cmds.single.key, 'pending-$cmdRid', reason: '配对后行身份（key）保持不变');
    expect(cmds.single.sendState, 'delivered');

    work.debugIngestEventForTest({
      'type': 'command/done',
      'seq': 11,
      'time': 1700000000011,
      'data': {
        'commandId': '',
        'kind': 'success',
        'text': '压缩完成',
        'requestId': cmdRid,
      },
    });
    cmds = work.items.value.where((it) => it.kind == 'command').toList();
    expect(cmds, hasLength(1), reason: 'run+done 必须合并为一行');
    expect(cmds.single.commandName, 'compact');
    expect(cmds.single.commandKind, 'success');
    // compact done text gets the 「已压缩对话」 suffix (existing behaviour)
    expect(cmds.single.commandText, contains('压缩完成'));

    // A later refold re-processes the same journal events — still one row.
    work.debugIngestEventForTest({
      'type': 'noop',
      'seq': 12,
      'data': <String, dynamic>{},
    });
    cmds = work.items.value.where((it) => it.kind == 'command').toList();
    expect(cmds, hasLength(1), reason: '重复 fold 不得复制已配对的命令');
    expect(cmds.single.key, 'pending-$cmdRid');
  });

  testWidgets(
    '③b ack 空 commandId + journal run 带 commandId（真实宿主形状）→ 按命令名唯一配对，不重复',
    (tester) async {
      await attachAndAwaitLink(tester);
      String? cmdRid;
      work.sendSinkForTest = (frame) {
        if (frame['type'] != 'work_send') return;
        cmdRid = frame['requestId']?.toString();
        // Host mints "" for exec.commandId when it is not a string.
        ack(
          frame,
          data: {
            'command': {'commandId': '', 'kind': 'success', 'text': '已执行'},
          },
        );
      };

      final err = await work.send(
        '/deploy-check',
        slashKind: 'command',
        clientGroupId: 'g3b',
      );
      expect(err, isNull);
      expect(cmdRid, isNotNull);

      // The session journal is written by the host's CommandRuntime and does
      // NOT carry the phone's requestId; it does carry the runtime commandId.
      work.debugIngestEventForTest({
        'type': 'command/run',
        'seq': 20,
        'time': 1700000000020,
        'data': {'commandId': 'cid-real', 'name': 'deploy-check', 'args': ''},
      });
      var cmds = work.items.value.where((it) => it.kind == 'command').toList();
      expect(cmds, hasLength(1), reason: '同名唯一 pending 行必须被 run 收编');
      expect(cmds.single.key, 'pending-$cmdRid', reason: '收编后行身份不变');
      expect(cmds.single.commandId, 'cid-real');

      work.debugIngestEventForTest({
        'type': 'command/done',
        'seq': 21,
        'time': 1700000000021,
        'data': {'commandId': 'cid-real', 'kind': 'success', 'text': '完成'},
      });
      work.debugIngestEventForTest({
        'type': 'noop',
        'seq': 22,
        'data': <String, dynamic>{},
      });
      cmds = work.items.value.where((it) => it.kind == 'command').toList();
      expect(cmds, hasLength(1), reason: '重复 fold 不得复制');
      expect(cmds.single.commandKind, 'success');
      expect(cmds.single.commandText, '完成');
    },
  );

  testWidgets(
    '④ slashKind=skill：乐观气泡为 user 行，durable echo / 再 fold 后仍保留 skill 类型',
    (tester) async {
      await attachAndAwaitLink(tester);
      String? skillRid;
      Map<String, dynamic>? sentFrame;
      work.sendSinkForTest = (frame) {
        if (frame['type'] != 'work_send') return;
        sentFrame = frame;
        skillRid = frame['requestId']?.toString();
        ack(frame);
      };

      final err = await work.send(
        '/my-skill 做点什么',
        slashKind: 'skill',
        clientGroupId: 'g4',
        clientOrdinal: 0,
      );
      expect(err, isNull);
      expect(sentFrame!['asPrompt'], isTrue, reason: 'skill 必须按 prompt 发送');
      expect(sentFrame!['slashKind'], 'skill');
      var rows = bodyRows();
      expect(rows, hasLength(1));
      expect(rows.single.kind, 'user', reason: 'skill 不是命令行');
      expect(rows.single.slashKind, 'skill');
      expect(rows.single.asPrompt, isTrue, reason: '重试必须继续带 asPrompt');

      work.debugIngestEventForTest({
        'type': 'user/message',
        'seq': 3,
        'time': 1700000000003,
        'data': {
          'message': {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': '/my-skill 做点什么'},
            ],
            'source': {'kind': 'user', 'rpcId': skillRid},
          },
        },
      });
      // Force a second rebuild from the journal (durable-only path).
      work.debugIngestEventForTest({
        'type': 'noop',
        'seq': 4,
        'data': <String, dynamic>{},
      });

      rows = bodyRows();
      expect(rows, hasLength(1), reason: 'durable echo 收编乐观行，不重影');
      expect(rows.single.kind, 'user');
      expect(
        rows.single.slashKind,
        'skill',
        reason: '快照恢复没有宿主 skill 字段时，不得把显式 skill 回落成普通命令',
      );
      expect(rows.single.seq, 3);
    },
  );

  testWidgets('⑤ lastCommandPlan：ack 的 commandPlan 可在 send 失败后读取，下一次 send 清空', (
    tester,
  ) async {
    await attachAndAwaitLink(tester);
    var first = true;
    work.sendSinkForTest = (frame) {
      if (frame['type'] != 'work_send') return;
      if (first) {
        first = false;
        ack(
          frame,
          ok: false,
          reason: '需要拆分',
          data: {
            'commandPlan': {'action': 'split', 'reason': '命令不接受正文'},
          },
        );
        return;
      }
      ack(frame);
    };

    final err = await work.send(
      '/deploy 正文',
      slashKind: 'command',
      clientGroupId: 'g5',
    );
    expect(err, '需要拆分');
    expect(work.lastCommandPlan, isNotNull);
    expect(work.lastCommandPlan!['action'], 'split');
    expect(work.commandPlanReason, '命令不接受正文');
    expect(work.lastCommandPlanReason, '命令不接受正文');

    final err2 = await work.send('普通正文');
    expect(err2, isNull);
    expect(work.lastCommandPlan, isNull, reason: '新的 send 必须清掉上一次的 plan');
    expect(work.commandPlanReason, isNull);
  });

  testWidgets(
    '⑥ 裸命令（调用方不传 group）默认按 requestId/ordinal=0 成组：正文 durable 先到，命令仍在正文之前',
    (tester) async {
      await attachAndAwaitLink(tester);
      Map<String, dynamic>? cmdFrame;
      String? bodyRid;
      work.sendSinkForTest = (frame) {
        if (frame['type'] != 'work_send') return;
        if (frame['slashKind'] == 'command' || frame['text'] == '/deploy') {
          cmdFrame = frame;
        } else {
          bodyRid = frame['requestId']?.toString();
        }
        ack(frame);
      };

      final f0 = work.send('/deploy'); // bare command: no group/ordinal passed
      final f1 = work.send('普通正文');
      await f0;
      await f1;
      expect(cmdFrame, isNotNull);
      final cmd = cmdFrame!;
      expect(
        cmd['clientGroupId'],
        cmd['requestId'],
        reason: '裸命令默认以 requestId 成组，frame 必须透传',
      );
      expect(cmd['clientOrdinal'], 0);
      expect(bodyRid, isNotNull);

      // The body's durable echo lands while the command is still waiting for
      // its journal event — the command must be anchored BEFORE this row.
      work.debugIngestEventForTest({
        'type': 'user/message',
        'seq': 7,
        'time': 1700000000007,
        'data': {
          'message': {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': '普通正文'},
            ],
            'source': {'kind': 'user', 'rpcId': bodyRid},
          },
        },
      });
      final rows = bodyRows();
      expect(rows, hasLength(2));
      expect(rows[0].kind, 'command');
      expect(rows[0].text, '/deploy');
      expect(rows[1].kind, 'user');
      expect(rows[1].seq, 7);
      expect(
        rows[0].clientGroupId,
        rows[0].requestId,
        reason: '裸命令的稳定组必须留在乐观行上',
      );
    },
  );

  testWidgets(
    '⑦ 无本地 send 元数据的 durable Skill 消息：目录加载后回填 slashKind=skill（只精确首 token）',
    (tester) async {
      await attachAndAwaitLink(tester);
      // Durable history from a previous run: no _clientSends entry at all.
      work.debugIngestEventForTest({
        'type': 'user/message',
        'seq': 5,
        'time': 1700000000005,
        'data': {
          'message': {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': '/code-review 看下改动'},
            ],
            'source': {'kind': 'user', 'rpcId': 'foreign-1'},
          },
        },
      });
      work.debugIngestEventForTest({
        'type': 'user/message',
        'seq': 6,
        'time': 1700000000006,
        'data': {
          'message': {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': '/code-rev 前缀不算'},
            ],
            'source': {'kind': 'user', 'rpcId': 'foreign-2'},
          },
        },
      });
      expect(
        work.items.value
            .where((it) => it.kind == 'user')
            .every((it) => it.slashKind == null),
        isTrue,
        reason: '目录未加载前没有 skill 类型信息',
      );

      work.sendSinkForTest = (frame) {
        if (frame['type'] != 'commands_list') return;
        work.feedFrameForTest({
          'type': 'work_ack',
          'reqId': frame['reqId'],
          'ok': true,
          'data': {
            'commands': [
              {'name': 'compact', 'description': '压缩'},
            ],
            'skills': [
              {'name': 'code-review', 'description': '审查'},
            ],
          },
        });
      };
      final catalog = await work.loadCommands(force: true);
      expect(catalog, isNotNull);
      expect(catalog!.where((c) => c.isSkill).map((c) => c.name), [
        'code-review',
      ]);

      var users = work.items.value.where((it) => it.kind == 'user').toList();
      final skill = users.firstWhere(
        (it) => it.text.startsWith('/code-review '),
      );
      expect(skill.slashKind, 'skill', reason: '目录加载后回填 skill');
      final prefixOnly = users.firstWhere(
        (it) => it.text.startsWith('/code-rev '),
      );
      expect(prefixOnly.slashKind, isNull, reason: '只做精确首 token 匹配，不猜前缀');

      // The rule must survive a later refold (not just mutate the current list).
      work.debugIngestEventForTest({
        'type': 'noop',
        'seq': 8,
        'data': <String, dynamic>{},
      });
      users = work.items.value.where((it) => it.kind == 'user').toList();
      expect(
        users.firstWhere((it) => it.text.startsWith('/code-review ')).slashKind,
        'skill',
      );
      expect(
        users.firstWhere((it) => it.text.startsWith('/code-rev ')).slashKind,
        isNull,
      );
    },
  );
}
