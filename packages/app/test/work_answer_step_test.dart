// 答案口径单测：回合内所有「有正文且不含 tool-call」的 assistant 消息都属于
// 回答，全部提升到组外；带 tool-call 的文本是过程叙述，留在组内折叠。
//
// 2026-11-29 真机会话（"游戏噪音下的专注迁移"）实测：turn 2 有 21 条
// assistant/message，其中只有 step18（9458 字结论）与 step20（170 字结束语）
// 不带 tool-call，其余 19 条都带 tool-call（过程自言自语 + 工具调用）。
// 桌面 latestAnswer 只看最后一个 step，会只提升 step20 的结束语，把真正的
// 结论留在折叠组里 —— 手机端改为「所有无 tool-call 正文都提升」。
import 'package:flutter_test/flutter_test.dart';

import 'package:lens_mate/features/work/work_store.dart';

void main() {
  final work = WorkStore.instance;

  tearDown(() {
    work.sendSinkForTest = null;
    work.detach();
  });

  void ingest(int seq, String type, Map<String, dynamic> data) =>
      work.debugIngestEventForTest({
        'type': type,
        'seq': seq,
        'time': 1700000000000 + seq,
        'data': data,
      });

  /// assistant/message 的 data 段；step == null 时模拟旧 host（无该字段）。
  Map<String, dynamic> assistant(int? step, List<Map<String, dynamic>> content) => {
        if (step != null) 'step': step,
        'message': {'role': 'assistant', 'content': content},
      };

  Map<String, dynamic> textBlock(String text) => {'type': 'text', 'text': text};

  Map<String, dynamic> toolCallBlock() =>
      {'type': 'tool-call', 'toolCallId': 'c1', 'name': 'read', 'arguments': '{}'};

  List<WorkItem> turnWraps() => work.items.value.where((r) => r.kind == 'turnGroup').toList();

  List<String> assistantTexts() =>
      work.items.value.where((r) => r.kind == 'assistant').map((r) => r.text).toList();

  group('答案口径：所有无 tool-call 的正文都提升', () {
    test('真实长任务形状：结论(step18) + 结束语(step20) 都提升，带 tool-call 的叙述留组', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      ingest(1, 'turn/start', {'turn': 1});
      // step1：过程自言自语 + 工具调用
      ingest(2, 'assistant/message', assistant(1, [textBlock('我先查一下'), toolCallBlock()]));
      ingest(3, 'tool/call', {'callId': 'c1', 'name': 'web_search', 'arguments': '{}'});
      // step2：真正的结论（无 tool-call）
      ingest(4, 'assistant/message', assistant(2, [textBlock('## 一句话结论\n\n这是完整结论正文。')]));
      // step3：收尾动作（带 tool-call）
      ingest(5, 'assistant/message', assistant(3, [textBlock('把结果存一下'), toolCallBlock()]));
      ingest(6, 'tool/call', {'callId': 'c2', 'name': 'todo_write', 'arguments': '{}'});
      // step4：结束语（无 tool-call）
      ingest(7, 'assistant/message', assistant(4, [textBlock('研究已全部收尾。')]));
      ingest(8, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});

      final g = turnWraps().single.group!;
      expect(assistantTexts(), ['## 一句话结论\n\n这是完整结论正文。', '研究已全部收尾。'],
          reason: '两个无 tool-call 的正文都提升，顺序保持事件序');
      expect(g.notes.map((n) => n.text).toList(), ['我先查一下', '把结果存一下'],
          reason: '带 tool-call 的叙述留在组内');
      expect(g.notes.every((n) => n.hasToolCall), isTrue);
    });

    test('工具调用块写法归一化：toolCall / tool_call / tool_use 都留在组内', () {
      for (final kind in ['tool-call', 'toolCall', 'tool_call', 'tool_use']) {
        work.detach();
        work.sendSinkForTest = (_) {};
        work.subscribe('S');
        ingest(1, 'turn/start', {'turn': 1});
        ingest(2, 'assistant/message', assistant(1, [textBlock('过程叙述'), {'type': kind, 'text': '占位'}]));
        ingest(3, 'assistant/message', assistant(2, [textBlock('回答正文')]));
        ingest(4, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});

        expect(assistantTexts(), ['回答正文'], reason: '$kind 属于工具调用块，其文本不得提升');
        expect(turnWraps().single.group!.notes.single.text, '过程叙述');
      }
    });

    test('纯 reasoning 不进 notes/answer', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      ingest(1, 'turn/start', {'turn': 1});
      ingest(2, 'assistant/message', assistant(1, [{'type': 'reasoning', 'text': '再想想'}]));
      ingest(3, 'assistant/message', assistant(2, [textBlock('回答正文')]));
      ingest(4, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});

      final g = turnWraps().single.group!;
      expect(assistantTexts(), ['回答正文']);
      expect(g.notes, isEmpty);
      expect(g.reasoningRows.single.text, '再想想');
    });

    test('assistant/attempt 的纯文本同样提升', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      ingest(1, 'turn/start', {'turn': 1});
      ingest(2, 'assistant/attempt', assistant(1, [textBlock('attempt 正文')]));
      ingest(3, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});

      expect(assistantTexts(), ['attempt 正文']);
    });

    test('没有任何纯文本回答（全部带 tool-call）→ 回退旧规则：最后一条非空 note', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      ingest(1, 'turn/start', {'turn': 1});
      ingest(2, 'assistant/message', assistant(1, [textBlock('叙述一'), toolCallBlock()]));
      ingest(3, 'assistant/message', assistant(2, [textBlock('叙述二'), toolCallBlock()]));
      ingest(4, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});

      final g = turnWraps().single.group!;
      expect(assistantTexts(), ['叙述二'], reason: '保住一个可见气泡，避免收起态什么都不显示');
      expect(g.notes.single.text, '叙述一');
    });
  });

  group('旧 host 形状', () {
    test('无 step 字段但 content 带 tool-call → 同口径（规则不依赖 step）', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      ingest(1, 'turn/start', {'turn': 1});
      ingest(2, 'assistant/message', assistant(null, [textBlock('过程叙述'), toolCallBlock()]));
      ingest(3, 'assistant/message', assistant(null, [textBlock('最终答案')]));
      ingest(4, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});

      expect(assistantTexts(), ['最终答案']);
      expect(turnWraps().single.group!.notes.single.text, '过程叙述');
    });

    test('单条纯文本回合（无工具）→ 提升该条', () {
      work.sendSinkForTest = (_) {};
      work.subscribe('S');
      ingest(1, 'turn/start', {'turn': 1});
      ingest(2, 'assistant/message', assistant(1, [textBlock('普通回答')]));
      ingest(3, 'turn/end', {'turn': 1, 'reason': {'kind': 'completed'}});

      expect(assistantTexts(), ['普通回答']);
      expect(turnWraps().single.group!.notes, isEmpty);
    });
  });
}
