// 提问回合的答案提升 + 问题 4（正文折叠）验收用例。
//
// 接口契约（group「接口契约」）：
// - WorkItem.callId 只落在 tool 行（tool/call 与孤儿 tool/result 都带），
//   assistant/user/turnGroup 行一律 null
// - WorkTurnGroup.answer/trailerIsTool：提问阻塞的回合在 _exposePlan 后把
//   正文留痕在 answer；trailerIsTool 跟随组内最新行（正文 false / 工具 true）
// - 提问卡片先到不触发 _refold；随后 tool/call echo 才是折叠触发器
// - 回合结束仍把最终答案提升为 turnwrap 之后的顶层 assistant 行：notes 被
//   移空后，定位条摘要（workRailSummaryFor）改为回退 g.answer
//
// 问题 4（group「问题 4：正文折叠」）是**窄修**：只有提问阻塞/待答的回合
// 全量提升 assistant 正文；普通回合保留 work_fold_test ④ 的「只提升最后一条
// 非空 note」语义（不是桌面 foldedReplies='all' 的完全对齐）。
import 'package:flutter_test/flutter_test.dart';

import 'package:lens_mate/features/work/work_store.dart';

void main() {
  final work = WorkStore.instance;

  tearDown(() {
    work.sendSinkForTest = null;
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

  Map<String, dynamic> ev(int seq, String type, Map<String, dynamic> data) =>
      {'type': type, 'seq': seq, 'time': 1700000000000 + seq, 'data': data};

  void ingest(int seq, String type, Map<String, dynamic> data) =>
      work.debugIngestEventForTest(ev(seq, type, data));

  /// 实时 tool/call echo（seq=-1）——没有 durable 双胞胎时每趟 refold 都会重折，
  /// 只在「单回合/专门验证 echo 触发」的用例里使用。
  void toolEcho(Map<String, dynamic> data) =>
      work.debugIngestEventForTest({'type': 'tool/call', 'seq': -1, 'data': data});

  void feedStreamStart(String sessionId, int turn) => work.feedFrameForTest({
        'type': 'stream_frame',
        'sessionId': sessionId,
        'frame': {'type': 'start', 'attemptId': 'm', 'revision': 1, 'turn': turn, 'step': 1},
      });

  void questionCard({required String id, String? callId, String sessionId = 'S'}) =>
      work.feedFrameForTest({
        'type': 'approval_request',
        'sessionId': sessionId,
        'id': id,
        'kind': 'question',
        'toolName': 'ask_user_question',
        'callId': callId,
        'questions': [
          {
            'id': 'q0',
            'question': '选哪个?',
            'options': [
              {'label': 'A'},
              {'label': 'B'},
            ],
          }
        ],
      });

  Map<String, dynamic> note(String text) => {
        'message': {
          'content': [
            {'type': 'text', 'text': text}
          ]
        },
      };

  List<WorkItem> turnWraps() => work.items.value.where((r) => r.kind == 'turnGroup').toList();

  List<String> assistantTexts() =>
      work.items.value.where((r) => r.kind == 'assistant').map((r) => r.text).toList();

  group('接口契约', () {
    test('① callId 只属于 tool 行：call 与孤儿 result 携带，user/assistant/turnGroup 为 null', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      work.debugIngestEventForTest(userEvent(0, '提问', 'r0'));
      ingest(1, 'turn/start', {'turn': 1});
      ingest(2, 'tool/call', {'callId': 'c1', 'name': 'ask_user_question', 'arguments': '{"question":"选哪个?"}'});
      // 结果行的 call 落在分页窗口外 → 孤儿 result 也必须保留 callId（配对线索）
      ingest(3, 'tool/result', {'callId': 'c2', 'message': {'content': [{'type': 'text', 'text': 'A'}]}});
      ingest(4, 'assistant/message', note('最终答复'));
      ingest(5, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});

      final g = turnWraps().single.group!;
      expect(g.toolRows.map((t) => t.callId).toList(), ['c1', 'c2']);
      expect(g.toolRows.first.toolName, 'ask_user_question');
      expect(g.toolRows.last.toolName, '(result)');

      final user = work.items.value.singleWhere((r) => r.kind == 'user');
      expect(user.callId, isNull, reason: 'user 行不得写入 callId');
      final answer = work.items.value.singleWhere((r) => r.kind == 'assistant');
      expect(answer.callId, isNull, reason: 'assistant 行不得写入 callId');
      expect(turnWraps().single.callId, isNull, reason: 'turnGroup 包装行不得写入 callId');
    });

    test('② 提问回合答案提升：notes 清空、答案仍是 turnwrap 之后的顶层 assistant 行', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      ingest(1, 'turn/start', {'turn': 1});
      ingest(2, 'tool/call', {'callId': 'c1', 'name': 'ask_user_question', 'arguments': '{}'});
      ingest(3, 'tool/result', {'callId': 'c1', 'message': {'content': [{'type': 'text', 'text': 'A'}]}});
      ingest(4, 'assistant/message', note('最终答复'));
      ingest(5, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});

      final wrap = turnWraps().single;
      final g = wrap.group!;
      expect(g.notes, isEmpty, reason: '唯一非空 note 已提升出组——定位条摘要必须回退 g.answer');
      final idx = work.items.value.indexOf(wrap);
      final after = work.items.value.sublist(idx + 1);
      expect(after, hasLength(1));
      expect(after.single.kind, 'assistant');
      expect(after.single.text, '最终答复', reason: '答案气泡沿用顶层 assistant 行，不需要新渲染分支');
      // 问题 4 已落地：提问回合的判定是粘性的，答案行同时留痕在组上供定位条
      // 摘要回退（work_store _exposePlan）；trailerIsTool 已回到正文行。
      expect(g.answer.map((a) => a.text).toList(), ['最终答复']);
      expect(g.trailerIsTool, isFalse);
    });

    test('③ 提问卡片先到不触发 _refold；随后 tool/call echo 触发折叠', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      final before = work.items.value;
      questionCard(id: 'q1', callId: 'c1');
      expect(work.pendingRequests.value, hasLength(1), reason: '卡片照常入列');
      expect(identical(work.items.value, before), isTrue, reason: '卡片先到不得触发 _refold（本批契约）');

      // 后续 tool/call echo 才是折叠触发器（无 turn 标记 → 平铺 tool 行）
      toolEcho({'callId': 'c1', 'name': 'ask_user_question', 'arguments': '{}'});
      final tools = work.items.value.where((r) => r.kind == 'tool').toList();
      expect(tools, hasLength(1), reason: 'echo 触发折叠，卡片对应的工具行落进时间线');
      expect(tools.single.callId, 'c1');

      // 结算同样只摘卡、不重折
      final afterEcho = work.items.value;
      work.feedFrameForTest({'type': 'approval_resolved', 'sessionId': 'S', 'id': 'q1'});
      expect(work.pendingRequests.value, isEmpty);
      expect(identical(work.items.value, afterEcho), isTrue, reason: '卡片结算本批不新增 _refold');
    });

    test('④ WorkTurnGroup 接口默认值：answer 空、trailerIsTool false', () {
      final g = WorkTurnGroup(key: 't1', startSeq: 0, turn: 1);
      expect(g.answer, isEmpty);
      expect(g.trailerIsTool, isFalse);
    });

    test('⑤ 无组孤儿 result 平铺时仍带 callId', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      ingest(5, 'tool/result', {'callId': 'c9', 'message': {'content': [{'type': 'text', 'text': 'ok'}]}});
      final t = work.items.value.singleWhere((r) => r.kind == 'tool');
      expect(t.toolName, '(result)');
      expect(t.callId, 'c9');
    });
  });

  group('问题 4：正文折叠（验收用例 ①-⑧ + 加固 ⑨）', () {
    test('P4-① 提问待答（open 回合）：assistant×2 + ask 工具结尾 → 正文全部提升到组外', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      ingest(1, 'turn/start', {'turn': 1});
      ingest(2, 'assistant/message', note('方案一'));
      ingest(3, 'assistant/message', note('方案二'));
      ingest(4, 'tool/call', {'callId': 'q1', 'name': 'ask_user_question', 'arguments': '{}'});

      final wrap = turnWraps().single;
      final g = wrap.group!;
      expect(g.open, isTrue, reason: 'ask 是阻塞工具，回答前 turn/end 不会到');
      expect(g.notes, isEmpty, reason: '正文行不属于折叠组');
      expect(g.answer.map((a) => a.text).toList(), ['方案一', '方案二']);
      expect(g.toolRows.single.callId, 'q1');
      expect(assistantTexts(), ['方案一', '方案二'], reason: '主列表保留方案正文气泡');
      final idx = work.items.value.indexOf(wrap);
      expect(work.items.value.sublist(idx + 1).map((r) => r.kind).toList(), ['assistant', 'assistant'],
          reason: '提升行排在 turnwrap 之后，界面沿用 _AssistantBubble');
    });

    test('P4-② 回答续写 + turn/end：方案仍气泡、不重复、组内只剩工具行', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      ingest(1, 'turn/start', {'turn': 1});
      ingest(2, 'assistant/message', note('方案一'));
      ingest(3, 'assistant/message', note('方案二'));
      ingest(4, 'tool/call', {'callId': 'q1', 'name': 'ask_user_question', 'arguments': '{}'});
      // 用户回答 → 模型续写 → 回合闭合
      ingest(10, 'tool/result', {'callId': 'q1', 'message': {'content': [{'type': 'text', 'text': 'A'}]}});
      ingest(11, 'assistant/message', note('补充结论'));
      ingest(12, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});

      final wrap = turnWraps().single;
      final g = wrap.group!;
      expect(g.endReason, 'completed');
      expect(g.notes, isEmpty, reason: '全部正文行都在组外');
      expect(g.answer.map((a) => a.text).toList(), ['方案一', '方案二', '补充结论'], reason: '粘性提升延续到续写正文');
      expect(g.toolRows, hasLength(1), reason: 'result 更新已有 call 行，不新增孤儿行');
      expect(assistantTexts(), ['方案一', '方案二', '补充结论'], reason: '每段正文只出现一次，不重复');
      final after = work.items.value.sublist(work.items.value.indexOf(wrap) + 1);
      expect(after.map((r) => r.text).toList(), ['方案一', '方案二', '补充结论']);
    });

    test('P4-③ 普通回合：带 tool-call 的叙述留组，纯文本正文提升', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      ingest(1, 'turn/start', {'turn': 1});
      ingest(2, 'tool/call', {'callId': 'c1', 'name': 'read', 'arguments': '{}'});
      ingest(3, 'assistant/message', {
        'message': {'role': 'assistant', 'content': [
          {'type': 'text', 'text': '中间叙述'},
          {'type': 'tool-call', 'toolCallId': 'c1', 'name': 'read', 'arguments': '{}'},
        ]}
      });
      ingest(4, 'assistant/message', note('最终答案'));
      ingest(5, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});

      final g = turnWraps().single.group!;
      expect(g.notes.map((n) => n.text).toList(), ['中间叙述'], reason: '带 tool-call 的叙述留在组内');
      expect(g.answer.map((a) => a.text).toList(), ['最终答案'], reason: '纯文本正文提升到组外');
      expect(work.items.value.last.kind, 'assistant');
      expect(work.items.value.last.text, '最终答案');
    });

    test('P4-④ 中断/超时回合：中断（逐事件）与超时（快照单趟）都保持提升', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      // (a) 中断：逐事件折叠，提升由 open 阶段的粘性延续
      ingest(1, 'turn/start', {'turn': 1});
      ingest(2, 'assistant/message', note('方案一'));
      ingest(3, 'assistant/message', note('方案二'));
      ingest(4, 'tool/call', {'callId': 'q1', 'name': 'ask_user_question', 'arguments': '{}'});
      ingest(5, 'agent/error', {'error': '连接中断'});
      ingest(6, 'turn/end', {'turn': 1, 'reason': {'kind': 'interrupted'}});

      var wrap = turnWraps().single;
      var g = wrap.group!;
      expect(g.endReason, 'interrupted');
      expect(g.answer.map((a) => a.text).toList(), ['方案一', '方案二']);
      expect(g.notes.map((n) => n.text).toList(), ['连接中断'], reason: 'agent/error 是过程行，留在折叠组');
      expect(work.items.value.sublist(work.items.value.indexOf(wrap) + 1).map((r) => r.text).toList(),
          ['方案一', '方案二']);

      // (b) 超时：快照单趟折叠，没有先前的 open 粘性——closeGroup 内必须自己判定
      work.detach();
      work.subscribe('S');
      work.feedFrameForTest({
        'type': 'session_snapshot',
        'sessionId': 'S',
        'hasMore': false,
        'events': [
          ev(1, 'turn/start', {'turn': 1}),
          ev(2, 'assistant/message', note('方案甲')),
          ev(3, 'assistant/message', note('方案乙')),
          ev(4, 'tool/call', {'callId': 'q1', 'name': 'ask_user_question', 'arguments': '{}'}),
          ev(5, 'turn/end', {'turn': 1, 'reason': {'kind': 'timed'}}),
        ],
      });

      wrap = turnWraps().single;
      g = wrap.group!;
      expect(g.endReason, 'timed');
      expect(g.notes, isEmpty);
      expect(g.answer.map((a) => a.text).toList(), ['方案甲', '方案乙']);
      expect(assistantTexts(), ['方案甲', '方案乙']);
    });

    test('P4-⑤ 卡片先到、tool/call echo 后到：echo 触发提升（不依赖 interaction handler）', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      ingest(1, 'turn/start', {'turn': 1});
      ingest(2, 'assistant/message', note('待答方案'));
      final beforeCard = work.items.value;
      questionCard(id: 'q1', callId: 'q1');
      expect(work.pendingRequests.value, hasLength(1));
      expect(identical(work.items.value, beforeCard), isTrue, reason: '卡片帧本身不重折（契约）');
      expect(assistantTexts(), isEmpty, reason: '此刻正文仍在折叠组内');

      toolEcho({'callId': 'q1', 'name': 'ask_user_question', 'arguments': '{}'});
      final g = turnWraps().single.group!;
      expect(g.answer.map((a) => a.text).toList(), ['待答方案']);
      expect(assistantTexts(), ['待答方案'], reason: 'echo 的 _refold 完成提升');
    });

    test('P4-⑥ 只有 reasoning 块不提升；reasoning+text 混排取 text（真机事件形状）', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      // (a) reasoning-only：不进正文通道、不提升；需求3:进折叠组 reasoningRows
      // 「思考 N 段」小节(纯思考回合不再整条被吞,但也绝不变成 answer)
      ingest(1, 'turn/start', {'turn': 1});
      ingest(2, 'assistant/message', {
        'message': {
          'content': [
            {'type': 'reasoning', 'text': '思考链'}
          ]
        }
      });
      ingest(3, 'tool/call', {'callId': 'q1', 'name': 'ask_user_question', 'arguments': '{}'});

      var g = turnWraps().single.group!;
      expect(g.notes, isEmpty);
      expect(g.answer, isEmpty);
      expect(assistantTexts(), isEmpty, reason: 'reasoning 块不进正文通道,更不提升为 answer');
      expect(g.reasoningRows, hasLength(1), reason: '需求3:reasoning 块归组 reasoningRows(旧实现整条被吞)');
      expect(g.reasoningRows.single.text, '思考链');
      expect(g.reasoningChars, '思考链'.length);
      expect(g.categoryCounts['思考'], 1, reason: '需求3:分类摘要计入「思考」= 段数');

      // (b) 真机形状（.tmp-host-forward-probe/snapshots.json 的 assistant/message：
      // content=[{type:'reasoning'},{type:'text'}]）→ 取 text 块作为正文并提升；
      // 需求3:空白占位段('\n\n' trim 后为空)不入 reasoningRows
      work.detach();
      work.subscribe('S');
      ingest(1, 'turn/start', {'turn': 2});
      ingest(2, 'assistant/message', {
        'message': {
          'content': [
            {'type': 'reasoning', 'text': '\n\n'},
            {'type': 'text', 'text': '做完了。EXE 已在桌面：**BiliFocus.exe**（单文件，44MB）。'},
          ]
        }
      });
      ingest(3, 'tool/call', {'callId': 'q2', 'name': 'ask_user_question', 'arguments': '{}'});

      g = turnWraps().single.group!;
      expect(g.answer.map((a) => a.text).toList(), ['做完了。EXE 已在桌面：**BiliFocus.exe**（单文件，44MB）。'],
          reason: 'answer 正文来自 type==text 块，reasoning 空白段不入列');
      expect(assistantTexts(), ['做完了。EXE 已在桌面：**BiliFocus.exe**（单文件，44MB）。']);
      expect(g.reasoningRows, isEmpty, reason: '需求3:trim 空白的占位思维链段不计段');
      expect(g.categoryCounts['思考'], isNull);
    });

    test('P4-⑦ 无 turn/start 的合成组：待答卡 callId 匹配工具行 → 提升', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      feedStreamStart('S', 2); // durable turn/start 落在分页窗口外
      ingest(2, 'assistant/message', note('方案A'));
      ingest(3, 'assistant/message', note('方案B'));
      questionCard(id: 'q1', callId: 'q1');
      toolEcho({'callId': 'q1', 'name': 'ask_user_question', 'arguments': '{}'});

      final wrap = turnWraps().single;
      final g = wrap.group!;
      expect(g.key, 't2');
      expect(g.notes, isEmpty);
      expect(g.answer.map((a) => a.text).toList(), ['方案A', '方案B']);
      final after = work.items.value.sublist(work.items.value.indexOf(wrap) + 1);
      expect(after.map((r) => r.text).toList(), ['方案A', '方案B']);
    });

    test('P4-⑧ timed 模式 callId 不匹配：旧回合待答卡不误提升新回合', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      ingest(1, 'turn/start', {'turn': 1});
      ingest(2, 'assistant/message', note('旧回合方案'));
      ingest(3, 'tool/call', {'callId': 'q1', 'name': 'ask_user_question', 'arguments': '{}'});
      questionCard(id: 'q1', callId: 'q1');
      ingest(4, 'turn/end', {'turn': 1, 'reason': {'kind': 'timed'}});

      // 新回合：旧卡仍待答（timed 模式的残留卡），其 callId 不属于本回合
      ingest(10, 'turn/start', {'turn': 2});
      ingest(11, 'assistant/message', note('新回合叙述'));
      ingest(12, 'tool/call', {'callId': 'c9', 'name': 'grep', 'arguments': '{}'});

      final wraps = turnWraps();
      expect(wraps, hasLength(2));
      final oldG = wraps.first.group!;
      final newG = wraps.last.group!;
      expect(oldG.answer.map((a) => a.text).toList(), ['旧回合方案'], reason: '旧回合的提升保持不变');
      expect(newG.answer, isEmpty, reason: '旧卡 callId 与 c9 不匹配，新回合不得提升');
      expect(newG.notes.map((n) => n.text).toList(), ['新回合叙述']);
      expect(assistantTexts(), ['旧回合方案'], reason: '主列表只有旧回合的方案气泡');
    });

    test('P4-⑨ 加固：A 会话的粘性判定不串进 B 会话同号 turn', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('A');
      ingest(1, 'turn/start', {'turn': 1});
      ingest(2, 'assistant/message', note('A 方案'));
      ingest(3, 'tool/call', {'callId': 'q1', 'name': 'ask_user_question', 'arguments': '{}'});
      expect(assistantTexts(), ['A 方案'], reason: 'A 会话提问待答，正文已提升');

      work.subscribe('B');
      ingest(1, 'turn/start', {'turn': 1});
      ingest(2, 'assistant/message', note('B 叙述'));
      ingest(3, 'tool/call', {'callId': 'c9', 'name': 'grep', 'arguments': '{}'});

      final g = turnWraps().single.group!;
      expect(g.notes.map((n) => n.text).toList(), ['B 叙述'], reason: 'B 的同号 turn 不得继承 A:t1 的粘性判定');
      expect(g.answer, isEmpty);
      expect(assistantTexts(), isEmpty);
    });
  });

  // 0.4.0 progress-updates 回归：模型几乎每个 step 都输出「带 tool-call 的
  // 1-2 句进度」。提问回合只能提升与 ask 同 step 的方案正文；回答续写后的
  // 进度句必须留在组内折叠（旧实现 _planExposed 粘性全量提升会把它们全部
  // 平铺成顶层气泡，退出 App 重进（detach 清内存态）才恢复折叠）。
  group('进度更新回归（0.4.0）', () {
    Map<String, dynamic> amStep(
      int seq,
      int turn,
      int step,
      String text, {
      String? tool,
    }) =>
        {
          'turn': turn,
          'step': step,
          'message': {
            'role': 'assistant',
            'content': [
              {'type': 'text', 'text': text},
              if (tool != null)
                {
                  'type': 'tool-call',
                  'toolCallId': 'tc$seq',
                  'name': tool,
                  'arguments': '{}',
                },
            ],
          },
          'usage': {'inputTokens': 10, 'outputTokens': 5},
        };

    Map<String, dynamic> tcStep(int seq, int turn, int step, String callId, String name) => {
          'turn': turn,
          'step': step,
          'callId': callId,
          'name': name,
          'arguments': '{}',
        };

    final durableEvents = [
      ev(1, 'turn/start', {'turn': 1}),
      // step 1：普通进度叙述（带 tool-call）
      ev(2, 'assistant/message', amStep(2, 1, 1, '进度一：先看设备状态。', tool: 'pwsh')),
      ev(3, 'tool/call', tcStep(3, 1, 1, 'c1', 'pwsh')),
      // step 2：提问 step（方案正文 + ask tool-call 同一条消息）
      ev(4, 'assistant/message', amStep(4, 1, 2, '方案：请选择 A 或 B。', tool: 'ask_user_question')),
      ev(5, 'tool/call', tcStep(5, 1, 2, 'q1', 'ask_user_question')),
      // 用户回答 → 模型续写：step 3 仍是带 tool-call 的进度句
      ev(6, 'tool/result', {
        'turn': 1,
        'step': 2,
        'callId': 'q1',
        'message': {
          'role': 'tool',
          'source': {'kind': 'tool', 'callId': 'q1'},
          'toolCallId': 'q1',
          'content': [
            {'type': 'text', 'text': 'A'}
          ],
          'isError': false,
        },
      }),
      ev(7, 'assistant/message', amStep(7, 1, 3, '进度二：正在执行。', tool: 'pwsh')),
      ev(8, 'tool/call', tcStep(8, 1, 3, 'c2', 'pwsh')),
      // step 4：无 tool-call 的终答（正常口径提升）
      ev(9, 'assistant/message', amStep(9, 1, 4, '全部完成。')),
      ev(10, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}}),
    ];

    List<String> secondaryTexts(WorkTurnGroup g) => [
          for (final s in g.segments.whereType<WorkSecondaryOutput>())
            for (final r in s.rows) r.text,
        ];

    test('P4-⑩ live：提问 step 方案提升，续写 step 的进度句留在组内折叠', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      for (final e in durableEvents) {
        work.debugIngestEventForTest(e);
      }

      final wrap = turnWraps().single;
      final g = wrap.group!;
      expect(g.endReason, 'completed');
      expect(g.answer.map((a) => a.text).toList(), ['方案：请选择 A 或 B。', '全部完成。']);
      expect(g.notes.map((n) => n.text).toList(), ['进度一：先看设备状态。', '进度二：正在执行。'],
          reason: '带 tool-call 的进度句只属于过程叙述，留在组内折叠');
      expect(assistantTexts(), ['方案：请选择 A 或 B。', '全部完成。'],
          reason: '顶层只出现提问方案与终答，不出现进度气泡');
      expect(secondaryTexts(g), ['进度一：先看设备状态。', '进度二：正在执行。'],
          reason: '进度句进次级输出段（在主折叠内，默认收起）');
    });

    test('P4-⑪ 冷加载：快照单趟折叠与 live 同归属（冷热一致）', () {
      work.detach();
      work.subscribe('S');
      work.feedFrameForTest({
        'type': 'session_snapshot',
        'sessionId': 'S',
        'hasMore': false,
        'events': durableEvents,
      });

      final g = turnWraps().single.group!;
      expect(g.answer.map((a) => a.text).toList(), ['方案：请选择 A 或 B。', '全部完成。']);
      expect(g.notes.map((n) => n.text).toList(), ['进度一：先看设备状态。', '进度二：正在执行。']);
      expect(assistantTexts(), ['方案：请选择 A 或 B。', '全部完成。']);
      expect(secondaryTexts(g), ['进度一：先看设备状态。', '进度二：正在执行。']);
    });

    test('P4-⑫ 提问待答 open 阶段：只提升 ask step 的方案，之前的进度句不提前平铺', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      for (final e in durableEvents.take(5)) {
        work.debugIngestEventForTest(e);
      }
      final g = turnWraps().single.group!;
      expect(g.open, isTrue);
      expect(g.answer.map((a) => a.text).toList(), ['方案：请选择 A 或 B。']);
      expect(g.notes.map((n) => n.text).toList(), ['进度一：先看设备状态。']);
      expect(assistantTexts(), ['方案：请选择 A 或 B。']);
    });
  });
}
