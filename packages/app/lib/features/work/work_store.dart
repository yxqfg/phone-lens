import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../../core/api.dart';
import '../../core/work_cache.dart';
import '../../core/work_socket.dart';
import 'search_text.dart';

/// One renderable row of the mirrored conversation.
class WorkItem {
  WorkItem({
    required this.key,
    required this.kind,
    this.text = '',
    this.toolName,
    this.callId,
    this.argsText,
    this.resultText,
    this.toolOk,
    this.seq,
    this.sendState,
    this.requestId,
    this.interrupted = false,
    this.usage,
    this.step,
    this.hasToolCall = false,
    this.contextLabel,
    this.images = const [],
    this.files = const [],
    this.commandName,
    this.commandArgs,
    this.commandId,
    this.commandKind,
    this.commandText,
    this.turn,
    this.toolPath,
    this.group,
    this.asPrompt = false,
    this.slashKind,
    this.clientGroupId,
    this.clientOrdinal,
    this.ptcCount,
  });

  final String key;

  /// user | assistant | tool | context | command | reasoning
  /// (reasoning = 需求3 思维链行,只归 WorkTurnGroup.reasoningRows / loose
  /// flush,永不作为正文渲染)
  final String kind;
  String text;
  String? toolName;

  /// tool rows only: the host `callId` this row was folded from (links the
  /// row back to its tool/call). UI never renders it and must not depend on
  /// it for layout.
  final String? callId;
  String? argsText;
  String? resultText;

  /// tool rows only: null while running, true/false after the result lands.
  bool? toolOk;

  /// durable seq this row came from (-1 for local/live echoes).
  int? seq;

  /// tool rows only (1.4.0): durable seq of the paired `tool/result` event,
  /// set when the result folds onto its call row. Search hits on the
  /// `tool-result` field carry the result event's seq, so the locator maps
  /// them back to this row. Orphan `(result)` rows already carry it as [seq].
  int? resultSeq;

  /// user rows only: sending → sent → failed (optimistic rows only).
  String? sendState;

  /// user rows only: the prompt idempotency key we minted.
  String? requestId;

  /// user/command rows: the session this row was sent to. Pending rows live
  /// across re-entries of the SAME session (a failed message must not vanish
  /// just because the user backed out and came back); rows of other sessions
  /// are dropped on subscribe so they never leak across chats.
  String? sessionKey;
  bool interrupted;

  /// assistant rows only: token usage summary, when the event carried one.
  String? usage;

  /// assistant/reasoning/tool rows: the dsh step this row belongs to
  /// (`data.step`). Null on old hosts / shapes without the field. NOT final:
  /// a `tool/result` lands after its call and backfills the call row's step,
  /// and a durable row carrying a step backfills same-owner live rows that
  /// had none ([WorkStore._rebuildBlocks]). Live rows also take the stream's
  /// current step so process/secondary blocks line up before the journal
  /// catches up. Kept for diagnostics; the answer rule keys off
  /// [hasToolCall], not the step number.
  int? step;

  /// assistant rows only: whether the message's `content` carries a tool-call
  /// block. Text in such a step is process narration ("let me search…"), not
  /// answer content — [WorkTurnGroup.notes] keeps it folded.
  final bool hasToolCall;

  /// context rows only: human label of the injected message's source kind.
  String? contextLabel;

  /// user rows: images that rode the message. Optimistic rows carry the real
  /// bytes (sent from this phone); rows rebuilt from durable events carry the
  /// durable ref only — the store fills their bytes lazily from the asset
  /// cache / `attachment_read`, never eagerly for the whole history.
  List<WorkImage> images;

  /// user rows: arbitrary files that rode the message (`file` content blocks).
  List<WorkFileAttachment> files;

  /// command rows (/xxx): parsed pieces + execution outcome.
  String? commandName;
  String? commandArgs;
  String? commandId;

  /// success | error, null while executing.
  String? commandKind;
  String? commandText;

  /// dsh turn number this row belongs to (-1 for live rows without one);
  /// null = outside any turn (compact commands, orphan errors).
  int? turn;

  /// mutation tool rows only: target file path parsed from the call arguments
  /// (drives the "edited N files" card).
  String? toolPath;

  /// turnGroup rows only: the turn's folded content.
  WorkTurnGroup? group;

  /// user rows: sent with `asPrompt` (skill text, not a command) — retry must
  /// carry the same flag or the host would route the resend through
  /// commands.execute and fail with "未知命令".
  final bool asPrompt;

  /// user/command rows: which slash surface produced this send —
  /// 'command' (host executes it) or 'skill' (sent as an ordinary prompt and
  /// injected host-side on the next turn). Null on plain text and on rows
  /// folded from hosts/events that carry no slash information.
  String? slashKind;

  /// Optimistic rows only: the UI's grouping key for a split send (a bare
  /// `/command` + its trailing body, or a skill prompt). Rows sharing it are
  /// rendered as one adjacent block; [_refold] sorts them by
  /// [clientOrdinal] and anchors the block next to the durable rows of the
  /// same local send — ack arrival order must never reorder them.
  String? clientGroupId;

  /// Optimistic rows only: position inside [clientGroupId] (0 = command /
  /// leading slash token, 1 = trailing body). Null when the caller does not
  /// split the send.
  int? clientOrdinal;

  /// tool rows only: PTC 嵌套子调用次数，来自 host 注入的 `data.ptcCount`
  /// 或旧 host 的 `tool/ptc-dispatch-start` 事件计数；null = 非嵌套/未知。
  int? ptcCount;
}

/// File touched by a mutation tool call inside one turn (write/edit/
/// apply_patch/str_replace_editor). Line counts arrive later via the host's
/// workspace-changes summary; -1 while unknown.
class WorkFileEdit {
  WorkFileEdit({required this.path, required this.display});
  final String path;
  final String display;
  int added = -1;
  int deleted = -1;
}

/// 需求 A4:回合内的一层内容段。一个回合组按 step 交替排列「次级思考链与
/// 工具链」过程块和「次级输出」文字段;主输出不进段(仍在组外气泡)。
/// 由 [WorkStore._rebuildBlocks] 在每次 _refold 尾部全量重建,UI 只读。
///
/// 两个具体形态,语义不同,**不可互相替代**(需求 A4 问题 2 修正):
/// · [WorkProcessBlock] —— 思考链 + 工具调用,**可折叠**:有自己的展开态
///   ([WorkStore.isBlockExpanded]),默认收起,主折叠收起时复位;思考链文字
///   保持纯文本(不渲染 Markdown/LaTeX);
/// · [WorkSecondaryOutput] —— 次级输出(输出正文的一部分,展开后按
///   Markdown/LaTeX 渲染):同样**可折叠**、默认收起、主折叠收起时复位;
///   未展开时不构建内容(省解析/布局开销),只显示块头。
/// 相邻的多个过程块(中间没有次级输出隔断)合并成一个过程块,详见
/// [WorkProcessBlock.parts]。
sealed class WorkSegment {
  const WorkSegment({required this.id, this.step});

  /// 组内唯一:`p<step>`(过程块)/ `s<step>`(次级输出段),无 step 时用
  /// `pn` / `sn`。
  final String id;
  final int? step;

  /// 内容行(过程块 = reasoning + tool;次级输出段 = 该 step 的 notes)。
  List<WorkItem> get rows;

  /// [WorkStore.blockText] 的键;null = 无 live 文本,渲染 durable 行即可。
  /// 合并过程块可能有多个 live 源,块级 getter 只返回首个非空 part 的键;
  /// 渲染请遍历 [WorkProcessBlock.parts] 逐个监听。
  String? get liveKey;

  /// 过渡期兼容别名:过程块为 true,次级输出段为 false。
  /// 新代码请用 `is WorkProcessBlock` 判定。
  bool get process => this is WorkProcessBlock;

  /// 过渡期兼容别名:仅次级输出段可能为 true。
  bool get synthetic =>
      this is WorkSecondaryOutput && (this as WorkSecondaryOutput).synthetic;
}

/// 合并过程块里的一个 step 片段:自己的 durable 行 + 自己的 live 键。
///
/// 相邻的多个过程块会被 [WorkStore._rebuildBlocks] 合并成一个
/// [WorkProcessBlock],但合并块里每个 step 的思考链是**独立**的流式源
/// (`<sid>:<owner>:r:<step>` 各自增长),所以 live 键必须按 part 保留,
/// 不能塌缩成块级单键。
class WorkProcessBlockPart {
  const WorkProcessBlockPart({
    required this.step,
    required this.rows,
    this.liveKey,
  });

  /// 该片段所属的 dsh step;null = 老 host 数据没有 step。
  final int? step;

  /// reasoningRows + toolRows 按 step 归并(同 step 内 durable 按 seq;
  /// seq<0 保持插入序且 reasoning 先于 tool)。
  final List<WorkItem> rows;

  /// `<sessionId>:<owner>:r:<step>` — [WorkStore.blockText] 的键;null =
  /// 该 step 没有 live 文本(旧 host / 无 owner),渲染 durable 行。
  final String? liveKey;
}

/// 过程块:思考链 + 工具调用流。**可折叠**——带展开态,默认收起。
///
/// 相邻的多个 step(中间没有次级输出隔断)合并成**一个**块:块 id 固定为
/// 组内第一个 step(`p<首个 step>`),流式过程中追加 step 不改变 id,展开态
/// 键因此稳定。块内按 [parts] 逐 step 渲染,每个 part 保留自己的 live 源。
class WorkProcessBlock extends WorkSegment {
  const WorkProcessBlock({
    required super.id,
    super.step,
    required this.parts,
  });

  /// 合并进本块的各 step 片段,按 step 升序。
  final List<WorkProcessBlockPart> parts;

  /// 所有 part 的 rows 拼接(按 part 顺序)。保留给只关心「块里有什么」的
  /// 调用点;渲染侧要同时流式多个 part 时必须遍历 [parts]。
  @override
  List<WorkItem> get rows => [for (final p in parts) ...p.rows];

  /// 合并块可能有多个 live 源(多个 step 的思考链同时增长)。此 getter 只
  /// 返回**第一个非空** part 的键,仅为兼容旧调用点;新代码遍历 [parts]
  /// 各自取 [WorkProcessBlockPart.liveKey]。
  @override
  String? get liveKey {
    for (final p in parts) {
      if (p.liveKey != null) return p.liveKey;
    }
    return null;
  }

  bool get hasReasoning =>
      parts.any((p) => p.rows.any((r) => r.kind == 'reasoning'));

  /// 头行 step 范围:单 step 块 = (step, step);合并块 = (首个 part 的 step,
  /// 末个 part 的 step)。任一端为 null(老 host 无 step)→ null,沿用无
  /// step 的兜底文案。
  (int, int)? get stepSpan {
    if (parts.isEmpty) {
      final s = step;
      return s == null ? null : (s, s);
    }
    final first = parts.first.step;
    final last = parts.last.step;
    if (first == null || last == null) return null;
    return (first, last);
  }
}

/// 次级输出段:该 step 的次级输出正文(输出的一部分,展开后按
/// Markdown/LaTeX 渲染)。**可折叠**——有自己的展开态
/// ([WorkStore.isBlockExpanded]),默认收起、主折叠收起时复位;未展开时不
/// 构建内容(省解析/布局开销),展开后放进内嵌滑动窗口(高度由 UI 决定)。
/// 自身内容完整、顺序正确、流式增量可用。
class WorkSecondaryOutput extends WorkSegment {
  const WorkSecondaryOutput({
    required super.id,
    super.step,
    required this.rows,
    this.liveKey,
    this.synthetic = false,
  });

  @override
  final List<WorkItem> rows;

  /// `<sessionId>:<owner>:t:<step>` — [WorkStore.blockText] 的键;null = 无
  /// live 文本(旧 host / 无 owner),渲染 durable 行。
  @override
  final String? liveKey;

  /// true = 该 step 只有 live 过程(tool/call 回声)与 live 正文,durable
  /// 正文还没到——rows 为空,文字只从 [liveKey] 的 notifier 取。
  @override
  final bool synthetic;
}

/// 过渡期兼容别名:上一轮的「可折叠块」单一类型。**不要再用同一个可折叠块
/// 类型硬套两种语义**——次级输出已拆成 [WorkSecondaryOutput](次级输出,
/// 展开后 Markdown/LaTeX 渲染),过程块是 [WorkProcessBlock](思考链+工具)。
/// 此别名仅为让尚未迁移的 UI 代码继续编译。
@Deprecated('改用 WorkProcessBlock / WorkSecondaryOutput')
class WorkBlock {
  const WorkBlock._(this._segment);

  factory WorkBlock.fromSegment(WorkSegment s) => WorkBlock._(s);

  final WorkSegment _segment;

  String get id => _segment.id;
  int? get step => _segment.step;

  /// true = 过程块(思考链 + 工具调用);false = 次级输出段(Markdown 输出)。
  bool get process => _segment.process;
  List<WorkItem> get rows => _segment.rows;
  String? get liveKey => _segment.liveKey;
  bool get synthetic => _segment.synthetic;
}

/// One agent turn's process content, folded behind a summary line
/// (desktop parity): tool rows + intermediate narration live inside, the
/// final answer bubble stays exposed in the main list. Present in items as
/// a WorkItem with kind 'turnGroup' — the wrapper row's [group] carries the
/// content. Rebuilt from scratch on every _refold; expand overrides and the
/// changes summary live on the store so they survive rebuilds.
class WorkTurnGroup {
  WorkTurnGroup({
    required this.key,
    required this.startSeq,
    this.turn,
    this.startTime,
    this.localRequestId,
    this.placeholder = false,
  });

  /// Stable across refolds: `t<turn>` or `t<startSeq>` when the turn number
  /// is unavailable — expand overrides key off this.
  final String key;
  final int startSeq;

  /// Mutable because a locally-created placeholder starts before the host has
  /// assigned a turn; the first stream/turn start fills it in without
  /// replacing the group (which would lose an expand override mid-flight).
  int? turn;

  /// Local send that owns this group. The placeholder survives until its
  /// durable turn takes over; host turns alone never need this identity.
  final String? localRequestId;

  /// True only before host stream/turn activity has been observed. Such a
  /// group is collapsed, non-expandable and says 「等待回复…」.
  bool placeholder;

  /// Unix ms from turn/start (turn/end − start = elapsed).
  final int? startTime;
  int? endTime;

  /// completed | aborted | interrupted | error | max-tokens | forked | …
  String? endReason;
  bool get open => endReason == null;

  /// Call-order tool rows (the expandable detail lines).
  final List<WorkItem> toolRows = [];

  /// 需求3:本回合思维链行(durable assistant/message 的 reasoning 块 + live
  /// 归档段兜底)。永不进 [notes]/[answer]——纯思考回合不吞行、也绝不把
  /// 思维链提升成正文;展开区「思考 N 段」小节逐条渲染。
  final List<WorkItem> reasoningRows = [];

  /// 思维链总字符数(各段 text 长度和,getter 即时汇总)。
  int get reasoningChars => reasoningRows.fold(0, (n, r) => n + r.text.length);

  /// Intermediate assistant narration + final answer text, in event order.
  /// On turn/end, EVERY note with non-blank text and NO tool-call block is
  /// promoted out as answer content ([answer]); notes carrying a tool-call
  /// block are process narration and stay folded here. When no such note
  /// exists, the legacy rule (last non-empty note) keeps a bubble visible.
  final List<WorkItem> notes = [];

  /// Assistant rows promoted OUT of this group: the promoted answer is
  /// removed from [notes] and emitted as a top-level `kind == 'assistant'`
  /// row after the wrapper; the group-side handle stays here so the rail's
  /// summary can fall back to it once [notes] is empty. UI is read-only on
  /// this list.
  final List<WorkItem> answer = [];

  /// Whether the group's trailing row is a tool row (summary-line fold
  /// bookkeeping; defaults false).
  bool trailerIsTool = false;

  /// seq of the newest workspace/changes event inside this turn (the phone
  /// pulls the host's line-count summary against it).
  int? changesSeq;

  /// Derived from successful mutation calls, deduped per file (last wins).
  final List<WorkFileEdit> fileEdits = [];

  /// Category counts for the collapsed summary line (中文标签 → count).
  final Map<String, int> categoryCounts = {};

  /// 需求 A4:回合内的分层内容段(按 step 交替「过程块 → 次级输出段」),最旧→
  /// 最新。由 [WorkStore._rebuildBlocks] 在每次 _refold 尾部重建。非 final:
  /// 待处理组跨 refold 复用,段列表每次整体替换。
  /// 顺序口径:过程块Ⅰ → 次级输出Ⅰ → 过程块Ⅱ → 次级输出Ⅱ … → 主输出(组外)。
  List<WorkSegment> segments = const [];

  /// 过渡期兼容别名(UI 侧迁移完成前的桥):旧代码按 `group.blocks` 读分层
  /// 内容,现在同一份数据在 [segments]。新代码一律用 [segments] +
  /// `is WorkProcessBlock` / `is WorkSecondaryOutput` 判定形态——两种段都
  /// 可折叠,展开态走 [WorkStore.isBlockExpanded] / [WorkStore.setBlockExpanded]
  /// (id 前缀 `p` / `s` 都受支持)。
  @Deprecated('改用 segments + WorkProcessBlock/WorkSecondaryOutput 形态判定')
  List<WorkSegment> get blocks => segments;

  /// 过渡期兼容别名:[segments] 里可折叠的过程块(思考链 + 工具调用)。
  @Deprecated('改用 segments.whereType<WorkProcessBlock>()')
  List<WorkProcessBlock> get processBlocks =>
      segments.whereType<WorkProcessBlock>().toList(growable: false);

  /// 过渡期兼容别名:[segments] 里的次级输出段。
  @Deprecated('改用 segments.whereType<WorkSecondaryOutput>()')
  List<WorkSecondaryOutput> get secondaryOutputs =>
      segments.whereType<WorkSecondaryOutput>().toList(growable: false);
}

/// Image attached to a user message row.
///
/// Two populations, deliberately distinguished:
/// - rows this phone just sent carry real [bytes] (until the durable echo
///   replaces the optimistic row);
/// - rows rebuilt from the journal carry only the durable reference —
///   [attachmentId] + [mediaType] + declared size/dimensions, never pixels.
///
/// The second population is what used to degrade into a permanent grey
/// placeholder. [attachmentId] is what lets the store pull the pixels back
/// once (`attachment_read`) and keep them in the on-disk asset cache, so the
/// card survives re-entry, restarts and cache hydration.
class WorkImage {
  WorkImage({
    required this.name,
    this.bytes,
    this.attachmentId,
    this.mediaType,
    this.size,
    this.width,
    this.height,
  });

  final String name;
  final Uint8List? bytes;

  /// Durable store id from the journal (`attachment.attachmentId`). Null only
  /// for optimistic rows, which always have [bytes] instead.
  final String? attachmentId;

  /// `image/jpeg` | `image/png` | … as verified by the host.
  final String? mediaType;

  /// Declared encoded byte length (host-verified, useful before the fetch).
  final int? size;
  final int? width;
  final int? height;

  /// The durable reference in exactly the shape `attachment_read` expects.
  Map<String, dynamic>? get durableRef {
    final id = attachmentId;
    if (id == null || id.isEmpty) return null;
    return {
      'attachmentId': id,
      if (mediaType != null) 'mediaType': mediaType,
      'bytes': size ?? 0,
      'width': width ?? 0,
      'height': height ?? 0,
      if (name.isNotEmpty) 'name': name,
    };
  }
}

/// Arbitrary file attached to a user message row (dsh `file` content block).
///
/// `FileAttachmentRef` carries only `{attachmentId, name, bytes}` — no media
/// type — so the UI derives its icon from the extension.
class WorkFileAttachment {
  WorkFileAttachment({
    required this.name,
    this.attachmentId,
    this.bytes,
    this.size = 0,
  });

  final String name;
  final String? attachmentId;
  final Uint8List? bytes;
  final int size;

  /// Lower-case extension without the dot ('' when there is none).
  String get ext {
    final i = name.lastIndexOf('.');
    if (i <= 0 || i == name.length - 1) return '';
    return name.substring(i + 1).toLowerCase();
  }

  String get sizeLabel {
    if (size <= 0) return '';
    const units = ['B', 'KB', 'MB', 'GB'];
    var v = size.toDouble();
    var i = 0;
    while (v >= 1024 && i < units.length - 1) {
      v /= 1024;
      i++;
    }
    return '${v < 10 && i > 0 ? v.toStringAsFixed(1) : v.round()} ${units[i]}';
  }
}

/// Outgoing image attachment (pre-compressed on the phone, base64 on the wire).
class WorkSendAttachment {
  const WorkSendAttachment({
    required this.bytes,
    required this.name,
    this.mediaType = 'image/jpeg',
  });
  final Uint8List bytes;
  final String name;
  final String mediaType;
}

/// Outgoing arbitrary file (base64 on the wire; the host stages it through its
/// own `fileUploads` service and the prompt cites the returned receipt).
class WorkSendFile {
  const WorkSendFile({required this.bytes, required this.name});
  final Uint8List bytes;
  final String name;
}

/// One pending message of the host-side send queue (`queue_state.items[]`),
/// or a local optimistic twin of one (`localPending` = the ack/queue_state has
/// not confirmed it yet).
///
/// [placement] is `'queued'` (runs after the current turn) or `'steering'`
/// (injected into the running turn). Steering items are never counted in the
/// collapsed dock — the queue sheet lists them in a separate footer line.
class WorkQueueItem {
  const WorkQueueItem({
    required this.id,
    this.placement = 'queued',
    this.text = '',
    this.preview = '',
    this.images = const [],
    this.files = const [],
    this.requestId,
    this.localPending = false,
    this.editable = true,
  });

  final String id;
  final String placement;
  final String text;
  final String preview;
  final List<WorkImage> images;
  final List<WorkFileAttachment> files;

  /// Idempotent send id of the message that produced this item (host echoes
  /// it so the local optimistic row can be retired exactly once).
  final String? requestId;

  /// True while only this phone knows the item (no queue_state yet): the row
  /// says 「发送中」 and its edit/remove/send-now actions stay disabled.
  final bool localPending;

  /// Host-declared editability (false = already being handed to the model).
  final bool editable;

  bool get isQueued => placement == 'queued';
  bool get isSteering => placement == 'steering';
}

/// Snapshot of the host-side pending queue for the subscribed session.
class WorkQueueState {
  const WorkQueueState({
    this.items = const [],
    this.paused = false,
    this.running = false,
    this.revision = 0,
  });

  final List<WorkQueueItem> items;

  /// The queue was paused by a user interrupt; it resumes on an explicit
  /// 「继续」 or when the next ordinary message is sent.
  final bool paused;

  /// Host's view of whether the agent is running (informational).
  final bool running;

  /// Host-side monotonic revision; stale frames are dropped.
  final int revision;

  int get queuedCount => items.where((i) => i.isQueued).length;
  int get steeringCount => items.where((i) => i.isSteering).length;
  bool get isEmpty => items.isEmpty;

  WorkQueueState copyWith({
    List<WorkQueueItem>? items,
    bool? paused,
    bool? running,
    int? revision,
  }) {
    return WorkQueueState(
      items: items ?? this.items,
      paused: paused ?? this.paused,
      running: running ?? this.running,
      revision: revision ?? this.revision,
    );
  }
}

/// Slash-menu entry. Commands execute on the host; skills are plain prompt
/// text (`/name` injected by dsh-tool-skill on the next turn) — the desktop's
/// "/" menu merges both registries, which is why it lists so many more rows.
enum WorkSlashKind { command, skill }

class WorkCommandInfo {
  WorkCommandInfo({
    required this.name,
    this.description,
    this.aliases = const [],
    this.attachments = false,
    this.hint,
    this.kind = WorkSlashKind.command,
    this.modelInvocable = true,
    this.whenToUse,
    this.inputMode,
  });
  final String name;
  final String? description;
  final List<String> aliases;
  final bool attachments;
  final String? hint;
  final WorkSlashKind kind;

  /// Skills only: false = user-only invocation (hidden from the model).
  final bool modelInvocable;
  final String? whenToUse;

  /// Host-declared input contract for slash commands — `standalone` /
  /// `parameter` / `commandText` / `commandWithPrompt` / `clientAction` when
  /// the catalog carries it. The composer uses it to decide whether a selected
  /// command takes the draft body as its argument or the body has to ride as
  /// a second, ordinary prompt send. Null on hosts that omit it.
  final String? inputMode;
  bool get isSkill => kind == WorkSlashKind.skill;
}

/// @-mention candidate: a file/dir under the session cwd, or a session.
class WorkMentionFile {
  WorkMentionFile({required this.path, required this.kind});
  final String path;
  final String kind; // 'file' | 'directory'
  bool get isDirectory => kind == 'directory';
}

class WorkMentionSession {
  WorkMentionSession({required this.label, this.title, required this.mention});
  final String label;
  final String? title;

  /// Canonical @[label](dsh-session:…) text to insert.
  final String mention;
}

class WorkMentionResult {
  WorkMentionResult({
    required this.files,
    required this.sessions,
    this.degraded,
  });
  final List<WorkMentionFile> files;
  final List<WorkMentionSession> sessions;

  /// 1.2.0:host 的降级标记。`'no-agent'` = 会话在电脑端尚未激活,文件候选
  /// 来自工作目录直读(会话候选为空)——面板据此给出原因而不是「无匹配」。
  final String? degraded;
}

class WorkSessionRow {
  WorkSessionRow({
    required this.sessionId,
    this.title,
    this.updatedAt = 0,
    this.running = false,
    this.blank = false,
    this.cwd,
    this.workspaceId,
    this.preset,
  });
  String sessionId;
  String? title;
  int updatedAt;
  bool running;
  bool blank;

  /// Working directory (host-side grouping key).
  String? cwd;

  /// dsh 0.4.0+（1.3.7 起可选）: 会话所属 workspace 的 registry id。存在时
  /// 分组优先按身份匹配（多目录 workspace 的 cwd 可能不等于主目录）；旧
  /// host 不下发 → 回退按 [cwd] 匹配。
  String? workspaceId;

  /// 1.2.3 Agent preset hint from session_list (usually absent — the
  /// authoritative read is the create ack / subscribe push / preset_req).
  String? preset;
}

/// 1.3.8: one UTF-16 highlight range `[start, end)` inside a content hit's
/// snippet. dsh 0.4.0 `searchStream` emits exact indexes (host passes them
/// through untouched); legacy hosts leave the list empty and the UI falls back
/// to substring highlighting.
class WorkContentHighlight {
  const WorkContentHighlight({required this.start, required this.end});
  final int start;
  final int end;
}

/// 1.2.5 / 1.3.8: one dialogue-content hit from the host's `session_search`
/// (delegated to dsh's session search — read-only, never activates the
/// matching cold session). The host joins title/cwd from its own list so rows
/// can render for sessions this phone never opened. dsh 0.4.0 also reports the
/// semantic field the excerpt came from and exact highlight spans.
class WorkContentHit {
  const WorkContentHit({
    required this.sessionId,
    this.title,
    this.cwd,
    this.snippet = '',
    this.field,
    this.highlights = const [],
    this.seq,
    this.time,
  });
  final String sessionId;
  final String? title;
  final String? cwd;

  /// Best-match excerpt around the query (dsh bounds it to ~160 code points).
  final String snippet;

  /// `title` / `prompt` / `response` / `thinking` / `tool-call` / `tool-result`;
  /// null on legacy hosts (no field label shown).
  final String? field;

  /// Exact query-match spans within [snippet]; empty on legacy hosts.
  final List<WorkContentHighlight> highlights;

  /// 1.4.0: dsh journal event seq / timestamp — present on within-session
  /// (`session_search.sessionId`) hits, absent on cross-session / legacy hits.
  final int? seq;
  final int? time;
}

/// 1.4.0: one within-session search match (dsh `sessionSearch.searchSession`
/// or the local fallback scan). `seq` is the durable journal event seq; the
/// same event can yield two matches (`thinking` + `response` on one
/// `assistant/message`), so `(seq, field)` is the identity.
class WorkSearchMatch {
  const WorkSearchMatch({
    required this.seq,
    required this.field,
    this.time,
    this.snippet = '',
    this.highlights = const [],
  });
  final int seq;
  final String field;
  final int? time;
  final String snippet;
  final List<WorkContentHighlight> highlights;
}

/// 1.4.0: session search-navigator state. Tapping a content hit opens the
/// session and replaces the normal round rail with a top bar (`x/N`, prev /
/// next, exit). Null = normal round mode.
class WorkSessionSearchNavState {
  const WorkSessionSearchNavState({
    required this.sessionId,
    required this.query,
    this.initialField,
    this.initialSnippet,
    this.initialSeq,
    this.matches = const [],
    this.index = 0,
    this.loading = true,
    this.localFallback = false,
    this.complete = true,
    this.truncated = false,
    this.error,
    this.unresolved = false,
  });

  final String sessionId;
  final String query;

  /// The cross-session hit that opened this navigator — used to pick the
  /// initial match when the within-session result lands (seq if present,
  /// otherwise field + snippet).
  final String? initialField;
  final String? initialSnippet;
  final int? initialSeq;

  final List<WorkSearchMatch> matches;

  /// 0-based current match; -1 = no content match (e.g. title-only hit).
  final int index;

  /// Waiting for the within-session result (or the local fallback scan).
  final bool loading;

  /// Legacy host (no `sessionSearchWithin`) or within-search failed — the
  /// matches came from scanning locally loaded events.
  final bool localFallback;

  /// Index covered the whole session (false while dsh is still indexing).
  final bool complete;

  /// Host capped the list (hasMore) — the bar shows `N+`.
  final bool truncated;

  /// Notice shown on the bar (timeout / fallback hint).
  final String? error;

  /// The current match could not be located in the loaded item list (e.g.
  /// compacted / fork seq mismatch / beyond history).
  final bool unresolved;

  WorkSearchMatch? get current =>
      index >= 0 && index < matches.length ? matches[index] : null;

  bool get empty => !loading && matches.isEmpty;

  /// Opened from a title hit and there is no content match to jump to.
  bool get titleOnly =>
      !loading && matches.isEmpty && initialField == 'title';

  WorkSessionSearchNavState copyWith({
    List<WorkSearchMatch>? matches,
    int? index,
    bool? loading,
    bool? localFallback,
    bool? complete,
    bool? truncated,
    String? error,
    bool? unresolved,
  }) {
    return WorkSessionSearchNavState(
      sessionId: sessionId,
      query: query,
      initialField: initialField,
      initialSnippet: initialSnippet,
      initialSeq: initialSeq,
      matches: matches ?? this.matches,
      index: index ?? this.index,
      loading: loading ?? this.loading,
      localFallback: localFallback ?? this.localFallback,
      complete: complete ?? this.complete,
      truncated: truncated ?? this.truncated,
      error: error ?? this.error,
      unresolved: unresolved ?? this.unresolved,
    );
  }
}

int _searchFieldRank(String field) {
  switch (field) {
    case 'prompt':
      return 0;
    case 'thinking':
      return 1;
    case 'response':
      return 2;
    case 'tool-call':
      return 3;
    case 'tool-result':
      return 4;
    default:
      return 5;
  }
}

/// Content-search UI state for the ONE active query. `query` echoes what the
/// results belong to: a late frame whose query no longer matches the search
/// box is dropped (the request id check already covers this, the field is the
/// belt-and-braces copy the UI renders against).
class WorkContentSearchState {
  const WorkContentSearchState({
    this.query = '',
    this.items = const [],
    this.searching = false,
    this.loadingMore = false,
    this.hasMore = false,
    this.expanded = false,
    this.unavailable = false,
    this.available = true,
    this.complete = true,
    this.indexState,
    this.error,
  });
  final String query;
  final List<WorkContentHit> items;

  /// First-page query (debounce/in-flight): header spinner, empty state hidden.
  final bool searching;

  /// "加载更多" page request in flight: existing items stay visible.
  final bool loadingMore;
  final bool hasMore;

  /// The larger bounded window (dsh `expanded: true`, up to 100 sessions) has
  /// been requested for the current query; `hasMore` then means "narrow the
  /// query" rather than "load another page".
  final bool expanded;

  /// The host launched a search but no usable full-text index exists (dsh
  /// `done.available === false`, provider disabled, or an old host): content
  /// search degrades to local title/cwd filtering; the UI shows a hint.
  final bool unavailable;

  /// Index served this result (dsh `done.available`); false on legacy hosts
  /// that don't report it — kept distinct from [unavailable].
  final bool available;

  /// Index covered all stored sessions (dsh `done.complete`); false while the
  /// index is still building/restoring, i.e. results may be partial.
  final bool complete;

  /// `indexing` / `settled` / `failed` while [complete] is false.
  final String? indexState;

  final String? error;

  bool get active => query.isNotEmpty;

  /// A "加载更多" action is offered while the first page has more hits and the
  /// expanded window has not been requested yet.
  bool get canLoadMore =>
      active &&
      hasMore &&
      !expanded &&
      !searching &&
      !loadingMore &&
      !unavailable &&
      error == null;
}

/// 需求 A6:一次「会话完成」事件(契约 #3)。连续两次 session_list 之间同一/// sessionId 的 running 由 true→false 时由 [WorkStore.sessionDoneEvents] 发出
/// 一次;通知层只拿身份与标题,绝不读取会话内容。
class WorkSessionDoneEvent {
  WorkSessionDoneEvent({
    required this.sessionId,
    this.sessionTitle,
    required this.workspaceTitle,
    this.cwd,
    required this.at,
  });
  final String sessionId;
  final String? sessionTitle;

  /// registry title → cwd basename → 「未分组」。
  final String workspaceTitle;
  final String? cwd;
  final DateTime at;
}

/// 1.3.8:一次「审批/提问卡到达」事件(通知层订阅)——只带身份与摘要,不含
/// 问题正文/工具参数。两个来源:订阅会话里的 `approval_request`(活卡),以及
/// 未订阅会话时 host 的全局 `interaction_alert` 轻量广播。
class WorkInteractionAlertEvent {
  WorkInteractionAlertEvent({
    required this.sessionId,
    required this.cardId,
    required this.kind,
    this.toolName,
    this.questionCount,
    this.sessionTitle,
    required this.workspaceTitle,
    required this.at,
  });
  final String sessionId;
  final String cardId;

  /// 'approval' | 'question'
  final String kind;
  final String? toolName;
  final int? questionCount;
  final String? sessionTitle;

  /// registry title → cwd basename → 「未分组」。
  final String workspaceTitle;
  final DateTime at;
}

/// One workspace row riding `session_list.workspaces` (contract A1): the
/// desktop workspace-registry entity projected for phone-side grouping.
/// Field names are BYTE-FOR-BYTE identical to the host's TS interface
/// (packages/phone-lens/src/types.ts `WorkWorkspaceRow`) — four sites share
/// this contract (host/types/mock/App). `title` is optional purely as
/// defense — the dsh side guarantees a non-empty defaultWorkspaceTitle, so
/// real rows always carry it. Old hosts omit the field entirely → this side
/// degrades to pure cwd buckets (empty list = 现状).
class WorkWorkspaceRow {
  WorkWorkspaceRow({required this.workspaceId, required this.path, this.title});
  final String workspaceId;
  final String path;
  final String? title;
}

/// Renderable session-list group produced by [WorkStore.buildSessionGroups]
/// (pure function, unit-testable). 0-member groups (registry rows without
/// sessions) still render a header with "+" — empty-group hardening (V1 P6).
class WorkSessionGroup {
  WorkSessionGroup({
    required this.key,
    required this.title,
    this.repPath,
    required this.members,
  });

  /// Group key = WorkStore.normPath(cwd / registry path), or the literal
  /// [WorkStore.ungroupedGroupKey] for the trailing ungrouped pseudo-group
  /// (all bare-cwd sessions fold there — desktop-tree "未分组" parity).
  final String key;

  /// Header display name: registry title first, else cwd basename.
  final String title;

  /// Representative path for the header "+" (createSession cwd): registry
  /// path first, else the first member's cwd; null for the ungrouped
  /// pseudo-group (no single cwd to create a session in, no "+")
  /// (no "+" there).
  final String? repPath;
  final List<WorkSessionRow> members;
}

/// Mutable accumulation bucket behind [WorkStore.buildSessionGroups].
class _SessionGroupDraft {
  _SessionGroupDraft({
    required this.key,
    required this.title,
    this.repPath,
    this.registry = false,
  });
  final String key;
  final String title;
  final String? repPath;

  /// true = bucket seeded from a registry row (0 members still render).
  final bool registry;
  final List<WorkSessionRow> members = [];
}

/// One row of the host's `work_devices` presence broadcast (lane-08 §3.1):
/// which paired device is connected, which session it is currently watching,
/// and whether its heartbeat is fresh (host: online = ws OPEN && lastSeenAt
/// younger than PRESENCE_FRESH_MS=25s). The three-tier emphasis is computed
/// on THIS side per-viewer — the broadcast frame has no reference point.
class WorkDeviceRow {
  WorkDeviceRow({
    required this.deviceId,
    required this.name,
    this.sessionId,
    this.cwd,
    this.online = false,
  });
  final String deviceId;
  final String name;

  /// Session this device is subscribed to; null = sitting on the list page.
  final String? sessionId;

  /// cwd of that session (host cwdCache); null = unknown.
  final String? cwd;
  final bool online;
}

/// An in-flight request: its completer plus the wall-clock deadline the
/// timeout was armed with. The completer itself NEVER completes on timeout
/// (`future.timeout` returns null instead), so reaping by isCompleted alone
/// leaked one entry per lost ack (lane-03 issue-3) — _newReqId also drops
/// entries past their deadline.
class _PendingAck {
  _PendingAck(this.completer, this.deadline);
  final Completer<Map<String, dynamic>?> completer;
  final DateTime deadline;
}

/// Client-side bookkeeping for ONE local send, keyed by its idempotent
/// requestId (never by the transport reqId — that is minted per frame).
/// [_seq] is the store-local monotonic send order: it lets [_refold] anchor a
/// still-pending optimistic block next to the durable rows produced by LATER
/// local sends (a command's ack/journal can land after the body it precedes).
/// [groupId]/[ordinal]/[slashKind] survive the optimistic row being replaced
/// by its durable echo, so the rebuilt row keeps its bubble type and group.
class _ClientSendMeta {
  _ClientSendMeta({
    required this.sessionKey,
    required this.seq,
    this.groupId,
    this.ordinal,
    this.slashKind,
    this.placement = 'transcript',
  });
  final String sessionKey;
  final int seq;
  final String? groupId;
  final int? ordinal;
  final String? slashKind;

  /// `'transcript'` (shows in the timeline immediately), `'queued'` (host
  /// sends after the current turn — the optimistic row is hidden until the
  /// durable echo claims it) or `'steering'` (injected into the running turn;
  /// the optimistic row keeps showing).
  final String placement;
}

/// One row of the host's `approval_state.pending[]` (需求4:富化后含
/// kind/toolName/callId/reason/displayReason/questionCount/answerable/
/// expiresAt;旧 host 只有 id/toolName/reason —— 其余字段全部缺省容错)。
class WorkApproval {
  WorkApproval({
    required this.id,
    this.toolName,
    this.reason,
    this.kind,
    this.displayReason,
    this.questionCount,
    this.answerable,
    this.timedOut = false,
    this.expiresAt,
  });
  final String id;
  final String? toolName;
  final String? reason;

  /// 'approval' | 'question';null = host 未标注(旧 host)。
  final String? kind;
  final String? displayReason;

  /// question 待办里的问题数(只读镜像显示用;null = host 未给)。
  final int? questionCount;

  /// null = host 未标注(旧 host 或未知);false = 手机腿已超时,本机不可
  /// 代答(只读镜像);true = 本机可答 —— 此时真卡片应经 approval_request
  /// 落在 [WorkStore.pendingRequests],这里只作镜像。
  final bool? answerable;

  /// 1.3.8:5 分钟应答窗已过,但仍在 30 分钟宽限期内可答(真卡走
  /// approval_request 的 timedOut,本字段供 approval_state 对账/只读镜像用)。
  final bool timedOut;

  /// host 侧到期毫秒时间戳;null = host 未给。
  final int? expiresAt;
}

/// 回答一次审批/提问的结果(需求4改动7):[error] = 可显示的失败文案
/// (null = 已接受);[gone] = host 报「该请求已结束(可能在电脑端已处理)」
/// —— 卡已从 pendingRequests 移除,UI 侧提示后随 notifier 消失。
class WorkAnswerOutcome {
  WorkAnswerOutcome({this.error, this.gone = false});
  final String? error;
  final bool gone;
}

/// One interactive card (approval / question) pushed by the host's waterfall
/// answerer. Whichever end (phone/desktop) answers first wins; the loser's
/// card is torn down by approval_resolved.
class WorkInteraction {
  WorkInteraction({
    required this.id,
    required this.kind,
    this.toolName,
    this.callId,
    this.reason,
    this.displayReason,
    this.questions = const [],
    this.answerable,
    this.timedOut = false,
  });
  final String id;

  /// 'approval' | 'question'
  final String kind;
  final String? toolName;

  /// Links to the already-streamed tool row (desktop parity: never a second
  /// copy of the arguments — the timeline owns them).
  final String? callId;
  final String? reason;
  final String? displayReason;
  final List<WorkQuestion> questions;

  /// 需求4:null = 可答(默认);false = 手机腿已超时,真卡片降级只读态
  /// (answerApproval/answerQuestion 收到「已超时关闭」时本端就地翻转)。
  bool? answerable;

  /// 1.3.8:5 分钟应答窗已过但仍在宽限期内可答(host 重放/approval_state
  /// 会同步)。UI 用它在卡上加「已超时,仍可作答」提示 + 提交前确认。
  bool timedOut = false;

  /// Local state: this phone already sent an answer (button stays visible but
  /// disabled until approval_resolved arrives).
  bool answered = false;
}

/// One prompt inside a question card.
class WorkQuestion {
  WorkQuestion({
    required this.id,
    required this.question,
    this.detail,
    this.header,
    this.multiSelect = false,
    this.options = const [],
  });
  final String id;
  final String question;
  final String? detail;
  final String? header;
  final bool multiSelect;
  final List<WorkQuestionOption> options;
}

class WorkQuestionOption {
  WorkQuestionOption({required this.label, this.description});
  final String label;
  final String? description;
}

class WorkModelInfo {
  WorkModelInfo({
    required this.id,
    required this.name,
    this.description,
    this.efforts = const [],
    this.defaultEffort,
  });
  final String id;
  final String name;
  final String? description;
  final List<WorkEffortInfo> efforts;
  final String? defaultEffort;
}

class WorkEffortInfo {
  WorkEffortInfo({required this.id, required this.name, this.description});
  final String id;
  final String? name;
  final String? description;
}

class WorkModelGroup {
  WorkModelGroup({required this.id, required this.name, required this.models});
  final String id;
  final String name;
  final List<WorkModelInfo> models;
}

class WorkModelCatalog {
  WorkModelCatalog({
    required this.groups,
    this.defaultSelection,
    this.failures = const [],
  });
  final List<WorkModelGroup> groups;
  final Map<String, String>?
  defaultSelection; // {provider, model, reasoningEffort?}
  final List<String> failures;

  WorkModelInfo? find(String provider, String model) {
    for (final g in groups) {
      if (g.id != provider) continue;
      for (final m in g.models) {
        if (m.id == model) return m;
      }
    }
    return null;
  }

  /// 需求2:模型搜索纯函数(UI 无状态直接调用)。query 空返回原 [groups];
  /// model 的 name/id/description 命中保留该 model;provider 的 name/id 命中
  /// 保留整组;只返回非空组。大小写不敏感、trim 后包含匹配。
  List<WorkModelGroup> search(String query) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return groups;
    bool hit(String? s) => s != null && s.toLowerCase().contains(q);
    final out = <WorkModelGroup>[];
    for (final g in groups) {
      if (hit(g.name) || hit(g.id)) {
        out.add(g);
        continue;
      }
      final models = g.models
          .where((m) => hit(m.name) || hit(m.id) || hit(m.description))
          .toList();
      if (models.isNotEmpty) {
        out.add(WorkModelGroup(id: g.id, name: g.name, models: models));
      }
    }
    return out;
  }
}

/// 需求2:permission_catalog_req ack 里一个可选权限档位。value 是 host 白名单
/// 键(work_select_permission 原样回传),name 是 host 给的显示名。
class WorkPermissionOption {
  WorkPermissionOption({
    required this.value,
    required this.name,
    this.description,
  });
  final String value;
  final String name;
  final String? description;
}

/// 需求2:权限卡权威快照(permission_catalog_req ack data)。null = 尚未拉取或
/// 旧 host 静默丢弃该类型(UI 侧显示「电脑端插件需要升级」)。
class WorkPermissionState {
  WorkPermissionState({
    required this.options,
    required this.current,
    this.defaultPreset,
    this.writable = false,
  });

  /// 可选档位(host 目录为空时可能是空列表——UI 兜底提示)。
  final List<WorkPermissionOption> options;

  /// 当前档位键;host 约定无预设匹配时为 'custom'。
  final String current;

  /// 未来会话的默认档位(进程级,非本会话)。
  final String? defaultPreset;

  /// false = 会话未激活或宿主写路径不可用——卡片只读。
  final bool writable;

  WorkPermissionState copyWith({
    List<WorkPermissionOption>? options,
    String? current,
    String? defaultPreset,
    bool? writable,
  }) {
    return WorkPermissionState(
      options: options ?? this.options,
      current: current ?? this.current,
      defaultPreset: defaultPreset ?? this.defaultPreset,
      writable: writable ?? this.writable,
    );
  }
}

class WorkFileEntry {
  WorkFileEntry({
    required this.name,
    required this.type,
    this.size,
    this.mtimeMs,
  });
  final String name;
  final String type; // file | directory | other
  final int? size;

  /// host 1.2.2 起随 file_list 回的文件 mtime（ms）。旧 host 为 null。
  final int? mtimeMs;
}

/// 递归搜索结果中的一行（host `file_search`）。[path] 是相对会话 cwd 的
/// 正斜杠路径——下载索引与「一键下载/增量更新」都按它做键，不要用 name
/// 拼（同名文件可能散在不同子目录）。
class WorkFileSearchEntry {
  WorkFileSearchEntry({
    required this.path,
    required this.name,
    this.type = 'file',
    this.size,
    this.mtimeMs,
  });
  final String path;
  final String name;

  /// `file` | `directory`（1.2.2 起目录名也可搜；空 query 的批量扫描只回
  /// 文件，绝不会让「下载全部」把目录当文件入队）。
  final String type;
  final int? size;
  final int? mtimeMs;

  bool get isDirectory => type == 'directory';
}

/// `file_search` 的整包结果：[truncated] 表示 host 因 limit/深度/节点上限
/// 截断——批量操作必须把「只处理了一部分」如实告诉用户。
class WorkFileSearchResult {
  WorkFileSearchResult({required this.entries, required this.truncated});
  final List<WorkFileSearchEntry> entries;
  final bool truncated;
}

/// 1.2.1:会话统计快照(host `session_stats_req` ack data)。
///
/// 字段全部可空——它们是 dsh 三个独立投影(host 侧折叠)的并集,旧 host、
/// `migration-required` 的缓存提示、或提供方从未上报 usage 的会话都只会
/// 带回一部分。卡片按组显示「—」,绝不把缺失当 0。
///
/// 派生口径与桌面逐条对齐(dsh-client-ui-chat StatsPills +
/// dsh-client-ui-conversation ContextMeter):
/// - 上下文:`projectedTokens ?? pressureTokens` 除以 `contextWindow`,
///   `min(100, round(...))`(projected 含压缩后的 surface 增量重估);
/// - 命中:`cacheRead / (uncachedInput + cacheRead + cacheWrite)`,
///   四舍五入但不把 partial hit 夸成 100;
/// - 速度:`decodeTokens / (decodeMs / 1000)`,整条日志平均(桌面同口径)。
class WorkSessionStats {
  const WorkSessionStats({
    this.contextWindow,
    this.pressureTokens,
    this.projectedTokens,
    this.uncachedInputTokens,
    this.outputTokens,
    this.cacheReadTokens,
    this.cacheWriteTokens,
    this.turns,
    this.steps,
    this.llmMs,
    this.toolMs,
    this.ttftMs,
    this.ttftSteps,
    this.decodeMs,
    this.decodeTokens,
  });

  factory WorkSessionStats.fromJson(Map<String, dynamic> data) {
    int? n(Object? v) => v is num && v.isFinite && v >= 0 ? v.toInt() : null;
    return WorkSessionStats(
      contextWindow: n(data['contextWindow']),
      pressureTokens: n(data['pressureTokens']),
      projectedTokens: n(data['projectedTokens']),
      uncachedInputTokens: n(data['uncachedInputTokens']),
      outputTokens: n(data['outputTokens']),
      cacheReadTokens: n(data['cacheReadTokens']),
      cacheWriteTokens: n(data['cacheWriteTokens']),
      turns: n(data['turns']),
      steps: n(data['steps']),
      llmMs: n(data['llmMs']),
      toolMs: n(data['toolMs']),
      ttftMs: n(data['ttftMs']),
      ttftSteps: n(data['ttftSteps']),
      decodeMs: n(data['decodeMs']),
      decodeTokens: n(data['decodeTokens']),
    );
  }

  /// 最新路由的上下文容量(provider 在 `request/context` 里声明)。
  final int? contextWindow;

  /// 最近一次 provider 采样的 request prompt 规模(输入 + 缓存读 + 缓存写)。
  final int? pressureTokens;

  /// pressureTokens + 采样后 surface 增减的启发式重估;压缩后会变小。
  final int? projectedTokens;

  /// 整条日志的四个互斥桶。
  final int? uncachedInputTokens;
  final int? outputTokens;
  final int? cacheReadTokens;
  final int? cacheWriteTokens;

  /// 整条日志的回合/步数与墙钟(毫秒)。
  final int? turns;
  final int? steps;
  final int? llmMs;
  final int? toolMs;
  final int? ttftMs;
  final int? ttftSteps;
  final int? decodeMs;
  final int? decodeTokens;

  /// 下一次请求的 prompt 规模 token;两个候选都没有 → null。
  int? get usedTokens => projectedTokens ?? pressureTokens;

  /// 上下文占比(0-100 整数);分子或容量缺一 → null(桌面同判据)。
  int? get contextPercent {
    final used = usedTokens;
    final win = contextWindow;
    if (used == null || win == null || win <= 0) return null;
    return math.min(100, (used / win * 100).round());
  }

  /// 缓存命中率(0-100 整数,整条日志口径);无计费输入 → null。
  int? get cacheHitPercent {
    final read = cacheReadTokens;
    final uncached = uncachedInputTokens;
    final write = cacheWriteTokens;
    if (read == null || uncached == null || write == null) return null;
    final denom = read + uncached + write;
    if (denom <= 0) return null;
    if (read >= denom) return 100;
    // 分母口径下的真实命中:partial hit 不四舍五入成 100(桌面同一条铁律)
    return math.min(99, (read / denom * 100).round());
  }

  /// 输出速度(tok/s);没有带 outputTokens 的计时步 → null。
  double? get tokensPerSecond {
    final ms = decodeMs;
    final tok = decodeTokens;
    if (ms == null || tok == null || ms <= 0) return null;
    return tok / (ms / 1000);
  }

  /// 是否至少有一组可展示的读数(全空 = ack 声称成功但没数据)。
  bool get isEmpty =>
      contextPercent == null &&
      cacheHitPercent == null &&
      tokensPerSecond == null &&
      turns == null;
}

/// 需求5:子代理(subagent / subagent_fork 工具调用)的展示态。
///
/// 数据有两条路:host(`subagents_req` ack / `subagents` 广播)给的
/// 权威行,**`running` 字段才是权威运行态**——continuable 模式下 tool/result
/// 立刻返回 `started subagent <id>`,绝不能据此判断已完成;旧 host 不支持时
/// 静默降级到 [WorkStore.extractSubagents] 的本地工具行推断。
enum WorkSubagentState {
  /// 正在运行(host `running: true`,或本地推断的进行中)。
  running,

  /// 已提交后台续跑(continuable 模式)——结果只说明"已启动",不代表完成。
  started,

  /// 正常完成。
  done,

  /// 工具调用失败。
  failed,

  /// 调用行没等到结果就随回合结束(中断 / 旧 host 丢结果)。
  ended,
}

/// 需求5:会话设置「子代理」卡与二级弹层的一行数据。
class WorkSubagent {
  const WorkSubagent({
    required this.id,
    required this.label,
    this.mode,
    this.state = WorkSubagentState.started,
    this.toolName,
    this.seq,
    this.startedAt,
    this.hasChildren = false,
  });

  final String id;

  /// 展示标题:host 的 label,或本地从 arguments 里取的 description/name/
  /// prompt 首行;永远非空(空回退「子代理 `<id 前 8 位>`」)。
  final String label;

  /// 'one-shot' | 'continuable';null = host 未声明 / 本地推断不出来。
  final String? mode;

  final WorkSubagentState state;
  final String? toolName;

  /// durable seq(本地推断行的排序依据);host 行可为 null。
  final int? seq;
  final int? startedAt;
  final bool hasChildren;

  bool get running => state == WorkSubagentState.running;

  /// host 行(WorkSubagentRow)→ 展示态;缺 id 的非法行返回 null。
  /// 旧 host 只带 `running` 布尔:true→running,false→done(没有失败/结束信息)。
  static WorkSubagent? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id']?.toString().trim() ?? '';
    if (id.isEmpty) return null;
    final mode = switch (raw['mode']?.toString()) {
      'one-shot' => 'one-shot',
      'continuable' => 'continuable',
      _ => null,
    };
    return WorkSubagent(
      id: id,
      label: cleanLabel(raw['label']?.toString(), id),
      mode: mode,
      state: raw['running'] == true
          ? WorkSubagentState.running
          : WorkSubagentState.done,
      toolName: raw['toolName']?.toString(),
      seq: raw['seq'] is num ? (raw['seq'] as num).toInt() : null,
      startedAt: raw['startedAt'] is num
          ? (raw['startedAt'] as num).toInt()
          : null,
      hasChildren: raw['hasChildren'] == true,
    );
  }

  /// 标题清洗:换行/连续空白折成一个空格,trim 后截 60 个字符;空标签回退
  /// 「子代理 `<id 前 8 位>`」。
  static String cleanLabel(String? raw, String id) {
    final t = (raw ?? '').replaceAll(RegExp(r'\s+'), ' ').trim();
    if (t.isEmpty) {
      final short = id.length > 8 ? id.substring(0, 8) : id;
      return '子代理 $short';
    }
    return t.length > 60 ? t.substring(0, 60) : t;
  }

  /// 展示排序:运行中最前(seq 升序)→ 失败/已结束 → 已提交后台(started)
  /// → 已完成(seq 降序,最新在前)。
  static int compareForDisplay(WorkSubagent a, WorkSubagent b) {
    int rank(WorkSubagentState s) => switch (s) {
      WorkSubagentState.running => 0,
      WorkSubagentState.failed => 1,
      WorkSubagentState.ended => 2,
      WorkSubagentState.started => 3,
      WorkSubagentState.done => 4,
    };
    final r = rank(a.state).compareTo(rank(b.state));
    if (r != 0) return r;
    final as = a.seq ?? -1;
    final bs = b.seq ?? -1;
    return a.state == WorkSubagentState.done
        ? bs.compareTo(as)
        : as.compareTo(bs);
  }

  /// 就地按 [compareForDisplay] 排序(host 行与本地推断行共用同一口径)。
  static List<WorkSubagent> sorted(List<WorkSubagent> rows) {
    final out = List<WorkSubagent>.of(rows)..sort(compareForDisplay);
    return out;
  }
}

/// 需求6:快照加载阶段(加载文案分级)。旧 host 无 session_snapshot_begin/
/// kind 字段 → 永远停在 idle/downloadingFull 两态,文案退化为现行样式。
enum WorkSnapshotPhase {
  /// 未在加载。
  idle,

  /// 已收到 session_snapshot_begin(host 正在读会话文件,首片未到)。
  readingHost,

  /// full 语义首帧已到,分片下载中(转圈已撤,UI 切进度文案)。
  downloadingFull,

  /// 增量合并中(有缓存 hydrate / delta 帧)。
  applyingDelta,

  /// 快照完成。
  done,
}

/// 需求6:快照加载进度(已收到事件数 + host 声明的总量,旧 host 无总量)。
class WorkSnapshotProgress {
  const WorkSnapshotProgress({this.receivedEvents = 0, this.totalEvents});
  final int receivedEvents;
  final int? totalEvents;
}

/// 需求6:加载超 20 秒的兜底文案(UI 据此显示「重试/返回列表」按钮)。
const String kWorkSnapshotSlowFinalHint = '加载较慢，可返回列表稍后再试';

/// 「工作(Beta)」client state: owns the work websocket, folds durable events +
/// live stream frames into renderable rows, and relays phone→host requests.
///
/// Everything is request-driven (the host never speaks for the user), and the
/// whole store is inert until [attach] — no socket, no subscriptions, nothing.
class WorkStore {
  WorkStore._() {
    // 需求4:informationalPending 是 approvals × pendingRequests 的纯派生,
    // 两个源 notifier 任意一个写入即重算(detach/subscribe/work_hello 的清卡
    // 因此天然传导,无需各写入点手动同步)。
    approvals.addListener(_rederiveInformational);
    pendingRequests.addListener(_rederiveInformational);
  }
  static final instance = WorkStore._();

  /// Test seam: path_provider is a pigeon channel and unavailable in unit
  /// tests, so download tests point the destination root at a temp dir.
  static Future<Directory> Function()? documentsDirForTest;

  /// 需求4改动3:只读镜像 = approvals 中 answerable==false 的条目,或
  /// 「没有对应真卡片」(id 不在 pendingRequests)的条目 —— 后者涵盖旧 host
  /// (无 answerable 字段)与 answerable:true 但 payload 卡未到达两种情形,
  /// 前者 UI 显示为「手机端已超过可接管时限」终态。
  void _rederiveInformational() {
    final cardIds = {for (final c in pendingRequests.value) c.id};
    informationalPending.value = [
      for (final a in approvals.value)
        if (a.answerable == false || !cardIds.contains(a.id)) a,
    ];
  }

  WorkSocket? _socket;
  LensStore? _store;
  Timer? _kickDebounce;

  /// 需求 A6:是否处于已绑定(attach)状态。detach 后不再发会话完成事件——
  /// 迟到的 session_list 帧不该在断开后触发通知。
  bool _detached = true;

  final ValueNotifier<List<WorkSessionRow>> sessions = ValueNotifier([]);

  /// Desktop workspace-registry rows riding `session_list.workspaces`
  /// (contract A1): the session-list groups are keyed against these — a
  /// 0-member registry row still renders a header with "+" (empty-group
  /// hardening, V1 P6). Old hosts omit the field → stays empty forever =
  /// grouping degrades to pure cwd buckets (现状). Broadcast data shares the
  /// same treatment as [sessions]: cleared on detach.
  final ValueNotifier<List<WorkWorkspaceRow>> workspaces = ValueNotifier([]);
  final ValueNotifier<bool> loadingSessions = ValueNotifier(false);
  final ValueNotifier<String?> sessionListError = ValueNotifier(null);
  Timer? _sessionListTimer;

  /// 需求 A6:会话完成事件流(契约 #3)——背景通知层订阅它;store 只负责
  /// running true→false 的边沿与标题回退。broadcast controller 跨 detach
  /// 复用(订阅方在 App 生命周期内只注册一次)。
  final StreamController<WorkSessionDoneEvent> _sessionDone =
      StreamController<WorkSessionDoneEvent>.broadcast();
  Stream<WorkSessionDoneEvent> get sessionDoneEvents => _sessionDone.stream;

  /// 1.3.8:审批/提问卡到达事件流(通知层订阅)。
  final StreamController<WorkInteractionAlertEvent> _interactionAlert =
      StreamController<WorkInteractionAlertEvent>.broadcast();
  Stream<WorkInteractionAlertEvent> get interactionAlertEvents =>
      _interactionAlert.stream;

  /// 1.3.8:卡片已结算/失效(phone 作答成功、approval_resolved/alert_resolved、
  /// approval_state 对账移除、离开会话/detach)——通知层据此取消系统提醒。
  final StreamController<String> _interactionSettled =
      StreamController<String>.broadcast();
  Stream<String> get interactionSettledEvents => _interactionSettled.stream;

  final ValueNotifier<String?> subscribedId = ValueNotifier(null);
  final ValueNotifier<bool> loadingSnapshot = ValueNotifier(false);
  final ValueNotifier<String?> snapshotError = ValueNotifier(null);
  // 需求6:加载文案分级——phase/进度/慢提示三个 notifier + 停滞看门狗
  // (原「订阅后 12 秒硬超时」改为「每收到帧重置、连续约 10 秒无帧才报」)。
  final ValueNotifier<WorkSnapshotPhase> snapshotPhase = ValueNotifier(
    WorkSnapshotPhase.idle,
  );
  final ValueNotifier<WorkSnapshotProgress> snapshotProgress = ValueNotifier(
    const WorkSnapshotProgress(),
  );
  final ValueNotifier<String?> snapshotSlowHint = ValueNotifier(null);
  Timer? _snapshotStallTimer;

  // 需求6:订阅对账簿记——代际计数(旧订阅的迟到帧一律丢弃)、当前订阅的
  // reqId(帧 reqId 对账;null/帧无 reqId = 放行,兼容旧 host)、本订阅是否
  // 按增量语义发送(sinceSeq)且缓存可信、以及进度/速率窗口状态。
  int _subscribeGen = 0;
  String? _subscribeReqId;
  bool _subscribeDelta = false;

  /// 本次订阅周期内本地是否拥有(或将收到)完整视图——只有 true 才允许在
  /// done 时 markComplete,防止「只收到 delta 的残缺事件集」被标成完整缓存。
  bool _snapshotOwnsFull = false;
  int _snapshotReceived = 0;
  int _snapshotBytesSeen = 0;

  /// 本次订阅周期内已收到的快照分片序号(host 1-based:chunkIndex/chunkTotal)。
  /// 大快照被 host 按字节切成多片时,每片都带 kind/reset=false 语义——封口必须
  /// 等分片到齐,否则「只剩最后一片」会被误标成完整缓存。每次发起订阅
  /// (_sendSubscribe)与首片重置时清空。
  final Set<int> _snapshotChunksSeen = {};

  /// distrust 且本帧是 delta 时已重发过一次全量订阅的会话:每个订阅周期最多
  /// 重试一次(防 host 持续回 delta 时无限重订);全量基线封口后复位。
  final Set<String> _distrustRetried = {};
  DateTime? _snapshotStartAt;
  Duration _rateMark = Duration.zero;
  int _rateMarkBytes = 0;

  // 需求6:会话本地缓存(serverKey 维度懒初始化;init 失败时保持 null =
  // 一切退化为现行全量直连路径)。
  WorkCache? _cache;
  String? _cacheServerKey;

  final ValueNotifier<List<WorkItem>> items = ValueNotifier([]);

  /// Live streaming buffer for the in-flight assistant reply (the phone's own
  /// conflate: chunks land here and the UI reads the latest value per frame).
  final ValueNotifier<String> streamingText = ValueNotifier('');

  /// G1(B5-1·M1): 思维链实时缓冲——上游协议里 reasoning-delta 与 text-delta
  /// 的文本字段同名都叫 text，按字段取值会把思维链混进正文流（直出+裸拼接）。
  /// 分道后思维链进独立 notifier，由渲染层自监听（work_screen _StreamingRow
  /// 分区渲染：默认收起为固定占位行），不再推动正文流高度。
  final ValueNotifier<String> streamingReasoning = ValueNotifier('');

  /// 过程尾部预览:除主输出正文外的所有 live 过程输出(思考 delta、
  /// 工具调用摘要行、tool/call 之后的次级输出文本)的尾部窗口。底部两行
  /// 小框直接监听;正文开始流式时清空关框。
  final ValueNotifier<String> processTail = ValueNotifier('');
  static const int _processTailMaxChars = 1200;
  bool _processTailTextStarted = false;

  /// 需求3:live 思维链段归档,`<sessionId>:t<turn>` → 文本。turn 边界
  /// (stream start / stream end→tail refresh 双清)把 [streamingReasoning]
  /// 的当前值转入此 map,供 _refold 在 durable journal 缺该回合 reasoning 时
  /// 兜底并入组(防重复:durable 已折叠即跳过并入);durable turn/end、
  /// detach、subscribe(其他会话)清理——会话命名空间规则与 [_liveTurn] 同款。
  final Map<String, String> _liveReasoningByTurn = {};

  /// Live reasoning segments, namespaced by session and grouped by local
  /// requestId. Unlike the turn-level fallback above, this keeps every step:
  /// the first segment is folded as soon as its first delta flushes, and a
  /// later start cannot overwrite it. `live-reasoning-step:*` rows carry the
  /// same stable identity so durable step merges can replace them in place.
  final Map<String, Map<String, WorkItem>> _liveReasoningSegments = {};

  /// 需求 A4:块级 live 文本 notifier——`<sid>:<owner>:r:<step>`(思考链) /
  /// `<sid>:<owner>:t:<step>`(次级输出)。首个 delta 才 putIfAbsent;块在
  /// [_rebuildBlocks] 里按同一键挂 liveKey。会话/回合边界 remove+dispose
  /// (detach、subscribe、丢弃待处理组、durable turn/end)。
  final Map<String, ValueNotifier<String>> _liveBlockText = {};

  /// 需求 A4:已出现 tool/call live 回声的 step(`<sid>:<owner>:<step>`)。
  /// 块层据此为「有过程、无 durable 正文」的 step 生成 synthetic 次级输出块。
  final Set<String> _processStepKeys = {};

  /// 需求 A4:已由 durable 正文定稿的 step 键(同上格式)。命中后同 step 的
  /// live 正文 delta 一律丢弃,durable 文本单调提升 notifier 且不缩短。
  final Set<String> _durableBlockSteps = {};

  /// 块级流式文本(契约 #2):liveKey → 当前 live 文本;null/未知 = 无 live
  /// 文本,渲染 durable 行即可。
  ValueListenable<String>? blockText(String? key) =>
      key == null ? null : _liveBlockText[key];

  /// 按谓词移除块 notifier 并 dispose(会话/回合边界的统一清理口)。
  void _disposeBlockTextWhere(bool Function(String) test) {
    final keys = _liveBlockText.keys.where(test).toList(growable: false);
    for (final k in keys) {
      _liveBlockText.remove(k)?.dispose();
    }
  }

  /// Local prompt → process-group handoff. One group is shared by the send
  /// placeholder, stream starts and durable turn/start; the turn remains
  /// unknown until the host supplies it. No second synthetic group is minted.
  final Map<String, WorkTurnGroup> _pendingProcessGroups = {};

  /// Turn → local requestId, retained after the placeholder key is replaced
  /// by `t<turn>` so expand overrides and later steps keep the same owner.
  final Map<String, String> _processRequestByTurn = {};

  String? _liveReasoningOwner(String sid) {
    final turn = _liveTurn[sid];
    if (turn != null) {
      final byTurn = _processRequestByTurn['$sid:t$turn'];
      if (byTurn != null) return byTurn;
    }
    final owners = _pendingProcessGroups.entries
        .where((e) => e.value.turn == turn && e.value.turn != null)
        .map((e) => e.key)
        .toList();
    if (owners.isNotEmpty) return owners.last;
    final unattached = _pendingProcessGroups.entries
        .where((e) => e.value.turn == null)
        .map((e) => e.key)
        .toList();
    return unattached.isEmpty ? null : unattached.last;
  }

  /// 需求 A4:过程块的 live owner——组的本地发送优先;没有本地发送(宿主持久
  /// 化 turn 直接进视野,如电脑端发起)时用 `turn:<turn>` 兜底,这样 durable
  /// 回合的块也能挂上 live 段与块 notifier(契约 #1/#2)。
  String? _liveSegmentOwner(WorkTurnGroup g) =>
      _processOwnerForGroup(g) ?? (g.turn != null ? 'turn:${g.turn}' : null);

  /// tool/call live 回声的 owner:优先当前组;组不在本折(无 durable turn/start)
  /// 时按 [_liveReasoningOwner] 找待处理组(本地发送),最后退当前 stream 的
  /// turn——与 [_flushStreamBuffer] 的 owner 口径一致。
  String? _liveOwnerForTool(WorkTurnGroup? g) {
    final owner = g == null ? null : _liveSegmentOwner(g);
    if (owner != null) return owner;
    return _liveReasoningOwner(subscribedId.value ?? '') ??
        (_streamTurn != null ? 'turn:$_streamTurn' : null);
  }

  /// Stable step identity for hosts whose start frame omits `step`: count
  /// starts per local send instead of reusing one segment for every step.
  /// Returns the BARE number (real `data.step` payloads are numbers, and the
  /// block layer parses them with int.tryParse) and keys the counter by
  /// `<sid>:<requestId | turn:<turn>>` — the same owner live segments use, so
  /// a stream without a pending group still counts instead of restarting.
  String _nextReasoningStep(String? requestId) {
    final sid = subscribedId.value ?? '';
    final key = _reasoningStepKey(sid, requestId);
    final next = (_activeReasoningStep[key] ?? 0) + 1;
    _activeReasoningStep[key] = next;
    return '$next';
  }

  /// 计数器键:本地发送优先,否则当前 stream 的 turn(无待处理组的流也有稳定
  /// owner,与 [_liveSegmentOwner] 的 `turn:<turn>` 口径一致)。
  String _reasoningStepKey(String sid, String? requestId) =>
      '$sid:${requestId ?? 'turn:$_streamTurn'}';

  final Map<String, int> _activeReasoningStep = {};

  /// 需求 A4 问题 7:live 回合/段/块状态的**会话保留集**(最近订阅在前,上限
  /// [_maxRetainedLiveSessions])。切会话不再销毁上一会话的 live 态——用户
  /// 退出当前会话 / 切到别的会话再看回来是最高频手势,进行中的回合必须完整
  /// 恢复(否则只剩「执行中…」空壳:过程块全丢、折叠按钮消失、正在流的内容
  /// 打不开)。
  ///
  /// 安全性:所有键都带 `<sessionId>:` 前缀,读取只针对**当前订阅会话**
  /// ([_rebuildBlocks] / [_flushStreamBuffer] 都用 `subscribedId.value`
  /// 拼键),保留别的会话的条目不可能串味——与 `_turnExpand` 的 S2-03
  /// 命名空间规则同款。上限避免无限增长;超出者按最久未访问淘汰。
  static const int _maxRetainedLiveSessions = 6;
  final List<String> _liveSessionOrder = [];

  /// 记录一次订阅:该会话置为最近访问,超出上限的最久会话出列。
  void _retainLiveSession(String sessionId) {
    if (sessionId.isEmpty) return;
    _liveSessionOrder
      ..remove(sessionId)
      ..insert(0, sessionId);
    while (_liveSessionOrder.length > _maxRetainedLiveSessions) {
      _liveSessionOrder.removeLast();
    }
  }

  /// 该会话的 live 态是否仍需保留(在保留集内)。
  bool _retainsLiveSession(String? sessionId) =>
      sessionId != null && _liveSessionOrder.contains(sessionId);

  /// `<sessionId>:<rest>` 键的会话段(sessionId 从不含 ':')。
  static String _sidOfNamespacedKey(String key) {
    final i = key.indexOf(':');
    return i <= 0 ? '' : key.substring(0, i);
  }

  /// 淘汰保留集之外的 live 态(切会话 / 重订阅时调用)。保留集内的会话
  /// 条目一律不动——重进时 owner 与 step 口径必须与退出前完全一致,否则
  /// 块键对不上,内容进不了正确的段。
  void _clearLiveStateOutsideRetained() {
    _pendingProcessGroups.removeWhere((_, g) {
      final sid = g.localRequestId == null
          ? null
          : _clientSends[g.localRequestId]?.sessionKey;
      return !_retainsLiveSession(sid);
    });
    _processRequestByTurn.removeWhere(
      (k, _) => !_retainsLiveSession(_sidOfNamespacedKey(k)),
    );
    _liveReasoningSegments.removeWhere(
      (k, _) => !_retainsLiveSession(_sidOfNamespacedKey(k)),
    );
    _activeReasoningStep.removeWhere(
      (k, _) => !_retainsLiveSession(_sidOfNamespacedKey(k)),
    );
    _liveReasoningByTurn.removeWhere(
      (k, _) => !_retainsLiveSession(_sidOfNamespacedKey(k)),
    );
    _liveTurn.removeWhere((k, _) => !_retainsLiveSession(k));
    // 需求 A4:块级状态同会话命名空间——保留集外的 step 键/durable 标记/
    // 块 notifier 全部丢弃(notifier 一并 dispose),保留集内照旧存活。
    _processStepKeys.removeWhere((k) => !_retainsLiveSession(_sidOfNamespacedKey(k)));
    _durableBlockSteps.removeWhere(
      (k) => !_retainsLiveSession(_sidOfNamespacedKey(k)),
    );
    _disposeBlockTextWhere((k) => !_retainsLiveSession(_sidOfNamespacedKey(k)));
    // 块/主折叠展开态同理:用户点开的折叠不该因为切走再回来而复位。
    _turnExpand.removeWhere(
      (k, _) => !_retainsLiveSession(_sidOfNamespacedKey(k)),
    );
    _blockExpand.removeWhere(
      (k, _) => !_retainsLiveSession(_sidOfNamespacedKey(k)),
    );
    // 本地发送簿记按会话过滤:保留集内的存活(重进后 durable 行仍需
    // group/skill/order 身份,且 `_pendingProcessGroups` 的会话归属靠它)。
    _clientSends.removeWhere((rid, meta) => !_retainsLiveSession(meta.sessionKey));
    _clientCommandFolded.removeWhere((rid) => !_clientSends.containsKey(rid));
  }

  /// 需求 A4 问题 7:subscribe 里的会话隔离口——**本会话**的 live 段/块
  /// notifier/step 标记一律保留(重进时 owner 与 step 口径必须与退出前完全
  /// 一致,否则块键对不上、正在流的内容进不了正确的段);其它会话的条目
  /// 按保留集([_liveSessionOrder])淘汰,不在保留集内的直接丢弃。
  void _clearProcessStateForSession(String keepSessionId) {
    _pendingProcessGroups.removeWhere((_, g) {
      final sid = g.localRequestId == null
          ? null
          : _clientSends[g.localRequestId]?.sessionKey;
      return sid != keepSessionId && !_retainsLiveSession(sid);
    });
    _processRequestByTurn.removeWhere(
      (k, _) =>
          !k.startsWith('$keepSessionId:') &&
          !_retainsLiveSession(_sidOfNamespacedKey(k)),
    );
    _liveReasoningSegments.removeWhere(
      (k, _) =>
          !k.startsWith('$keepSessionId:') &&
          !_retainsLiveSession(_sidOfNamespacedKey(k)),
    );
    _activeReasoningStep.removeWhere(
      (k, _) =>
          !k.startsWith('$keepSessionId:') &&
          !_retainsLiveSession(_sidOfNamespacedKey(k)),
    );
    // 需求 A4:块级状态同会话命名空间——保留集外的 step 键/durable 标记/
    // 块 notifier 全部丢弃(notifier 一并 dispose),本会话与保留集内照旧存活。
    _processStepKeys.removeWhere(
      (k) =>
          !k.startsWith('$keepSessionId:') &&
          !_retainsLiveSession(_sidOfNamespacedKey(k)),
    );
    _durableBlockSteps.removeWhere(
      (k) =>
          !k.startsWith('$keepSessionId:') &&
          !_retainsLiveSession(_sidOfNamespacedKey(k)),
    );
    _disposeBlockTextWhere(
      (k) =>
          !k.startsWith('$keepSessionId:') &&
          !_retainsLiveSession(_sidOfNamespacedKey(k)),
    );
  }

  final ValueNotifier<bool> agentRunning = ValueNotifier(false);

  /// Reason of the last observed turn/end (completed / interrupted / error /
  /// max-tokens / aborted …), surfaced as a status chip under the timeline.
  final ValueNotifier<String?> lastTurnEnd = ValueNotifier(null);
  final ValueNotifier<List<WorkApproval>> approvals = ValueNotifier([]);

  /// Interactive cards (approval/question) with real payloads — the old
  /// kind-only [approvals] mirror stays as the fallback for old hosts.
  final ValueNotifier<List<WorkInteraction>> pendingRequests = ValueNotifier(
    [],
  );

  /// 需求4:只读镜像待办 —— [approvals] 里「手机腿已超时(answerable:false)」
  /// 或「没有对应真卡片」的条目,由 _rederiveInformational 从 approvals ×
  /// pendingRequests 派生。绝不并进 [pendingRequests]:那里的卡会被
  /// _hasPendingQuestion 当真提问消费、也会被 approval_state 的
  /// interactionIds 对账(744-757 段)当作已 settle 删掉。
  final ValueNotifier<List<WorkApproval>> informationalPending = ValueNotifier(
    [],
  );

  /// Devices currently connected to the host (work_devices broadcast, lane-08
  /// §3.1) — data source for the in-chat devices sheet. Cleared on detach.
  final ValueNotifier<List<WorkDeviceRow>> devices = ValueNotifier([]);
  final ValueNotifier<WorkModelCatalog?> catalog = ValueNotifier(null);
  final ValueNotifier<Map<String, String>?> currentModel = ValueNotifier(null);

  /// 需求2:权限卡快照(PermissionSnapshot)。null = 未拉取/旧 host——入口 sheet
  /// 权限卡显示兜底文案。detach/subscribe 清空(会话命名空间规则同 currentModel)。
  final ValueNotifier<WorkPermissionState?> permissionState = ValueNotifier(
    null,
  );

  /// 1.2.1:会话统计(上下文占比 / 缓存命中 / 输出速度)。null = 未拉取或旧
  /// host 静默丢弃 `session_stats_req`(入口卡显示「—」)。detach/subscribe
  /// 清空——同一个 notifier 绝不跨会话残留(同 permissionState 的命名空间规则)。
  final ValueNotifier<WorkSessionStats?> sessionStats = ValueNotifier(null);

  /// 需求5:本会话的子代理(host `subagents` 广播 / `subagents_req` ack)。
  /// null = 尚未获取或旧 host 不支持——UI 静默降级到
  /// [WorkStore.extractSubagents] 的本地工具行推断;[] = host 明确回了空列表,
  /// 此时不再用本地推断(host 是权威)。detach/subscribe 清空,与其它会话
  /// 命名空间的 notifier 同规则。
  final ValueNotifier<List<WorkSubagent>?> subagents = ValueNotifier(null);

  /// 1.2.3: the subscribed session's Agent preset id (standard/ptc/minimal/
  /// cordis or a custom id). null = old host / not read yet — the settings
  /// sheet title then stays plain「会话设置」. Namespaced like the other
  /// per-session notifiers (cleared on detach/subscribe).
  final ValueNotifier<String?> sessionPreset = ValueNotifier(null);

  /// sid → preset confirmed by the host (create ack / session_preset push).
  /// Only host-confirmed values land here, so a user's choice against an old
  /// host never masquerades as the session's actual mode.
  final Map<String, String> _presetHints = {};
  final ValueNotifier<bool> loadingOlder = ValueNotifier(false);
  bool hasMoreHistory = false;

  /// seq → already folded (durable merge key), NAMESPACED PER SESSION: dsh
  /// counts seq per session from 0 (recheck-3), so a flat Set would let one
  /// session's numbers silently swallow another session's events. Echoes
  /// (seq=-1) bypass this.
  final Map<String, Set<int>> _seenSeqs = {};

  /// Turn number of the agent turn currently streaming, PER SESSION (dsh
  /// counts turns per session — same D4 namespace rule as _seenSeqs above:
  /// keyed by bare sessionId, values never mix across sessions). Recorded
  /// from stream `start` frames; drives _refold's synthetic live-turn group
  /// when the durable turn/start fell outside the paging window. Cleared by
  /// the matching durable turn/end, subscribe (other sessions only) and
  /// detach — a mid-turn stream `end` or a running:false session_state does
  /// NOT clear it: a multi-stream turn is not over at its first segment.
  final Map<String, int> _liveTurn = {};

  /// Durable events not yet folded into rows (refold happens per frame tick).
  final List<Map<String, dynamic>> _pendingEvents = [];

  /// Live echoes (seq=-1), folded AFTER every durable event so an echo can
  /// never fold ahead of its durable twin and reorder the timeline.
  final List<Map<String, dynamic>> _pendingEchoes = [];

  /// reqId → in-flight request (completer + timeout deadline) for
  /// request/response messages (files, model catalog…).
  final Map<String, _PendingAck> _pendingAcks = {};

  /// reqIds whose caller wants the WHOLE ack frame (`ok`/`reason`/data
  /// merged) instead of the legacy bare-payload shape — without this the
  /// ok/reason envelope is lost and success reads as failure.
  final Set<String> _statusAcks = {};

  /// Optimistic user rows awaiting their durable echo, by requestId.
  final Map<String, WorkItem> _pendingRows = {};

  /// Prompt sends whose work_ack timed out. They remain retryable with the
  /// SAME requestId after reconnect (the host's prompt persistence dedupes it).
  /// Commands are deliberately excluded unless the host advertises command
  /// idempotency; blindly replaying /compact could compact twice.
  final Map<String, Map<String, dynamic>> _uncertainPromptSends = {};

  /// requestId → local send bookkeeping (monotonic order, client group,
  /// ordinal, slashKind). Entries outlive the optimistic row: the durable row
  /// rebuilt from the journal must keep the group/skill identity and must be
  /// orderable against newer pending sends. Pruned to the current session on
  /// subscribe and cleared on detach; capped so a long-lived store cannot grow
  /// without bound.
  final Map<String, _ClientSendMeta> _clientSends = {};
  int _localSendSeq = 0;
  static const int _clientSendsCap = 4000;

  /// requestIds whose command/run already adopted their optimistic row. The
  /// row stays in [_pendingRows] (so a later ack can still settle kind/text on
  /// the SAME object); the tail merge skips it because command/run re-adds it
  /// at its durable position on every refold.
  final Set<String> _clientCommandFolded = {};

  /// Last `commandPlan` the host attached to a work_send ack (split-send
  /// hint). Public read-only accessor: [lastCommandPlan] /
  /// [commandPlanReason]. send() clears it when a new send starts.
  Map<String, dynamic>? _lastCommandPlan;
  String? _lastCommandPlanReason;

  /// Image bytes THIS phone attached to each send, keyed by requestId. When
  /// the durable user/message later rebuilds the row (the optimistic row was
  /// already adopted by the live echo), the real thumbnails are restored from
  /// here — the durable event carries only attachment names, no bytes.
  final Map<String, List<WorkImage>> _sentImageBytes = {};

  /// Per-turn expand overrides (group key → user's manual open/closed), KEYS
  /// NAMESPACED PER SESSION as `<sessionId>:<groupKey>` — dsh restarts turn
  /// numbers per session, so bare keys like `t1` let session A's tap pop
  /// session B's fold (audit S2-03). Lives here, not on the group: groups
  /// are rebuilt on every refold. Absence means collapsed — the ONLY default
  /// (no rule auto-expands a turn); cleared for other sessions on subscribe
  /// and entirely on detach.
  final Map<String, bool> _turnExpand = {};

  /// Namespaced map key for [groupKey] — the ONLY way [_turnExpand] is read
  /// or written, so the key format never leaks to callers (UI keeps passing
  /// the bare group.key).
  String _turnExpandKey(String groupKey) =>
      '${subscribedId.value ?? ''}:$groupKey';

  /// 需求 A4:块级展开态,键 `<sessionId>:<groupKey>#<blockId>`(占位组交接
  /// 时另有 `<sessionId>:t<turn>#<blockId>` 前缀供清态)。默认收起;主折叠
  /// 收起时由 [setTurnExpanded] 按两个前缀清空(契约 #2)。
  /// **过程块(`p<step>`)与次级输出段(`s<step>`)都存**——两类块都可折叠。
  final Map<String, bool> _blockExpand = {};

  /// A local placeholder and its durable turn use different keys. Carry BOTH
  /// directions so a user tap is never lost at handoff (including a stale
  /// placeholder that arrives after the durable group).
  void _handoffTurnExpand(String from, String to) {
    final sid = subscribedId.value ?? '';
    final fromKey = '$sid:$from';
    final toKey = '$sid:$to';
    final override = _turnExpand.remove(fromKey);
    if (override == null) return;
    _turnExpand[toKey] = _turnExpand[toKey] ?? override;
  }

  /// Session-list group fold overrides (group key → user's manual
  /// open/closed), keys are the BARE group key (WorkStore.normPath cwd /
  /// registry path, or the literal ungroupedGroupKey) — the session list is not scoped
  /// to any one session, so unlike [_turnExpand] there is no
  /// `<sessionId>:` prefix. absence = follow the default rule (any member
  /// running → expanded, else collapsed); NEVER auto-written — only a
  /// header tap writes here, so a poll-driven running flip can never stomp
  /// a manual state. Cross-launch memory: prefs (`lens.workGroupExpand`)
  /// is the persistence layer, [attach] preloads it — detach/subscribe
  /// clear-lists deliberately DON'T touch this map (the _turnExpand
  /// precedent: fold overrides survive re-subscribe of the same list).
  final Map<String, bool> _groupExpand = {};

  /// workspace-changes line-count summaries keyed by `<sessionId>:<seq>` —
  /// seq is per-session (recheck-3), so a bare-seq key leaked one session's
  /// "edited N files" summary into another (lane-06 issue-1).
  final Map<String, Map<String, dynamic>> _changesCache = {};

  /// Same `<sessionId>:<seq>` key as the cache: a bare-seq inflight set let
  /// one session's pending summary suppress the same seq in another session.
  final Set<String> _changesInflight = {};

  /// Coalescing buffers for stream chunks (see _ingestStreamFrame) — chunks
  /// land here and a 50ms timer flushes them into streamingText /
  /// streamingReasoning once. G1(B5-1·M1): 双缓冲按 chunk type 分道（正文 /
  /// 思维链），同一个 50ms 定时器同步 flush。
  final StringBuffer _streamBufText = StringBuffer();
  final StringBuffer _streamBufReasoning = StringBuffer();
  Timer? _streamFlushTimer;

  /// True while the work WS is down mid-session: the chat view shows an
  /// inline banner (the top-bar link chip lives on the session list only) and
  /// the composer's stop button explains itself — nothing can reach the host.
  final ValueNotifier<bool> linkDown = ValueNotifier(false);

  /// 1.3.7 autoSelect 结果报告（工作页横幅）：正在寻找 / 已自动切换 / 未找到。
  /// setAutoSelectStatus 带自动清除定时器（成功 6s / 失败 8s）。
  final ValueNotifier<String?> autoSelectStatus = ValueNotifier(null);
  Timer? _autoSelectStatusTimer;
  void _setAutoSelectStatus(String? msg, {Duration? clearAfter}) {
    _autoSelectStatusTimer?.cancel();
    _autoSelectStatusTimer = null;
    autoSelectStatus.value = msg;
    if (msg != null && clearAfter != null) {
      _autoSelectStatusTimer = Timer(clearAfter, () {
        if (autoSelectStatus.value == msg) autoSelectStatus.value = null;
      });
    }
  }

  /// Mirrors WorkSocket.hostRefused (the live socket swaps on re-attach, so
  /// the UI can't hold the socket's notifier directly): 4003 = the PC side's
  /// beta switch is off, which deserves its own hint, not a generic "未连接".
  final ValueNotifier<bool> hostRefused = ValueNotifier(false);

  /// Mirrors WorkSocket.relayBlocked (4009 relay-blocked)：仅 P2P 直连守卫
  /// 检测到经中继转发而主动断开。UI 提示专用，不影响自动重连。
  final ValueNotifier<bool> relayBlocked = ValueNotifier(false);

  /// Capability flags from the current host's work_hello. Empty on legacy
  /// hosts. Never infer these from the package version: a profile can contain
  /// an old build whose package.json was already bumped.
  final ValueNotifier<Map<String, bool>> hostCapabilities = ValueNotifier({});

  bool get hostSupportsCommandInputModes =>
      hostCapabilities.value['commandInputModes'] == true;

  /// 1.2.5: the host serves `session_search` (dialogue-content search across
  /// sessions). Legacy hosts omit the flag — the phone then keeps its local
  /// title/cwd filter and never sends the request (no timeout, no error).
  bool get hostSupportsSessionSearch =>
      hostCapabilities.value['sessionSearch'] == true;

  /// 1.4.0: the host serves within-session `session_search` (`sessionId`) and
  /// returns event seq/time so the App can locate the exact round. Legacy
  /// hosts omit it → the App scans its loaded durable events locally instead.
  bool get hostSupportsSessionSearchWithin =>
      hostCapabilities.value['sessionSearchWithin'] == true;

  /// Pending-queue protocol (host-side send queue): `work_hello.capabilities`
  /// carries `queue` / `queueResume` / `queueEditAttachments`. Legacy hosts
  /// omit them → `send()` always uses `'transcript'` placement and the queue
  /// UI stays hidden.
  bool get hostSupportsQueue => hostCapabilities.value['queue'] == true;
  bool get hostSupportsQueueResume =>
      hostCapabilities.value['queueResume'] == true;
  bool get hostSupportsQueueEditAttachments =>
      hostCapabilities.value['queueEditAttachments'] == true;

  /// Host-pushed pending queue of the subscribed session, merged with the
  /// local optimistic queued sends not yet confirmed by the host.
  final ValueNotifier<WorkQueueState> workQueue = ValueNotifier(
    const WorkQueueState(),
  );
  WorkQueueState _hostQueue = const WorkQueueState();
  int _queueRevision = 0;

  /// requestIds the host has confirmed at least once (their local
  /// `_pendingRows` twin was retired) — used to release the pinned image
  /// bytes once the claimed item leaves the queue.
  final Set<String> _queueConfirmedRids = {};

  /// True while any turn group is still open (`endReason == null`). Derived
  /// at the end of every [_refold]. `agentRunning` alone blinks false between
  /// tool steps (every stream attempt end clears it), which made the composer
  /// flip back to the send arrow mid-turn — [modelBusy] is the stable signal.
  final ValueNotifier<bool> turnOpen = ValueNotifier(false);

  /// True while a `work_cancel` request is in flight (stop button disabled).
  final ValueNotifier<bool> cancelPending = ValueNotifier(false);

  /// Stable "the model is busy" signal for the composer: a host-reported run
  /// OR a still-open turn group (thinking/tool gap between stream attempts).
  bool get modelBusy => agentRunning.value || turnOpen.value;

  /// 1.2.5 / 1.3.8: content-search state for the session-list search box. One
  /// active query at a time; `searching` drives the small spinner, `items` the
  /// 内容匹配 section, `loadingMore`/`expanded` the "加载更多" paging flow,
  /// `unavailable`/`complete`/`indexState` the dsh 0.4.0 index status hints.
  final ValueNotifier<WorkContentSearchState> contentSearch =
      ValueNotifier(const WorkContentSearchState());
  Timer? _contentSearchDebounce;
  Timer? _contentSearchTimeout;
  int _contentSearchGen = 0;
  String? _contentSearchReqId;

  /// The in-flight response is a "加载更多" page that must merge into the
  /// visible items (rather than replace them). Cleared when the response lands.
  bool _contentSearchAppending = false;

  /// 1.4.0: session search-navigator state (see [WorkSessionSearchNavState]).
  /// Null = normal round mode (the rail is shown as usual).
  final ValueNotifier<WorkSessionSearchNavState?> contentSearchNav =
      ValueNotifier(null);
  Timer? _navSearchTimer;
  int _navSearchGen = 0;
  String? _navSearchReqId;

  /// Non-null = the session being viewed was archived on the desktop while
  /// the phone sat in it: persistent banner in the chat view, sends are
  /// rejected by the host with the same reason.
  final ValueNotifier<String?> archivedBanner = ValueNotifier(null);

  /// Public read-only view of the split-send hint carried by the most recent
  /// work_send ack (`data.commandPlan`). Null until an ack supplies one;
  /// cleared at the start of every [send]. The composer reads it after a
  /// failed send to finish a command/body split retry.
  Map<String, dynamic>? get lastCommandPlan => _lastCommandPlan;

  /// Convenience: the reason inside [lastCommandPlan] (or the flat
  /// `commandPlanReason` field some hosts may send). Null when absent.
  String? get commandPlanReason => _lastCommandPlanReason;

  /// Alias kept for callers that name it explicitly.
  String? get lastCommandPlanReason => _lastCommandPlanReason;

  String? _host;
  int _port = 0;
  /// 当前绑定的 scheme（'http' 默认 / 'https' 远程，1.3.7）。换 scheme 即是
  /// 换链路（ws:// vs wss://），attach 的配置比较必须带上它。
  String _scheme = 'http';

  bool get isEnabled => _store?.workBetaEnabled ?? false;

  /// This phone's pairing id (the work_devices rows use it as "me").
  String get selfDeviceId => _deviceId;

  // Test seams (both null in production): [feedFrameForTest] drives the
  // store's normal frame dispatch without a socket; [sendSinkForTest]
  // captures what the store would send instead of touching WorkSocket.
  void feedFrameForTest(Map<String, dynamic> frame) => _onFrame(frame);
  void Function(Map<String, dynamic> frame)? sendSinkForTest;

  /// Test-only: drive one durable-shaped event through the normal ingest
  /// path (merge → sort → refold) without a socket — same entry the
  /// session_event/work_hello frames reach via [feedFrameForTest].
  @visibleForTesting
  void debugIngestEventForTest(Map<String, dynamic> ev) => _ingestEvent(ev);

  /// Test-only: live 回声队列的当前长度(跨会话残留与 durable 剪枝的断言点)。
  @visibleForTesting
  int debugPendingEchoCountForTest() => _pendingEchoes.length;

  /// Test-only: 注入带 rootOverride 目录的 WorkCache(生产走 attach 的
  /// serverKey 懒初始化;测试环境没有 path_provider 平台通道)。
  @visibleForTesting
  void debugUseCacheForTest(WorkCache cache) {
    _cache = cache;
    _cacheServerKey = 'test';
  }

  /// Test-only seam for [_messageParts]: the durable content-block parser is
  /// private, and its behaviour (which ref fields survive, how file blocks are
  /// split out) is exactly what the attachment cache depends on.
  (List<String>, List<WorkImage>, List<WorkFileAttachment>)
  debugParseMessagePartsForTest(dynamic msg) => _messageParts(msg);

  /// 存储管理:清空全部工作会话缓存(含其他电脑/旧 IP 遗留的目录)。
  /// 纯本地操作,不影响电脑端会话;下次进入会话按全量重新拉取。
  Future<void> purgeWorkCache() async {
    final cache = _cache;
    if (cache != null) {
      await cache.purgeAll();
    } else {
      await WorkCache.purgeDirectory();
    }
  }

  // ── lifecycle ─────────────────────────────────────────────────────────────

  /// (Re)bind to the active receiver. Safe to call repeatedly; no-ops when the
  /// beta switch is off or nothing is paired.
  void attach(LensStore store) {
    _store = store;
    if (!store.workBetaEnabled) {
      detach();
      return;
    }
    final s = store.server;
    if (s == null) return;
    if (_socket != null &&
        _host == s.host &&
        _port == s.port &&
        _scheme == s.scheme &&
        _p2pOnly == globalP2pOnly &&
        s.deviceId == _deviceId &&
        s.token == _token) {
      return;
    }
    detach();
    // 组折叠跨启动记忆：重新绑定时从 prefs 预载（幂等 no-op return 已在上
    // 方短路，不会重复读）。detach 不清 _groupExpand——这里是唯一的重载点。
    _groupExpand
      ..clear()
      ..addAll(_store?.workGroupExpand ?? {});
    _host = s.host;
    _port = s.port;
    _scheme = s.scheme;
    _p2pOnly = globalP2pOnly;
    _deviceId = s.deviceId;
    _token = s.token;
    // 需求6:serverKey 变化则切缓存目录并预热索引(fire-and-forget——未就绪
    // 时 subscribe 的 hydrate 直接跳过,退化全量直连,不阻塞 UI)。
    final cacheKey = WorkCache.serverKeyFor(
      host: s.host,
      port: s.port,
      deviceId: s.deviceId,
      scheme: s.scheme,
    );
    if (_cacheServerKey != cacheKey) {
      _cacheServerKey = cacheKey;
      final cache = _cache ??= WorkCache();
      unawaited(cache.init(cacheKey));
    }
    loadingSessions.value = sessions.value.isEmpty;
    sessionListError.value = null;
    _detached = false;
    _socket = WorkSocket(
      host: s.host,
      port: s.port,
      scheme: s.scheme,
      deviceId: s.deviceId,
      token: s.token,
      onFrame: _onFrame,
    )
      ..onDisconnected = _onLinkDown
      ..beforeReconnect = _beforeWorkReconnect;
    _socket!.hostRefused.addListener(_syncHostRefused);
    _socket!.relayBlocked.addListener(_syncRelayBlocked);
    _socket!.connect();
  }

  String _deviceId = '';
  String _token = '';
  bool _p2pOnly = true;

  void _discardPendingProcessGroup(String requestId, {String? reason}) {
    final sid = subscribedId.value;
    final pending = _pendingProcessGroups.remove(requestId);
    final turn = pending?.turn;
    if (pending != null && turn != null) {
      final turnKey = '$sid:t$turn';
      _processRequestByTurn.remove(turnKey);
      _clearLiveOwnerState(sid, requestId);
      if (reason != null) pending.endReason = reason;
      _turnExpand.remove('$sid:${pending.key}');
      return;
    }
    _clearLiveOwnerState(sid, requestId);
  }

  /// 丢弃一个 live owner 的全部段/块状态(键前缀 `<sid>:<owner>`)。
  /// 段键是 `<sid>:<owner>`,块键是 `<sid>:<owner>:<kind>:<step>`,step 键是
  /// `<sid>:<owner>:<step>` —— 三种都按同一前缀清,notifier 一并 dispose。
  void _clearLiveOwnerState(String? sid, String owner) {
    if (sid == null) return;
    final prefix = '$sid:$owner';
    _liveReasoningSegments.remove(prefix);
    _activeReasoningStep.remove(prefix);
    _processStepKeys.removeWhere((k) => k.startsWith('$prefix:'));
    _durableBlockSteps.removeWhere((k) => k.startsWith('$prefix:'));
    _disposeBlockTextWhere((k) => k.startsWith('$prefix:'));
  }

  /// Drops every queue/turn-busy runtime bit. Called on detach, leaveSession,
  /// cross-session subscribe and a fresh work_hello; the same-session re-entry
  /// path keeps the last snapshot and just refreshes it.
  void _resetQueueRuntime() {
    _hostQueue = const WorkQueueState();
    _queueRevision = 0;
    _queueConfirmedRids.clear();
    if (workQueue.value.items.isNotEmpty ||
        workQueue.value.paused ||
        workQueue.value.running ||
        workQueue.value.revision != 0) {
      workQueue.value = const WorkQueueState();
    }
    turnOpen.value = false;
    cancelPending.value = false;
  }

  void detach() {
    _sessionListTimer?.cancel();
    _snapshotStallTimer?.cancel();
    _snapshotStallTimer = null;
    _subscribeReqId = null;
    _snapshotStartAt = null;
    snapshotPhase.value = WorkSnapshotPhase.idle;
    snapshotProgress.value = const WorkSnapshotProgress();
    snapshotSlowHint.value = null;
    _streamFlushTimer?.cancel();
    _streamFlushTimer = null;
    // G1(B5-1·M1): 双缓冲随 detach 双清；streamingReasoning 与 streamingText
    // 同待遇（detach resets EVERY in-memory state——跨会话残留思维链同理）
    _streamBufText.clear();
    _streamBufReasoning.clear();
    _kickDebounce?.cancel();
    _kickDebounce = null;
    linkDown.value = false;
    hostRefused.value = false;
    relayBlocked.value = false;
    _autoSelectStatusTimer?.cancel();
    _autoSelectStatusTimer = null;
    autoSelectStatus.value = null;
    hostCapabilities.value = {};
    // 1.2.5: 内容搜索状态随链路一起退役(在飞/防抖中的请求全部作废)。
    _contentSearchDebounce?.cancel();
    _contentSearchTimeout?.cancel();
    _contentSearchGen++;
    _contentSearchReqId = null;
    _contentSearchAppending = false;
    contentSearch.value = const WorkContentSearchState();
    // 1.4.0: 搜索导航随链路一起退役
    _navSearchTimer?.cancel();
    _navSearchTimer = null;
    _navSearchGen++;
    _navSearchReqId = null;
    contentSearchNav.value = null;
    loadingSessions.value = false;
    sessionListError.value = null;
    loadingSnapshot.value = false;
    snapshotError.value = null;
    _socket?.hostRefused.removeListener(_syncHostRefused);
    _socket?.relayBlocked.removeListener(_syncRelayBlocked);
    _socket?.dispose();
    _socket = null;
    subscribedId.value = null;
    sessions.value = [];
    // broadcast 数据与 sessions 同待遇（contract A1）：清空后旧 host 的
    // 缺省恒空 = 分组退化为纯 cwd 桶。
    workspaces.value = [];
    items.value = [];
    streamingText.value = '';
    streamingReasoning.value = ''; // G1(B5-1·M1): 与 streamingText 同待遇双清
    processTail.value = ''; // 过程尾部预览同待遇全清
    _processTailTextStarted = false;
    agentRunning.value = false;
    // 1.3.8:离开链路 → 取消这些卡残留的系统提醒(收不到后续 resolved 了)
    for (final c in pendingRequests.value) {
      _emitInteractionSettled(c.id);
    }
    approvals.value = [];
    pendingRequests.value = [];
    archivedBanner.value = null;
    lastTurnEnd.value = null;
    hasMoreHistory = false;
    loadingOlder.value = false;
    catalog.value = null;
    currentModel.value = null;
    permissionState.value = null; // 需求2:权限快照随 detach 全清
    sessionStats.value = null; // 1.2.1:统计同属会话命名空间
    subagents.value = null; // 需求5:子代理同属会话命名空间
    sessionPreset.value = null; // 1.2.3:模式同属会话命名空间
    _presetHints.clear();
    _pendingTailSeq = null;
    _tailClearPending = false;
    _tailRequireTurnEnd = false;
    devices.value = [];
    _seenSeqs.clear();
    _pendingEvents.clear();
    _pendingEchoes.clear();
    _pendingRows.clear();
    _uncertainPromptSends.clear();
    _clientSends.clear();
    _clientCommandFolded.clear();
    _localSendSeq = 0;
    _lastCommandPlan = null;
    _lastCommandPlanReason = null;
    _sentImageBytes.clear();
    _snapshotChunksSeen.clear();
    _distrustRetried.clear();
    // 在途请求就地以 null 完成：detach 后 socket 已 dispose，ack 永远不会
    // 到达，future 完成 = 等价超时语义（调用方拿到 null）。同时 _request 的
    // Future.timeout 内部 Timer 会随 future 完成被取消——若只 clear map，
    // 这类 12 秒 FakeTimer 会一直挂着，在 testWidgets 的 !timersPending
    // 不变量处炸掉每个走 subscribe 的 widget 测试。
    for (final p in _pendingAcks.values) {
      if (!p.completer.isCompleted) p.completer.complete(null);
    }
    _pendingAcks.clear();
    _statusAcks.clear();
    _changesCache.clear();
    _changesInflight.clear();
    _commandsCache = null;
    _tailClearPending = false;
    // detach resets EVERY in-memory fold state: expand overrides (also
    // retires any pre-namespace bare keys) and the live-turn marker.
    _turnExpand.clear();
    _liveTurn.clear();
    _liveReasoningByTurn.clear(); // 需求3:归档思维链随 detach 全清
    _liveReasoningSegments.clear();
    _pendingProcessGroups.clear();
    _processRequestByTurn.clear();
    _activeReasoningStep.clear();
    // 需求 A4:块级状态随 detach 全清(notifier 必须 dispose——测试的
    // !timersPending / leak 检查也会抓未释放的 ChangeNotifier)。
    _processStepKeys.clear();
    _durableBlockSteps.clear();
    _disposeBlockTextWhere((_) => true);
    _streamTextToBlock = false;
    _streamTurn = null;
    _streamRequestId = null;
    _streamStep = null;
    _streamSessionId = null;
    _blockExpand.clear();
    // 需求 A4 问题 7:保留集随 detach 清空——detach resets EVERY in-memory
    // state,下一次 attach 后切回任何会话都从 durable 重建。
    _liveSessionOrder.clear();
    // 队列/回合忙态随 detach 全清(turnOpen/cancelPending 是 UI 信号,必须
    // 复位——否则测试泄漏 + 断链后按钮停在停止态)。
    _resetQueueRuntime();
    // 会话完成事件基线随 detach 清空:下一帧 session_list 视为首帧(不发)。
    _detached = true;
  }

  /// The beta switch flipped: on → bind (live, no restart), off → unbind.
  void onBetaSwitchChanged(LensStore store) {
    if (store.workBetaEnabled) {
      attach(store);
    } else {
      detach();
    }
  }

  /// Foreground kick: retry a dead link immediately (Android timers freeze in
  /// the background — the same treatment the camera socket gets).
  void kick() {
    if (!isEnabled) return;
    // 配置可能在后台被重新配对改掉（attach 平时只挂在页面回调上）：回前台时
    // 顺手对齐一次。attach 幂等，配置没变是 no-op。
    final st = _store;
    if (st != null) attach(st);
    final socket = _socket;
    if (socket != null && socket.isLinkStale) {
      unawaited(_reviveAndResubscribe());
      return;
    }
    _socket?.kick();
    final sid = subscribedId.value;
    if (sid != null && _socket?.isConnected == true) {
      // re-subscribe of a session we still hold rows for: carry sinceSeq so
      // the host can skip the already-folded prefix (contract 3)
      // 需求6:走 _sendSubscribe(更新订阅 reqId 簿记 + ack 对账),内存已有
      // 全量 → 增量语义不影响 markComplete 判定(_snapshotOwnsFull 不动)。
      _sendSubscribe(sid, since: _maxSeenSeq());
      // 需求4改动6:回前台顺手拉一次待办富化状态(新 reqId;旧 host 不回 ack
      // → 12 秒静默超时,unawaited 不阻塞 UI、不报错)
      unawaited(requestPendingInteractions());
    }
  }

  Future<void> _reviveAndResubscribe() async {
    final socket = _socket;
    if (socket == null) return;
    if (!await socket.revive()) return;
    final sid = subscribedId.value;
    if (sid == null) return;
    _sendSubscribe(sid, since: _maxSeenSeq());
    unawaited(requestPendingInteractions());
    _replayUncertainPromptSends();
  }

  /// Leave the session back to the list: clear the local subscription AND
  /// tell the host (empty sessionId normalizes to null host-side
  /// bridge.ts:1001, so no dedicated unsubscribe type is needed). Without the
  /// frame the host keeps routing the old session's frames to us and reads us
  /// as "watching it" forever — the devices sheet's three tiers would be
  /// wrong for the most common gesture there is (lane-08 §7 / recheck-2).
  /// Safe with no socket: _send is a no-op then (detach never routes here).
  ///
  /// 需求 A4 问题 7:进行中的回合**必须跨退订存活**——用户退出去看一眼列表
  /// 再进来是最高频手势,清掉 live 状态会让重进后的回合只剩一个「执行中…」
  /// 空壳(过程块全丢、折叠按钮消失、正在流的内容打不开)。因此这里只清
  /// 「与具体订阅视图绑定」的东西(items / 流缓冲 / 主输出气泡),**保留**:
  /// · [_liveTurn] —— 重进后合成组的 turn 标记;
  /// · [_liveReasoningSegments] / [_pendingProcessGroups] /
  ///   [_processRequestByTurn] / [_activeReasoningStep] —— live 段与 owner
  ///   映射,重进后 durable 组据此挂回 liveKey(否则块键与段键口径不一致);
  /// · [_liveBlockText] / [_processStepKeys] / [_durableBlockSteps] ——
  ///   块级 notifier 与 step 标记,已流出的正文/思考链不丢;
  /// · [_blockExpand] / [_turnExpand] —— 用户的展开态不因退出而复位。
  /// 这些键全部带 `<sessionId>:` 前缀,真正的清理发生在下一次 subscribe
  /// ([_clearProcessStateForSession] 按会话过滤)与 detach(全清)。
  void leaveSession() {
    exitSearchNav();
    final sid = subscribedId.value;
    subscribedId.value = null;
    sessionPreset.value = null;
    _pendingTailSeq = null;
    _tailClearPending = false;
    _tailRequireTurnEnd = false;
    _streamFlushTimer?.cancel();
    _streamFlushTimer = null;
    _streamBufText.clear();
    _streamBufReasoning.clear();
    streamingText.value = '';
    streamingReasoning.value = '';
    processTail.value = '';
    _processTailTextStarted = false;
    agentRunning.value = false;
    items.value = [];
    // 离开会话 = 放弃该会话的队列视图(重进时等 host 的 queue_state 重建)。
    _resetQueueRuntime();
    // 需求 A4 问题 7:live 回合标记 / 段 / 块状态按会话保留(见方法注释)。
    // 退订后 host 不再推帧,但下一次 subscribe 立刻重建,owner 与 step 口径
    // 必须与退出前完全一致——否则块键对不上,内容进不了正确的段。
    if (sid != null) {
      // 流式增量若正好卡在退订瞬间,先落进块 notifier / live 段再走,否则
      // 这几十毫秒的正文永远丢失(重进后只剩 durable 内容)。
      _flushStreamBuffer();
    }
    _send({'type': 'session_subscribe', 'reqId': _newReqId(), 'sessionId': ''});
  }

  // ── wire ──────────────────────────────────────────────────────────────────

  String _newReqId() {
    // reap finished AND timed-out requests: the completer never completes on
    // timeout, so isCompleted alone leaked one map entry per lost ack
    final now = DateTime.now();
    _pendingAcks.removeWhere(
      (_, p) => p.completer.isCompleted || now.isAfter(p.deadline),
    );
    // status acks ride the same lifecycle: a reqId with no live request is dead
    _statusAcks.removeWhere((r) => !_pendingAcks.containsKey(r));
    return const Uuid().v4();
  }

  void _send(Map<String, dynamic> frame) {
    final sink = sendSinkForTest;
    if (sink != null) {
      sink(frame);
      return;
    }
    _socket?.send(frame);
  }

  Future<Map<String, dynamic>?> _request(
    Map<String, dynamic> frame, {
    Duration timeout = const Duration(seconds: 12),
    bool statusFrame = false,
  }) {
    final reqId = frame['reqId'] as String? ?? _newReqId();
    frame['reqId'] = reqId;
    if (statusFrame) _statusAcks.add(reqId);
    final c = Completer<Map<String, dynamic>?>();
    _pendingAcks[reqId] = _PendingAck(c, DateTime.now().add(timeout));
    _send(frame);
    return c.future.timeout(timeout, onTimeout: () => null);
  }

  void _onFrame(Map<String, dynamic> frame) {
    switch (frame['type'] as String?) {
      case 'work_hello':
        // fresh link: refresh the world, then re-subscribe if we had a session.
        // Missing capabilities means a legacy host, even if its version string
        // looks current. Read only boolean flags; malformed values stay false.
        linkDown.value = false;
        final rawCapabilities = frame['capabilities'];
        hostCapabilities.value = rawCapabilities is Map
            ? <String, bool>{
                for (final entry in rawCapabilities.entries)
                  if (entry.value is bool) entry.key.toString(): entry.value as bool,
              }
            : <String, bool>{};
        // Cards we held may have been settled while the link was down (the
        // resolved broadcast missed us) — drop them BEFORE the re-subscribe;
        // the host's subscribe-replay rebuilds still-live ones (id-idempotent).
        pendingRequests.value = [];
        approvals.value = [];
        // 队列/回合忙态随新链路作废:host 会在 re-subscribe 后重新推
        // queue_state / session_state,旧快照不权威。
        _resetQueueRuntime();
        _request({'type': 'session_list_req'});
        final sid = subscribedId.value;
        if (sid != null) {
          // reconnect, not a fresh entry: items/_seenSeqs survived, so ask the
          // host to skip the already-folded prefix (contract 3 sinceSeq)
          // 需求6:走 _sendSubscribe(订阅 reqId 簿记随重连刷新,后续快照帧
          // 才能通过对账)
          _sendSubscribe(sid, since: _maxSeenSeq());
        }
        _replayUncertainPromptSends();
        break;
      case 'session_list':
        _sessionListTimer?.cancel();
        loadingSessions.value = false;
        sessionListError.value = null;
        // 需求 A6:完成事件是「上一帧 running → 本帧 running」的边沿,基线
        // 必须在 ingest 之前抓(ingest 会整体替换 sessions.value)。
        final prevSessions = sessions.value;
        _ingestSessionList(frame['sessions'] as List<dynamic>? ?? []);
        // contract A1: optional registry rows; old hosts omit the field —
        // null 缺省 = 置空列表（旧 host 退化，不区分'不支持'与'为空'）
        _ingestWorkspaces(frame['workspaces'] as List<dynamic>?);
        // 在 _ingestWorkspaces 之后发:通知文案的工作区名与本帧 registry 一致。
        _emitSessionDone(prevSessions);
        // 需求6 GC:归档集合命中即删缓存;「明确不在列表也不在归档集合」
        // 连续 2 次确认后删(旧 host 无归档集合字段 → null,只按列表对账)
        final archivedIds = (frame['archivedSessionIds'] as List<dynamic>?)
            ?.map((e) => e.toString())
            .toSet();
        _gcCacheOnSessionList({
          for (final r in sessions.value) r.sessionId,
        }, archivedIds);
        break;
      case 'session_search_result':
        // 1.2.5: dialogue-content search answer (matched by reqId inside).
        _ingestSessionSearchResult(frame);
        break;
      case 'session_snapshot_begin':
        // 需求6:新 host 在推快照分片前先发 begin(host 正在读会话文件)——
        // UI 切「电脑端正在读取会话」文案;旧 host 无此帧,天然不触发。
        final bsid = frame['sessionId'] as String?;
        final breq = frame['reqId']?.toString();
        if (bsid == subscribedId.value &&
            (breq == null || breq == _subscribeReqId)) {
          _snapshotStartAt ??= DateTime.now();
          _armSnapshotStallWatch();
          snapshotPhase.value = WorkSnapshotPhase.readingHost;
          final t = (frame['eventTotal'] as num?)?.toInt();
          snapshotProgress.value = WorkSnapshotProgress(
            receivedEvents: snapshotProgress.value.receivedEvents,
            totalEvents: t ?? snapshotProgress.value.totalEvents,
          );
        }
        break;
      case 'session_snapshot':
        _ingestSnapshot(frame);
        break;
      case 'session_event':
        final ev = frame['event'] as Map<String, dynamic>?;
        final sid = frame['sessionId'] as String?;
        if (ev != null && sid == subscribedId.value) _ingestEvent(ev);
        break;
      case 'stream_frame':
        if (frame['sessionId'] == subscribedId.value) {
          _ingestStreamFrame(frame['frame'] as Map<String, dynamic>?);
        }
        break;
      case 'session_state':
        if (frame['sessionId'] != subscribedId.value) break;
        final running = frame['running'] == true;
        agentRunning.value = running;
        final status = frame['status'] as String?;
        if (!running && status != null && status.isNotEmpty) {
          lastTurnEnd.value = status;
        }
        // 1.2.3: a run ending is also a tail handoff — clear the live buffer
        // only after the durable answer is confirmed folded (see _refreshTail).
        // Without this a lost stream `end` left the truncated live line stuck
        // at the bottom forever.
        if (!running) {
          _clearProcessTail();
          _refreshTail(clearStreaming: true, requireTurnEnd: true);
        }
        break;
      case 'subagents':
        // 需求5:host 的子代理列表广播(权威运行态)。只收本会话——其它会话
        // 的列表绝不能覆盖当前卡片的命名空间。
        if (frame['sessionId'] != subscribedId.value) break;
        final parsed = _parseSubagents(frame['subagents']);
        if (parsed != null) subagents.value = parsed;
        break;
      case 'session_tail_done':
        // 1.2.3 late handoff (new host): turn/end is durable now. NOT folded
        // into _seenSeqs — only a trigger for the verified tail refresh.
        if (frame['sessionId'] != subscribedId.value) break;
        _clearProcessTail();
        _refreshTail(
          clearStreaming: true,
          requireTurnEnd: true,
          expectSeq: frame['endSeq'] is num
              ? (frame['endSeq'] as num).toInt()
              : null,
        );
        break;
      case 'session_preset':
        // 1.2.3: the subscribed session's Agent preset (settings-sheet title).
        if (frame['sessionId'] != subscribedId.value) break;
        final preset = frame['preset']?.toString() ?? '';
        if (preset.isNotEmpty) {
          sessionPreset.value = preset;
          _presetHints[frame['sessionId']!.toString()] = preset;
        }
        break;
      case 'approval_state':
        if (frame['sessionId'] != subscribedId.value) break;
        // 需求4:富化字段(kind/displayReason/questionCount/answerable/
        // expiresAt)全部缺省容错 —— 旧 host 不带新字段时 answerable 保持
        // null(UI 显示「正在同步待办详情…」而非误判只读)。informationalPending
        // 随 approvals 写入经 _rederiveInformational 自动重算。
        final approvalRows = ((frame['pending'] as List<dynamic>? ?? []))
            .whereType<Map<String, dynamic>>()
            .map(
              (p) => WorkApproval(
                id: p['id']?.toString() ?? '',
                toolName: p['toolName']?.toString(),
                reason: p['reason']?.toString(),
                kind: p['kind']?.toString(),
                displayReason: p['displayReason']?.toString(),
                questionCount: p['questionCount'] is num
                    ? (p['questionCount'] as num).toInt()
                    : null,
                answerable: p['answerable'] is bool
                    ? p['answerable'] as bool
                    : null,
                // 1.3.8:5 分钟窗已过但宽限期内仍可答 —— App 显示超时提示
                timedOut: p['timedOut'] == true,
                expiresAt: p['expiresAt'] is num
                    ? (p['expiresAt'] as num).toInt()
                    : null,
              ),
            )
            .toList();
        approvals.value = approvalRows;
        // 1.3.8:把 timedOut 同步到已经渲染的真卡上(5 分钟到点时 host 只推
        // approval_state,不会再发新的 approval_request)。
        final timedOutIds = {
          for (final a in approvalRows)
            if (a.answerable != false && a.timedOut) a.id,
        };
        var timedOutChanged = false;
        for (final c in pendingRequests.value) {
          final t = timedOutIds.contains(c.id);
          if (c.timedOut != t) {
            c.timedOut = t;
            timedOutChanged = true;
          }
        }
        if (timedOutChanged) pendingRequests.value = [...pendingRequests.value];
        // contract 4 reconciliation: when the frame carries the host's live
        // interaction ids, drop our settled cards the resolved broadcast
        // failed to reach us for. Old hosts omit the field — leave the cards.
        if (frame['interactionIds'] is List) {
          final live = (frame['interactionIds'] as List)
              .map((e) => e.toString())
              .toSet();
          final before = pendingRequests.value;
          final after = before.where((c) => live.contains(c.id)).toList();
          if (after.length != before.length) {
            pendingRequests.value = after;
            // 1.3.8:被对账移出的卡也通知通知层取消系统提醒
            for (final c in before) {
              if (!live.contains(c.id)) _emitInteractionSettled(c.id);
            }
          }
        }
        break;
      case 'approval_request':
        if (frame['sessionId'] != subscribedId.value) break;
        _ingestInteractionRequest(frame);
        break;
      case 'approval_resolved':
        if (frame['sessionId'] != subscribedId.value) break;
        _ingestInteractionResolved(frame['id']?.toString() ?? '');
        break;
      case 'interaction_alert':
        // 1.3.8:轻量全局提醒 —— host 发给「未订阅该会话」的连接(含会话
        // 列表页/别的会话),不按 subscribedId 过滤;只触发系统通知,不建卡。
        final alertSid = frame['sessionId']?.toString() ?? '';
        final alertId = frame['id']?.toString() ?? '';
        if (alertSid.isEmpty || alertId.isEmpty) break;
        _emitInteractionAlert(
          sessionId: alertSid,
          cardId: alertId,
          kind: frame['kind']?.toString() == 'question' ? 'question' : 'approval',
          toolName: frame['toolName']?.toString(),
          questionCount: frame['questionCount'] is num
              ? (frame['questionCount'] as num).toInt()
              : null,
        );
        break;
      case 'interaction_alert_resolved':
        // 1.3.8:全局结算(含未订阅会话的卡)——取消对应系统提醒
        _emitInteractionSettled(frame['id']?.toString() ?? '');
        break;
      case 'session_archived':
        if (frame['sessionId'] != subscribedId.value) break;
        archivedBanner.value = '该会话已在电脑端归档，无法继续对话';
        // 需求6 GC:会话已归档 → 本地缓存一并删除
        unawaited(_cache?.delete(frame['sessionId']?.toString() ?? ''));
        break;
      case 'session_unarchived':
        // contract 2: the archive was lifted while we sat in the session —
        // clear the banner (it only ever covered THIS session's view)
        if (frame['sessionId'] != subscribedId.value) break;
        archivedBanner.value = null;
        break;
      case 'work_devices':
        // presence broadcast (lane-08 §3.1): no subscription routing, every
        // connection gets it; tiering happens per-viewer in deviceTier()
        devices.value = ((frame['devices'] as List<dynamic>? ?? []))
            .whereType<Map<String, dynamic>>()
            .map(
              (d) => WorkDeviceRow(
                deviceId: d['deviceId']?.toString() ?? '',
                // lane-08 names the field `name`; the shared contract wrote
                // `deviceName` — accept either so both host spellings feed
                // the UI until they converge
                name: (d['name'] ?? d['deviceName'])?.toString() ?? '未知设备',
                sessionId: d['sessionId']?.toString(),
                cwd: d['cwd']?.toString(),
                online: d['online'] == true,
              ),
            )
            .toList();
        break;
      case 'work_ack':
        _ingestAck(frame);
        break;
      case 'queue_state':
        // 1.2.6: host-side pending queue snapshot (also pushed after every
        // queue mutation, on subscribe and on multi-device changes).
        _ingestQueueState(frame);
        break;
      case 'model_changed':
        // another client (phone or the desktop itself) switched this session's
        // model — mirror it; our own switch also round-trips through here and
        // converges on the same authoritative value
        if (frame['sessionId'] == subscribedId.value) {
          currentModel.value = {
            'provider': frame['provider']?.toString() ?? '',
            'model': frame['model']?.toString() ?? '',
            if (frame['reasoningEffort'] != null)
              'reasoningEffort': frame['reasoningEffort'].toString(),
          };
        }
        break;
      case 'permission_changed':
        // 需求2:权限档位广播(电脑端切换、手机自己切换的回环、宿主内部变更)。
        // 只有 sessionId 匹配的才并进快照——错误会话不串台(同 model_changed 的
        // 订阅路由规则);permissionState 为 null(尚未 loadPermission/旧 host)
        // 时忽略,下一次 loadPermission 会带回权威值。
        if (frame['sessionId'] == subscribedId.value) {
          final cur = permissionState.value;
          final p = frame['permission']?.toString() ?? '';
          if (cur != null && p.isNotEmpty) {
            permissionState.value = cur.copyWith(current: p);
          }
        }
        break;
      case 'commands_changed':
        _commandsCache = null;
        break;
      default:
        break;
    }
  }

  void _ingestAck(Map<String, dynamic> frame) {
    final reqId = frame['reqId'] as String?;
    final ok = frame['ok'] == true;
    // a non-map data payload must not throw the cast here (it would surface
    // as a zone error and skip the pending-row bookkeeping below) — treat it
    // as absent
    final rawData = frame['data'];
    final data = rawData is Map<String, dynamic> ? rawData : null;
    final reason = frame['reason'] as String?;
    if (reqId == null) return;
    final pending = _pendingAcks.remove(reqId);
    final c = pending?.completer;
    if (c != null && !c.isCompleted) {
      if (_statusAcks.remove(reqId)) {
        // full-frame shape: data merged flat + ok/reason on top — callers
        // doing statusFrame:true check res['ok'] / res['reason'] directly
        c.complete(<String, dynamic>{
          ...?data,
          'ok': ok,
          if (reason != null) 'reason': reason,
        });
      } else {
        c.complete(ok ? (data ?? {}) : null);
      }
    }
    // optimistic row bookkeeping rides the send ack: the host echoes the
    // IDEMPOTENT requestId inside data — the transport reqId above is a fresh
    // UUID per request and can never match _pendingRows' keys (keyed by
    // requestId). Matching by reqId here meant this whole block never ran:
    // command rows never settled off the ack and later duplicated the
    // journal's command/run row after a snapshot rebuild.
    // Split-send hint: the host may answer a combined "/cmd body" send with a
    // commandPlan instead of executing it. Keep it read-only for the composer
    // (send() cleared it before this request went out).
    final plan = data?['commandPlan'];
    if (plan is Map) {
      _lastCommandPlan = {
        for (final e in plan.entries) e.key.toString(): e.value,
      };
      final planReason = _lastCommandPlan!['reason']?.toString();
      _lastCommandPlanReason = planReason != null && planReason.isNotEmpty
          ? planReason
          : null;
    }
    final flatPlanReason = data?['commandPlanReason']?.toString();
    if (flatPlanReason != null && flatPlanReason.isNotEmpty) {
      _lastCommandPlanReason = flatPlanReason;
    }
    final rid = data?['requestId']?.toString() ?? '';
    final row = rid.isNotEmpty ? _pendingRows[rid] : null;
    if (row != null) {
      if (ok) {
        _uncertainPromptSends.remove(rid);
        row.sendState = 'sent';
        // A slash command's ack IS its terminal state: the host executed it
        // synchronously and no durable user-message echo will follow.
        final cmd = data?['command'];
        if (row.kind == 'command' && cmd is Map<String, dynamic>) {
          // Empty commandId must collapse to null, not "": every pairing
          // check below keys off non-empty ids, and a literal "" made the
          // pending twin look unsettled forever (duplicate journal row).
          final cid = cmd['commandId']?.toString() ?? '';
          row.commandId = cid.isEmpty ? null : cid;
          row.commandKind = cmd['kind']?.toString();
          row.commandText = cmd['text']?.toString();
          row.sendState = 'delivered';
        }
      } else {
        row.sendState = 'failed';
        if (row.kind == 'command' && reason != null && reason.isNotEmpty) {
          row.commandText = reason;
        }
      }
      // 行状态在原对象上就地改了，但 items 可能还从未折过这行（send 的乐观
      // 插入现已走 _refold）——用 _refold 而非 _publishItems，保持列表内容与
      // _pendingRows 折叠态一致（就地改的对象引用在 refold 重建后仍被复用）。
      _refold();
      if (_clientSends[rid]?.placement == 'queued') _publishQueue();
    }
  }

  // ── pending queue (host-side) ─────────────────────────────────────────────

  /// `queue_state` ingest: replace the host snapshot (revision-guarded), fill
  /// image thumbnails from the bytes this phone just sent, retire confirmed
  /// local rows, and publish the merged queue view.
  void _ingestQueueState(Map<String, dynamic> frame) {
    if (frame['sessionId']?.toString() != subscribedId.value) return;
    final rev = (frame['revision'] as num?)?.toInt() ?? 0;
    if (rev < _queueRevision) return; // stale frame: never roll back
    _queueRevision = rev;
    final items = <WorkQueueItem>[];
    for (final raw in (frame['items'] as List<dynamic>? ?? const [])) {
      if (raw is! Map) continue;
      final id = raw['id']?.toString() ?? '';
      if (id.isEmpty) continue;
      final rid = _nonEmptyId(raw['requestId']);
      final text = raw['text']?.toString() ?? '';
      final rawPreview = raw['preview']?.toString() ?? '';
      // Local bytes we sent for this requestId: the host queue item carries
      // durable refs only, but the thumbnail should render instantly.
      final sent = rid != null ? _sentImageBytes[rid] : null;
      final images = <WorkImage>[];
      final rawImages = raw['images'];
      if (rawImages is List) {
        for (var i = 0; i < rawImages.length; i++) {
          final im = rawImages[i];
          if (im is! Map) continue;
          final aid = _nonEmptyId(im['attachmentId']);
          if (aid == null) continue;
          final bytes = (sent != null && i < sent.length) ? sent[i].bytes : null;
          images.add(
            WorkImage(
              name: im['name']?.toString() ?? '图片',
              bytes: bytes,
              attachmentId: aid,
              mediaType: im['mediaType']?.toString(),
              size: (im['bytes'] as num?)?.toInt(),
              width: (im['width'] as num?)?.toInt(),
              height: (im['height'] as num?)?.toInt(),
            ),
          );
        }
      }
      final files = <WorkFileAttachment>[];
      final rawFiles = raw['files'];
      if (rawFiles is List) {
        for (final f in rawFiles) {
          if (f is! Map) continue;
          final name = f['name']?.toString() ?? '';
          if (name.isEmpty) continue;
          files.add(
            WorkFileAttachment(
              name: name,
              attachmentId: _nonEmptyId(f['attachmentId']),
              size: (f['bytes'] as num?)?.toInt() ?? 0,
            ),
          );
        }
      }
      items.add(
        WorkQueueItem(
          id: id,
          placement: raw['placement']?.toString() == 'steering'
              ? 'steering'
              : 'queued',
          text: text,
          preview: rawPreview.isNotEmpty ? rawPreview : _queuePreview(text),
          images: images,
          files: files,
          requestId: rid,
          editable: raw['editable'] is bool
              ? raw['editable'] as bool
              : true,
        ),
      );
    }
    _hostQueue = WorkQueueState(
      items: items,
      paused: frame['paused'] == true,
      running: frame['running'] == true,
      revision: rev,
    );
    final hostRids = {
      for (final i in items)
        if (i.requestId != null) i.requestId!,
    };
    // A queued local row the host has confirmed is now owned by the queue
    // item — retire it so the timeline never shows a queue as "already sent".
    var removed = false;
    _pendingRows.removeWhere((rid, row) {
      if (_clientSends[rid]?.placement != 'queued') return false;
      if (!hostRids.contains(rid)) return false;
      _queueConfirmedRids.add(rid);
      removed = true;
      return true;
    });
    // Release pinned bytes once a confirmed item leaves the queue (claimed by
    // the model) — the durable echo restores thumbnails from the cache.
    _sentImageBytes.removeWhere((rid, _) {
      if (_pendingRows.containsKey(rid)) return false;
      if (hostRids.contains(rid)) return false;
      return _queueConfirmedRids.remove(rid);
    });
    if (removed) _refold();
    _publishQueue();
  }

  /// Publishes host items + local optimistic queued rows (de-duplicated by
  /// requestId). Transcript/steering local rows are never listed.
  void _publishQueue() {
    final hostItems = _hostQueue.items;
    final hostRids = {
      for (final i in hostItems)
        if (i.requestId != null) i.requestId!,
    };
    final locals = <WorkQueueItem>[];
    final currentSid = subscribedId.value;
    for (final entry in _pendingRows.entries) {
      final row = entry.value;
      // rows of another (or no) session must never resurrect this view
      if (row.sessionKey != null && row.sessionKey != currentSid) continue;
      if (_clientSends[entry.key]?.placement != 'queued') continue;
      if (row.sendState == 'failed') continue;
      if (hostRids.contains(entry.key)) continue;
      locals.add(
        WorkQueueItem(
          id: 'local-${entry.key}',
          placement: 'queued',
          text: row.text,
          preview: _queuePreview(row.text),
          images: row.images,
          files: row.files,
          requestId: entry.key,
          localPending: true,
          editable: false,
        ),
      );
    }
    final next = WorkQueueState(
      items: [...hostItems, ...locals],
      paused: _hostQueue.paused,
      running: _hostQueue.running,
      revision: _hostQueue.revision,
    );
    if (_sameQueueState(workQueue.value, next)) return;
    workQueue.value = next;
  }

  /// Cheap structural equality: avoids rebuilding the dock on every refold.
  bool _sameQueueState(WorkQueueState a, WorkQueueState b) {
    if (a.paused != b.paused ||
        a.running != b.running ||
        a.revision != b.revision ||
        a.items.length != b.items.length) {
      return false;
    }
    for (var i = 0; i < a.items.length; i++) {
      final x = a.items[i];
      final y = b.items[i];
      if (x.id != y.id ||
          x.localPending != y.localPending ||
          x.text != y.text ||
          x.images.length != y.images.length ||
          x.files.length != y.files.length) {
        return false;
      }
    }
    return true;
  }

  /// Single-line summary used by the dock and queue rows.
  static String _queuePreview(String text) {
    final flat = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (flat.length <= 60) return flat;
    return '${flat.substring(0, 59)}…';
  }

  /// Auto-refresh gate: only when the host advertises the queue protocol and
  /// the link is live (avoids a dangling 15s ack timeout on legacy hosts and
  /// in widget-test harnesses).
  Future<void> _queueRefreshIfSupported() async {
    if (!hostSupportsQueue) return;
    if (!(_socket?.isConnected ?? false)) return;
    await queueRefresh();
  }

  // ── session list ──────────────────────────────────────────────────────────

  void _ingestSessionList(List<dynamic> rows) {
    final sid = subscribedId.value;
    final wasListed =
        sid != null && sessions.value.any((r) => r.sessionId == sid);
    sessions.value =
        rows
            .whereType<Map<String, dynamic>>()
            .map(
              (r) => WorkSessionRow(
                sessionId: r['sessionId']?.toString() ?? '',
                title: r['title']?.toString(),
                updatedAt: (r['updatedAt'] as num?)?.toInt() ?? 0,
                running: r['running'] == true,
                blank: r['blank'] == true,
                cwd: r['cwd']?.toString(),
                workspaceId: r['workspaceId']?.toString(),
                preset: r['preset']?.toString(),
              ),
            )
            .where((r) => r.sessionId.isNotEmpty)
            .toList()
          ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    // 1.2.3: list-carried preset is a hint only (dsh omits it from summary
    // projections) — record it when present; the subscribe push is the truth.
    for (final r in sessions.value) {
      final p = r.preset;
      if (p != null && p.isNotEmpty) _presetHints[r.sessionId] = p;
    }
    // Desktop archives emit no session_archived frame (lane-02 gap D): the
    // session we are viewing vanishing from the list it was in a moment ago
    // is the only signal the phone gets. Raise the same banner the archived
    // frame would; unarchiving clears it via session_unarchived (contract 2).
    // An empty list (host hiccup) is never treated as "archived everything".
    if (wasListed &&
        rows.isNotEmpty &&
        !sessions.value.any((r) => r.sessionId == sid)) {
      archivedBanner.value = '该会话已在电脑端归档，无法继续对话';
    }
  }

  /// Workspace-registry rows off `session_list.workspaces` (contract A1).
  /// 手写解析照 _ingestSessionList 风格：`whereType<Map<String, dynamic>>` +
  /// toString 兜底 + workspaceId/path 非 empty 过滤；null/缺键 = 置空列表
  /// （旧 host 退化为纯 cwd 分组，与空 registry 不可区分——按拍板执行）。
  void _ingestWorkspaces(List<dynamic>? rows) {
    workspaces.value = (rows ?? const <dynamic>[])
        .whereType<Map<String, dynamic>>()
        .map(
          (r) => WorkWorkspaceRow(
            workspaceId: r['workspaceId']?.toString() ?? '',
            path: r['path']?.toString() ?? '',
            title: r['title']?.toString(),
          ),
        )
        .where((r) => r.workspaceId.isNotEmpty && r.path.isNotEmpty)
        .toList();
  }

  /// 需求 A6:会话完成事件(契约 #3)。同一 sessionId 的 running 在连续两次
  /// session_list 之间由 true→false 才发一次:
  /// · 首帧没有基线(prev 里查不到该 id)→ 不发;
  /// · 重复 false(prev 也是 false)→ 不发;
  /// · detach 之后不发(迟到帧不该在断开后弹通知)。
  void _emitSessionDone(List<WorkSessionRow> prev) {
    if (_detached || _sessionDone.isClosed) return;
    final wasRunning = <String, bool>{
      for (final r in prev) r.sessionId: r.running,
    };
    for (final row in sessions.value) {
      if (wasRunning[row.sessionId] != true || row.running) continue;
      _sessionDone.add(
        WorkSessionDoneEvent(
          sessionId: row.sessionId,
          sessionTitle: row.title,
          workspaceTitle: _workspaceTitleFor(row),
          cwd: row.cwd,
          at: DateTime.now(),
        ),
      );
    }
  }

  /// 通知文案的工作区名:registry title → cwd basename → 「未分组」。
  String _workspaceTitleFor(WorkSessionRow row) {
    final wid = row.workspaceId;
    if (wid != null && wid.isNotEmpty) {
      for (final ws in workspaces.value) {
        if (ws.workspaceId != wid) continue;
        final t = ws.title?.trim() ?? '';
        if (t.isNotEmpty) return t;
        final base = cwdBaseName(ws.path);
        if (base != null && base.isNotEmpty) return base;
      }
    }
    final cwd = row.cwd;
    if (cwd != null && cwd.isNotEmpty) {
      final key = normPath(cwd);
      for (final ws in workspaces.value) {
        if (normPath(ws.path) != key) continue;
        final t = ws.title?.trim() ?? '';
        if (t.isNotEmpty) return t;
      }
      final base = cwdBaseName(cwd);
      if (base != null && base.isNotEmpty) return base;
    }
    return '未分组';
  }

  Future<void> refreshSessions() async {
    loadingSessions.value = true;
    sessionListError.value = null;
    _sessionListTimer?.cancel();
    _sessionListTimer = Timer(const Duration(seconds: 12), () {
      if (loadingSessions.value && sessions.value.isEmpty) {
        loadingSessions.value = false;
        sessionListError.value = '获取会话列表超时，请检查电脑端连接';
      }
    });
    final res = await _request({'type': 'session_list_req'});
    _sessionListTimer?.cancel();
    if (res == null && sessions.value.isEmpty) {
      loadingSessions.value = false;
      sessionListError.value = '获取会话列表失败，请检查连接';
    }
  }

  /// 1.2.5 / 1.3.8: dialogue-content search entry (the session-list search box
  /// calls this on every change). Responsibilities kept HERE, not in the widget:
  /// - empty query or a legacy host → clear state immediately (local title/cwd
  ///   filtering is the UI's own job; no request, no error). Single-character
  ///   queries ARE sent: dsh 0.4.0's FTS index matches CJK single chars and
  ///   word fragments;
  /// - 400ms debounce + generation counter: a newer keystroke invalidates the
  ///   in-flight query (its late result must never overwrite the newer one);
  /// - the result frame is matched by reqId in [_onFrame]; a 12s watchdog
  ///   covers a dead link without a real ack (host answers with a result
  ///   frame, never work_ack).
  void searchContent(String raw) {
    final q = raw.trim();
    _contentSearchDebounce?.cancel();
    _contentSearchTimeout?.cancel();
    final gen = ++_contentSearchGen;
    _contentSearchAppending = false;
    if (q.isEmpty || !hostSupportsSessionSearch) {
      // 空词/旧 host:整块内容搜索区不渲染(静默降级)——本地标题/目录过滤
      // 仍由列表自己的 _query 完成。这里不能留下 query(否则 UI 会显示
      // 「没有匹配的对话内容」,把「不支持」误报成「没命中」)。
      contentSearch.value = const WorkContentSearchState();
      return;
    }
    contentSearch.value = WorkContentSearchState(query: q, searching: true);
    _contentSearchDebounce = Timer(const Duration(milliseconds: 400), () {
      if (gen != _contentSearchGen) return;
      final reqId = _newReqId();
      _contentSearchReqId = reqId;
      _send({'type': 'session_search', 'reqId': reqId, 'query': q});
      _contentSearchTimeout = Timer(const Duration(seconds: 12), () {
        if (gen != _contentSearchGen) return;
        contentSearch.value = WorkContentSearchState(
          query: q,
          error: '搜索超时，请检查电脑端连接',
        );
      });
    });
  }

  /// 1.3.8: "加载更多" — request dsh 0.4.0's larger bounded window
  /// (`expanded: true`) while skipping already-delivered session ids (`seen`).
  /// Existing rows stay visible while the page is in flight; the response
  /// merges into [contentSearch]. No-op unless a first page with hasMore is
  /// on screen (old hosts never offer this action: they don't echo expanded).
  void loadMoreContentSearch() {
    final st = contentSearch.value;
    if (!st.canLoadMore || !hostSupportsSessionSearch) return;
    _contentSearchDebounce?.cancel();
    _contentSearchTimeout?.cancel();
    final gen = ++_contentSearchGen;
    final reqId = _newReqId();
    _contentSearchReqId = reqId;
    _contentSearchAppending = true;
    contentSearch.value = WorkContentSearchState(
      query: st.query,
      items: st.items,
      hasMore: st.hasMore,
      expanded: st.expanded,
      available: st.available,
      complete: st.complete,
      indexState: st.indexState,
      loadingMore: true,
    );
    _send({
      'type': 'session_search',
      'reqId': reqId,
      'query': st.query,
      'expanded': true,
      'seen': [for (final it in st.items) it.sessionId],
      'continuation': true,
    });
    _contentSearchTimeout = Timer(const Duration(seconds: 12), () {
      if (gen != _contentSearchGen) return;
      _contentSearchAppending = false;
      contentSearch.value = WorkContentSearchState(
        query: st.query,
        items: st.items,
        hasMore: st.hasMore,
        expanded: st.expanded,
        available: st.available,
        complete: st.complete,
        indexState: st.indexState,
        error: '搜索超时，请检查电脑端连接',
      );
    });
  }

  /// Clear the content-search state (empty box / leaving the list). Cancels
  /// the debounce and the watchdog; any late result frame is dropped by the
  /// reqId/gen checks.
  void clearContentSearch() {
    _contentSearchDebounce?.cancel();
    _contentSearchTimeout?.cancel();
    _contentSearchGen++;
    _contentSearchReqId = null;
    _contentSearchAppending = false;
    contentSearch.value = const WorkContentSearchState();
  }

  /// 1.4.0: open a content-search hit in the conversation. Enters the session
  /// (cold-safe [subscribe]), requests a within-session search carrying the
  /// exact event seq (dsh `ctx.sessionSearch.searchSession`), and drives
  /// [contentSearchNav]. Legacy hosts (no `sessionSearchWithin`), or a
  /// within-search error/unavailable, fall back to scanning the locally loaded
  /// durable events.
  void openContentHit({required WorkContentHit hit, required String query}) {
    final sid = hit.sessionId;
    final q = query.trim();
    _navSearchTimer?.cancel();
    _navSearchTimer = null;
    final gen = ++_navSearchGen;
    _navSearchReqId = null;
    final canWithin = hostSupportsSessionSearchWithin && q.isNotEmpty;
    contentSearchNav.value = WorkSessionSearchNavState(
      sessionId: sid,
      query: q,
      initialField: hit.field,
      initialSnippet: hit.snippet,
      initialSeq: hit.seq,
      loading: true,
      localFallback: !canWithin,
    );
    // Enter the session; same-session subscribe keeps the existing items and
    // only asks for a delta, so calling it unconditionally is safe.
    subscribe(sid);
    if (!canWithin) {
      runLocalSearchNav();
      return;
    }
    final reqId = _newReqId();
    _navSearchReqId = reqId;
    _send({
      'type': 'session_search',
      'reqId': reqId,
      'query': q,
      'sessionId': sid,
    });
    _navSearchTimer = Timer(const Duration(seconds: 12), () {
      if (gen != _navSearchGen) return;
      final nav = contentSearchNav.value;
      if (nav == null ||
          nav.sessionId != sid ||
          !nav.loading ||
          nav.localFallback) {
        return;
      }
      _navFallbackLocal(gen, nav, notice: '搜索超时，已改用本地匹配');
    });
  }

  /// 1.4.0 fallback: scan the locally loaded durable events for the active
  /// navigator's query. No-op unless the navigator is loading in local-fallback
  /// mode; once the scan completes [WorkSessionSearchNavState.loading] flips
  /// false and this is a no-op until a new navigator opens.
  void runLocalSearchNav() {
    final nav = contentSearchNav.value;
    if (nav == null || !nav.localFallback || !nav.loading) return;
    final matches = _scanLocalMatches(nav.query);
    if (matches.isEmpty &&
        loadingSnapshot.value &&
        snapshotPhase.value != WorkSnapshotPhase.done) {
      return; // wait for the snapshot; the UI retries when items land
    }
    if (matches.isEmpty &&
        items.value.isEmpty &&
        snapshotPhase.value != WorkSnapshotPhase.done &&
        snapshotPhase.value != WorkSnapshotPhase.idle) {
      return;
    }
    final index = matches.isEmpty ? -1 : _resolveInitialMatchIndex(nav, matches);
    contentSearchNav.value = nav.copyWith(
      matches: matches,
      index: index,
      loading: false,
      complete: true,
      truncated: false,
      unresolved: false,
    );
  }

  /// 1.4.0: move the search navigator to the previous/next match (wraps).
  void stepSearchNav(int delta) {
    final nav = contentSearchNav.value;
    if (nav == null || nav.loading || nav.matches.isEmpty) return;
    final n = nav.matches.length;
    final base = nav.index < 0 ? 0 : nav.index;
    final next = ((base + delta) % n + n) % n;
    contentSearchNav.value = nav.copyWith(index: next, unresolved: false);
  }

  /// Pick a match directly (e.g. tapping an entry in the match sheet).
  void setSearchNavIndex(int i) {
    final nav = contentSearchNav.value;
    if (nav == null || i < 0 || i >= nav.matches.length) return;
    contentSearchNav.value = nav.copyWith(index: i, unresolved: false);
  }

  void markSearchNavUnresolved(bool v) {
    final nav = contentSearchNav.value;
    if (nav == null || nav.unresolved == v) return;
    contentSearchNav.value = nav.copyWith(unresolved: v);
  }

  /// 1.4.0: leave the search navigator, STAYING in the current session — the
  /// normal round rail comes back and the highlight clears.
  void exitSearchNav() {
    _navSearchTimer?.cancel();
    _navSearchTimer = null;
    _navSearchGen++;
    _navSearchReqId = null;
    if (contentSearchNav.value != null) {
      contentSearchNav.value = null;
    }
  }

  void _navFallbackLocal(
    int gen,
    WorkSessionSearchNavState nav, {
    String? notice,
  }) {
    if (gen != _navSearchGen) return;
    _navSearchTimer?.cancel();
    _navSearchTimer = null;
    _navSearchReqId = null;
    contentSearchNav.value = nav.copyWith(
      localFallback: true,
      loading: true,
      matches: const [],
      index: 0,
      error: notice,
      complete: true,
      truncated: false,
      unresolved: false,
    );
    runLocalSearchNav();
  }

  void _ingestSearchNavResult(Map<String, dynamic> frame) {
    _navSearchTimer?.cancel();
    _navSearchTimer = null;
    _navSearchReqId = null;
    final nav = contentSearchNav.value;
    if (nav == null) return;
    final err = frame['error']?.toString();
    if (frame['unavailable'] == true || (err != null && err.isNotEmpty)) {
      _navFallbackLocal(_navSearchGen, nav, notice: err);
      return;
    }
    final matches = <WorkSearchMatch>[];
    final seen = <String>{};
    for (final raw in frame['items'] as List<dynamic>? ?? const []) {
      if (raw is! Map) continue;
      final field = raw['field']?.toString() ?? '';
      final seq = (raw['seq'] as num?)?.toInt();
      if (field.isEmpty || seq == null || seq < 0) continue;
      final key = '$seq|$field';
      if (!seen.add(key)) continue;
      final snippet = raw['snippet']?.toString() ?? '';
      matches.add(
        WorkSearchMatch(
          seq: seq,
          field: field,
          time: (raw['time'] as num?)?.toInt(),
          snippet: snippet,
          highlights: _parseHighlightRanges(
            raw['highlights'],
            snippet.length,
          ),
        ),
      );
    }
    matches.sort((a, b) {
      final bySeq = a.seq.compareTo(b.seq);
      if (bySeq != 0) return bySeq;
      return _searchFieldRank(a.field).compareTo(_searchFieldRank(b.field));
    });
    final index = matches.isEmpty
        ? -1
        : _resolveInitialMatchIndex(nav, matches);
    contentSearchNav.value = nav.copyWith(
      matches: matches,
      index: index,
      loading: false,
      complete: frame['complete'] != false,
      truncated: frame['hasMore'] == true,
      unresolved: false,
    );
  }

  List<WorkContentHighlight> _parseHighlightRanges(
    dynamic rawList,
    int maxLength,
  ) {
    if (rawList is! List) return const [];
    final out = <WorkContentHighlight>[];
    for (final raw in rawList) {
      if (raw is! Map) continue;
      final start = (raw['start'] as num?)?.toInt();
      final end = (raw['end'] as num?)?.toInt();
      if (start != null &&
          end != null &&
          start >= 0 &&
          end > start &&
          end <= maxLength) {
        out.add(WorkContentHighlight(start: start, end: end));
      }
    }
    out.sort(
      (a, b) => a.start != b.start
          ? a.start.compareTo(b.start)
          : a.end.compareTo(b.end),
    );
    return out;
  }

  int _resolveInitialMatchIndex(
    WorkSessionSearchNavState nav,
    List<WorkSearchMatch> matches,
  ) {
    if (matches.isEmpty) return -1;
    final initSeq = nav.initialSeq;
    final initField = nav.initialField;
    if (initSeq != null) {
      for (var i = 0; i < matches.length; i++) {
        final m = matches[i];
        if (m.seq == initSeq &&
            (initField == null || m.field == initField)) {
          return i;
        }
      }
    }
    String norm(String s) => s.replaceAll(RegExp(r'\s+'), '').trim();
    final initSnippet = norm(nav.initialSnippet ?? '');
    if (initSnippet.isNotEmpty) {
      var best = -1;
      var bestScore = -1;
      for (var i = 0; i < matches.length; i++) {
        final m = matches[i];
        if (initField != null && m.field != initField) continue;
        final s = norm(m.snippet);
        if (s.isEmpty) continue;
        if (s == initSnippet) return i;
        if (s.contains(initSnippet) || initSnippet.contains(s)) {
          final score = s.length < initSnippet.length
              ? s.length
              : initSnippet.length;
          if (score > bestScore) {
            bestScore = score;
            best = i;
          }
        }
      }
      if (best >= 0) return best;
    }
    if (initField != null && initField != 'title') {
      for (var i = 0; i < matches.length; i++) {
        if (matches[i].field == initField) return i;
      }
    }
    return 0;
  }

  /// 1.4.0 local fallback scan: rebuild search matches from the loaded durable
  /// events. Mirrors the fields dsh's FTS indexes (prompt / response /
  /// thinking / tool-call / tool-result); the exact seq comes from the event.
  List<WorkSearchMatch> _scanLocalMatches(String query) {
    final q = query.trim();
    if (q.isEmpty) return const [];
    final out = <WorkSearchMatch>[];
    final seen = <String>{};
    void addMatch(int seq, String field, String text, int? time) {
      if (seq < 0 || text.isEmpty) return;
      final ranges = workSearchQueryRanges(text, q);
      if (ranges.isEmpty) return;
      final key = '$seq|$field';
      if (!seen.add(key)) return;
      final first = ranges.first;
      var start = first.start - 80;
      if (start < 0) start = 0;
      var end = first.end + 80;
      if (end > text.length) end = text.length;
      final snippet = text.substring(start, end);
      final highlights = <WorkContentHighlight>[];
      for (final r in ranges) {
        if (r.end <= start || r.start >= end) continue;
        final s = (r.start < start ? start : r.start) - start;
        final e = (r.end > end ? end : r.end) - start;
        if (e > s) highlights.add(WorkContentHighlight(start: s, end: e));
      }
      out.add(
        WorkSearchMatch(
          seq: seq,
          field: field,
          time: time,
          snippet: snippet,
          highlights: highlights,
        ),
      );
    }

    for (final ev in _pendingEvents) {
      final type = ev['type']?.toString();
      final seq = (ev['seq'] as num?)?.toInt() ?? -1;
      if (seq < 0) continue;
      final time = (ev['time'] as num?)?.toInt();
      final data = ev['data'];
      final map = data is Map ? data : null;
      switch (type) {
        case 'user/message':
          {
            final msg = (map?['message'] as Map?) ?? map;
            final source = msg?['source'];
            final sourceKind = source is Map
                ? source['kind']?.toString()
                : null;
            if (sourceKind != null && sourceKind != 'user') break;
            addMatch(seq, 'prompt', _messageText(msg), time);
            break;
          }
        case 'assistant/message':
        case 'assistant/attempt':
          {
            final msg = map?['message'];
            addMatch(seq, 'response', _messageText(msg), time);
            final thinking = _reasoningBlocks(msg).join('\n');
            if (thinking.isNotEmpty) {
              addMatch(seq, 'thinking', thinking, time);
            }
            break;
          }
        case 'tool/call':
          {
            final name = map?['name']?.toString() ?? '';
            final raw = map?['arguments'];
            final argText = raw is String
                ? raw
                : (raw == null ? '' : jsonEncode(raw));
            final text = name.isEmpty
                ? argText
                : (argText.isEmpty ? name : '$name $argText');
            addMatch(seq, 'tool-call', text, time);
            break;
          }
        case 'tool/result':
          {
            final msg = map?['message'];
            var text = _messageText(msg);
            if (text.isEmpty) text = _prettyJson(msg) ?? '';
            addMatch(seq, 'tool-result', text, time);
            break;
          }
        default:
          break;
      }
    }
    out.sort((a, b) {
      final bySeq = a.seq.compareTo(b.seq);
      if (bySeq != 0) return bySeq;
      return _searchFieldRank(a.field).compareTo(_searchFieldRank(b.field));
    });
    return out;
  }

  void _ingestSessionSearchResult(Map<String, dynamic> frame) {
    final reqId = frame['reqId']?.toString();
    if (reqId != null && reqId == _navSearchReqId) {
      _ingestSearchNavResult(frame);
      return;
    }
    if (reqId == null || reqId != _contentSearchReqId) {
      // late answer to a superseded query
      return;
    }
    _contentSearchTimeout?.cancel();
    final appending = _contentSearchAppending;
    _contentSearchAppending = false;
    final query = frame['query']?.toString() ?? contentSearch.value.query;
    if (frame['unavailable'] == true) {
      contentSearch.value = WorkContentSearchState(
        query: query,
        unavailable: true,
        available: false,
      );
      return;
    }
    final pageItems = <WorkContentHit>[];
    for (final raw in frame['items'] as List<dynamic>? ?? const []) {
      if (raw is! Map) continue;
      final sid = raw['sessionId']?.toString() ?? '';
      if (sid.isEmpty) continue;
      final highlights = <WorkContentHighlight>[];
      for (final rawRange in raw['highlights'] as List<dynamic>? ?? const []) {
        if (rawRange is! Map) continue;
        final start = (rawRange['start'] as num?)?.toInt();
        final end = (rawRange['end'] as num?)?.toInt();
        if (start != null && end != null && start >= 0 && end > start) {
          highlights.add(WorkContentHighlight(start: start, end: end));
        }
      }
      pageItems.add(
        WorkContentHit(
          sessionId: sid,
          title: raw['title']?.toString(),
          cwd: raw['cwd']?.toString(),
          snippet: raw['snippet']?.toString() ?? '',
          field: raw['field']?.toString(),
          highlights: highlights,
        ),
      );
    }
    final prev = contentSearch.value;
    final items = <WorkContentHit>[];
    if (appending && prev.query == query) {
      items.addAll(prev.items);
      final seen = {for (final it in items) it.sessionId};
      for (final it in pageItems) {
        if (seen.add(it.sessionId)) items.add(it);
      }
    } else {
      items.addAll(pageItems);
    }
    contentSearch.value = WorkContentSearchState(
      query: query,
      items: items,
      hasMore: frame['hasMore'] == true,
      expanded: frame['expanded'] == true,
      available: frame['available'] != false,
      complete: frame['complete'] != false,
      indexState: frame['indexState']?.toString(),
      error: frame['error']?.toString(),
    );
  }

  /// Workspace-group "+" button: mint a blank session under [cwd] (the group's
  /// representative path, so the session lands in the same grouping bucket).
  /// Returns the new sessionId, or null on failure/timeout ([error] carries
  /// the reason — an old host silently ignores the unknown request type).
  Future<String?> createSession(
    String cwd, {
    String? preset,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    // statusFrame:true → res carries {ok, reason?, ...data} (sessionId flat)
    final body = <String, dynamic>{
      'type': 'session_create',
      'cwd': cwd,
      if (preset != null && preset.isNotEmpty) 'preset': preset,
    };
    final res = await _request(body, timeout: timeout, statusFrame: true);
    if (res == null || res['ok'] != true) {
      sessionListError.value =
          res?['reason']?.toString() ?? '新建会话超时，电脑端可能需要升级插件';
      return null;
    }
    final sessionId = res['sessionId']?.toString();
    if (sessionId == null || sessionId.isEmpty) {
      sessionListError.value = '宿主未返回会话 id';
      return null;
    }
    // Only a host echo proves the mode actually took effect. An old host
    // ignores `preset` and echoes nothing — the settings title then stays
    // plain instead of claiming a mode that was never applied.
    final echoed = res['preset']?.toString();
    if (echoed != null && echoed.isNotEmpty) {
      _presetHints[sessionId] = echoed;
      sessionPreset.value = echoed;
    }
    // NO await refreshSessions() here: the host acks only after its own list
    // push chain runs (which can take seconds on metadata enrichment), and
    // the agent/created → scheduleSessionListRefresh route already updates
    // the list — the "+" must flip into the new chat instantly.
    return sessionId;
  }

  /// Fork the session at [atSeq] (inclusive — desktop turn-tail parity).
  /// [sourceTitle] drives the desktop-style "标题 (1)" child rename. Returns
  /// (childSessionId | null, errorReason | null).
  Future<(String?, String?)> forkSession(
    String sessionId, {
    int? atSeq,
    String? sourceTitle,
  }) async {
    final res = await _request(
      {
        'type': 'session_fork',
        'sessionId': sessionId,
        if (atSeq != null) 'atSeq': atSeq,
        if (sourceTitle != null && sourceTitle.trim().isNotEmpty)
          'title': sourceTitle.trim(),
      },
      timeout: const Duration(seconds: 30),
      statusFrame: true,
    );
    if (res == null || res['ok'] != true) {
      return (null, res?['reason']?.toString() ?? '分叉超时，电脑端可能需要升级插件');
    }
    final childId = res['sessionId']?.toString();
    if (childId == null || childId.isEmpty) {
      return (null, '宿主未返回分叉会话 id');
    }
    await refreshSessions(); // the child row must exist before we jump in
    return (childId, null);
  }

  /// Archive (or unarchive) a session. Returns null on success, else the
  /// host's rejection reason (e.g. running session without stopActivity).
  Future<String?> archiveSession(
    String sessionId, {
    bool unarchive = false,
  }) async {
    final res = await _request(
      {
        'type': 'session_archive',
        'sessionId': sessionId,
        if (unarchive) 'unarchive': true,
      },
      timeout: const Duration(seconds: 15),
      statusFrame: true,
    );
    if (res == null || res['ok'] != true) {
      return res?['reason']?.toString() ?? '归档超时，电脑端可能需要升级插件';
    }
    // 需求6 GC:归档成功 → 删该会话本地缓存(unarchive 时缓存本就该不存在,
    // delete 幂等无副作用)
    unawaited(_cache?.delete(sessionId));
    return null;
  }

  /// Delete a workspace-registry row (contract C1: `work_delete_workspace`,
  /// payload { workspaceId } — host types.ts / bridge handler / this sender
  /// must stay byte-identical). Only removes the registry entry: folders and
  /// session records on the PC stay put, the sessions keep rendering under
  /// their cwd buckets. Returns null on success, else the host's rejection
  /// reason; a null res (timeout, or an old host silently dropping the
  /// unknown request type) falls back to the upgrade hint — same shape as
  /// archiveSession / createSession above.
  Future<String?> deleteWorkspace(String workspaceId) async {
    final res = await _request(
      {'type': 'work_delete_workspace', 'workspaceId': workspaceId},
      timeout: const Duration(seconds: 15),
      statusFrame: true,
    );
    if (res == null || res['ok'] != true) {
      return res?['reason']?.toString() ?? '删除工作区超时，电脑端可能需要升级插件';
    }
    return null;
  }

  /// Rename one workspace-registry row (`work_rename_workspace`,
  /// {workspaceId, title} — host types.ts / bridge handler / this sender stay
  /// byte-identical). Title only: sessions are untouched. The phone applies the
  /// new title optimistically so the header flips instantly; a failed ack
  /// rolls back ONLY if the optimistic value is still in place (a concurrent
  /// desktop rename / fresh session_list must not be clobbered). Returns null
  /// on success, else the host's rejection reason.
  Future<String?> renameWorkspace(
    String workspaceId,
    String title, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final id = workspaceId.trim();
    final next = title.trim();
    if (id.isEmpty || next.isEmpty) return '工作区名称不能为空';
    WorkWorkspaceRow? target;
    for (final w in workspaces.value) {
      if (w.workspaceId == id) {
        target = w;
        break;
      }
    }
    if (target == null) return '工作区不存在';
    _replaceWorkspaceTitle(id, next);
    final res = await _request(
      {'type': 'work_rename_workspace', 'workspaceId': id, 'title': next},
      timeout: timeout,
      statusFrame: true,
    );
    if (res == null || res['ok'] != true) {
      _restoreWorkspaceTitle(id, target.title, onlyIfCurrent: next);
      return res?['reason']?.toString() ?? '重命名工作区超时，电脑端可能需要升级插件';
    }
    // The host echoes the title dsh actually stored (trimmed/possibly renamed).
    final serverTitle = res['title']?.toString().trim() ?? '';
    if (serverTitle.isNotEmpty) _replaceWorkspaceTitle(id, serverTitle);
    return null;
  }

  /// 1.2.7: rename one SESSION (`work_rename_session`, {sessionId, title} —
  /// host types.ts / bridge handler / this sender stay byte-identical). The
  /// host forwards to dsh's sessionController.rename → a durable
  /// `session/title` event (source user; it also pins the title against
  /// automatic regeneration). Sessions have NO uniqueness rule. Optimistic
  /// like [renameWorkspace]: the row flips instantly; a failed ack rolls
  /// back ONLY if the optimistic value is still in place (a concurrent
  /// desktop rename / fresh session_list must not be clobbered). Returns
  /// null on success, else the host's rejection reason.
  Future<String?> renameSession(
    String sessionId,
    String title, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final id = sessionId.trim();
    final next = title.trim();
    if (id.isEmpty || next.isEmpty) return '会话名称不能为空';
    WorkSessionRow? target;
    for (final s in sessions.value) {
      if (s.sessionId == id) {
        target = s;
        break;
      }
    }
    if (target == null) return '会话不存在';
    _replaceSessionTitle(id, next);
    final res = await _request(
      {'type': 'work_rename_session', 'sessionId': id, 'title': next},
      timeout: timeout,
      statusFrame: true,
    );
    if (res == null || res['ok'] != true) {
      _restoreSessionTitle(id, target.title, onlyIfCurrent: next);
      return res?['reason']?.toString() ?? '重命名会话超时，电脑端可能需要升级插件';
    }
    // The host echoes the title dsh actually stored (trimmed/normalized).
    final serverTitle = res['title']?.toString().trim() ?? '';
    if (serverTitle.isNotEmpty) _replaceSessionTitle(id, serverTitle);
    return null;
  }

  void _replaceSessionTitle(String sessionId, String? title) {
    sessions.value = [
      for (final s in sessions.value)
        if (s.sessionId == sessionId) _copySessionRow(s, title: title) else s,
    ];
  }

  /// Rollback helper: restore [title] only while the row still carries the
  /// optimistic [onlyIfCurrent] value (see [renameSession]).
  void _restoreSessionTitle(
    String sessionId,
    String? title, {
    required String onlyIfCurrent,
  }) {
    sessions.value = [
      for (final s in sessions.value)
        if (s.sessionId == sessionId && (s.title ?? '') == onlyIfCurrent)
          _copySessionRow(s, title: title)
        else
          s,
    ];
  }

  /// Copy-on-write row (the notifier needs a new list; rebuilding the touched
  /// row keeps consumers that compare identities/stale instances honest).
  WorkSessionRow _copySessionRow(WorkSessionRow s, {required String? title}) {
    return WorkSessionRow(
      sessionId: s.sessionId,
      title: title,
      updatedAt: s.updatedAt,
      running: s.running,
      blank: s.blank,
      cwd: s.cwd,
      preset: s.preset,
    );
  }

  void _replaceWorkspaceTitle(String workspaceId, String title) {
    workspaces.value = [
      for (final w in workspaces.value)
        if (w.workspaceId == workspaceId)
          WorkWorkspaceRow(
            workspaceId: w.workspaceId,
            path: w.path,
            title: title,
          )
        else
          w,
    ];
  }

  /// Rollback helper: restore [title] only while the row still carries the
  /// optimistic [onlyIfCurrent] value (see [renameWorkspace]).
  void _restoreWorkspaceTitle(
    String workspaceId,
    String? title, {
    required String onlyIfCurrent,
  }) {
    workspaces.value = [
      for (final w in workspaces.value)
        if (w.workspaceId == workspaceId && (w.title ?? '') == onlyIfCurrent)
          WorkWorkspaceRow(
            workspaceId: w.workspaceId,
            path: w.path,
            title: title,
          )
        else
          w,
    ];
  }

  // ── interactive cards (approval / question) ────────────────────────────────

  void _ingestInteractionRequest(Map<String, dynamic> frame) {
    final id = frame['id']?.toString() ?? '';
    if (id.isEmpty) return;
    final kind = frame['kind']?.toString() == 'question'
        ? 'question'
        : 'approval';
    final answerable = frame['answerable'] is bool
        ? frame['answerable'] as bool
        : null;
    final timedOut = frame['timedOut'] == true;
    // 1.3.8:终态只读的重放卡(answerable:false)绝不进 pendingRequests——它由
    // approval_state 的只读镜像渲染,进了这张表会被当成可答卡/真提问消费。
    if (answerable == false) {
      final list = pendingRequests.value.where((r) => r.id != id).toList();
      if (list.length != pendingRequests.value.length) {
        pendingRequests.value = list;
      }
      _emitInteractionSettled(id);
      return;
    }
    final questions = ((frame['questions'] as List<dynamic>? ?? []))
        .whereType<Map<String, dynamic>>()
        .map(
          (q) => WorkQuestion(
            id: q['id']?.toString() ?? '',
            question: q['question']?.toString() ?? '',
            detail: q['detail']?.toString(),
            header: q['header']?.toString(),
            multiSelect: q['multiSelect'] == true,
            options: ((q['options'] as List<dynamic>? ?? []))
                .whereType<Map<String, dynamic>>()
                .map(
                  (o) => WorkQuestionOption(
                    label: o['label']?.toString() ?? '',
                    description: o['description']?.toString(),
                  ),
                )
                .where((o) => o.label.isNotEmpty)
                .toList(),
          ),
        )
        .where((q) => q.id.isNotEmpty && q.question.isNotEmpty)
        .toList();
    final toolName = frame['toolName']?.toString();
    final sid = frame['sessionId']?.toString() ?? subscribedId.value ?? '';
    final list = pendingRequests.value.where((r) => r.id != id).toList()
      ..add(
        WorkInteraction(
          id: id,
          kind: kind,
          toolName: toolName,
          callId: frame['callId']?.toString(),
          reason: frame['reason']?.toString(),
          displayReason: frame['displayReason']?.toString(),
          questions: questions,
          answerable: answerable,
          timedOut: timedOut,
        ),
      );
    pendingRequests.value = list;
    // 1.3.8:活卡到达 → 通知层(按 cardId 去重,重连/残留重放不会重复响)
    _emitInteractionAlert(
      sessionId: sid,
      cardId: id,
      kind: kind,
      toolName: toolName,
      questionCount: kind == 'question' ? questions.length : null,
    );
  }

  /// Either end settled it — tear the card down (AGENTS.md #22 parity with
  /// the desktop: a card tapped twice must never double-fire).
  void _ingestInteractionResolved(String id) {
    if (id.isEmpty) return;
    _emitInteractionSettled(id);
    final list = pendingRequests.value.where((r) => r.id != id).toList();
    if (list.length != pendingRequests.value.length) {
      pendingRequests.value = list;
    }
  }

  WorkSessionRow? _sessionRowFor(String sessionId) {
    for (final r in sessions.value) {
      if (r.sessionId == sessionId) return r;
    }
    return null;
  }

  /// 1.3.8:把「审批/提问卡到达」发给通知层(只带身份+摘要,不含内容)。
  void _emitInteractionAlert({
    required String sessionId,
    required String cardId,
    required String kind,
    String? toolName,
    int? questionCount,
  }) {
    if (sessionId.isEmpty || cardId.isEmpty) return;
    if (_interactionAlert.isClosed) return;
    final row = _sessionRowFor(sessionId);
    _interactionAlert.add(
      WorkInteractionAlertEvent(
        sessionId: sessionId,
        cardId: cardId,
        kind: kind,
        toolName: toolName,
        questionCount: questionCount,
        sessionTitle: row?.title,
        workspaceTitle: row == null ? '未分组' : _workspaceTitleFor(row),
        at: DateTime.now(),
      ),
    );
  }

  /// 1.3.8:卡片已结算/失效 → 通知层取消系统提醒。
  void _emitInteractionSettled(String cardId) {
    if (cardId.isEmpty) return;
    if (_interactionSettled.isClosed) return;
    _interactionSettled.add(cardId);
  }

  /// Allow/reject an approval card. Local-only optimistic: [WorkInteraction.answered]
  /// greys the buttons until the host broadcasts approval_resolved.
  ///
  /// 需求4改动7:返回 [WorkAnswerOutcome] —— host 报「该请求已结束(可能在
  /// 电脑端已处理)」→ gone=true 并从 pendingRequests 移除该卡(resolved
  /// 广播丢失时的本端兜底);报「该请求已超时关闭」→ 该卡就地转
  /// answerable=false 只读态保留(手机腿过期,本机不可代答)。
  Future<WorkAnswerOutcome> answerApproval(
    WorkInteraction card,
    bool allow,
  ) async {
    final res = await _request(
      {
        'type': 'approval_answer',
        'sessionId': subscribedId.value ?? '',
        'id': card.id,
        'outcome': allow ? 'allowed-once' : 'rejected',
      },
      timeout: const Duration(seconds: 12),
      statusFrame: true,
    );
    // res == null also covers ok:false (reason rides in the status frame but
    // the host has already settled the request either way)
    if (res == null || res['ok'] != true) {
      return _answerFailureOutcome(
        card,
        res?['reason']?.toString() ?? '发送超时，请检查连接',
      );
    }
    card.answered = true;
    pendingRequests.value = [...pendingRequests.value];
    _emitInteractionSettled(card.id);
    return WorkAnswerOutcome();
  }

  /// Submit a question card: one entry per question (selected = option labels,
  /// custom = free text). Returns a [WorkAnswerOutcome] (需求4改动7,语义同
  /// [answerApproval]).
  Future<WorkAnswerOutcome> answerQuestion(
    WorkInteraction card,
    List<Map<String, dynamic>> answers,
  ) async {
    final res = await _request(
      {
        'type': 'question_answer',
        'sessionId': subscribedId.value ?? '',
        'id': card.id,
        'answers': answers,
      },
      timeout: const Duration(seconds: 12),
      statusFrame: true,
    );
    if (res == null || res['ok'] != true) {
      return _answerFailureOutcome(
        card,
        res?['reason']?.toString() ?? '发送超时，请检查连接',
      );
    }
    card.answered = true;
    pendingRequests.value = [...pendingRequests.value];
    _emitInteractionSettled(card.id);
    return WorkAnswerOutcome();
  }

  /// 需求4改动7共享尾:把 host 的拒绝 reason 归类 —— 「已结束」= 别端已
  /// 处理(gone:移卡)、「已超时关闭」= 手机腿过期(真卡就地转只读保留);
  /// 其余(超时/网络/旧 host)原样作为 error 文案返回。
  WorkAnswerOutcome _answerFailureOutcome(WorkInteraction card, String reason) {
    if (reason.contains('该请求已结束')) {
      _ingestInteractionResolved(card.id);
      return WorkAnswerOutcome(gone: true);
    }
    if (reason.contains('已超时关闭')) {
      card.answerable = false;
      pendingRequests.value = [...pendingRequests.value];
      return WorkAnswerOutcome(error: reason);
    }
    return WorkAnswerOutcome(error: reason);
  }

  /// 需求4改动4/6:请求 host 重推一次当前待办的富化状态(pending_interactions_req)。
  /// 返回 true = host 认了该类型(ack ok);false = 12 秒超时或 ok:false ——
  /// 典型是旧 host 静默丢弃未知类型,UI 侧把只读镜像切到「插件可能版本过旧」
  /// 文案。调用方决定是否 await;subscribe/kick 的自动补发用 unawaited。
  Future<bool> requestPendingInteractions() async {
    final res = await _request({
      'type': 'pending_interactions_req',
      'sessionId': subscribedId.value ?? '',
    });
    return res != null && res['ok'] != false;
  }

  // ── subscription + folding ────────────────────────────────────────────────

  void subscribe(String sessionId) {
    if (subscribedId.value == sessionId && items.value.isNotEmpty) {
      // 需求6:同会话重入不再纯短路——静默拉一次 delta(带 sinceSeq),保证
      // 重新订阅仍能对账增量;items 保持不重建,UI 无感。显式重同步走
      // [resyncSession]。
      snapshotPhase.value = WorkSnapshotPhase.applyingDelta;
      snapshotSlowHint.value = null;
      _snapshotStartAt = DateTime.now();
      _snapshotReceived = 0;
      _snapshotBytesSeen = 0;
      _rateMark = Duration.zero;
      _rateMarkBytes = 0;
      _armSnapshotStallWatch();
      _sendSubscribe(sessionId, since: _maxSeenSeq());
      unawaited(requestPendingInteractions());
      // 同会话重入:队列快照保留,顺手拉一次权威值(host 会推 queue_state)。
      unawaited(_queueRefreshIfSupported());
      return;
    }
    final gen = ++_subscribeGen;
    // 1.4.0: 切换会话时清掉上一次的搜索导航（同一会话重入/openContentHit
    // 先写 nav 再 subscribe，sessionId 相同不会误清）。
    final nav = contentSearchNav.value;
    if (nav != null && nav.sessionId != sessionId) exitSearchNav();
    final previousSid = subscribedId.value;
    // 需求 A4 问题 7:先记保留集,再清保留集之外的 live 态——本会话(以及
    // 最近访问过的几个会话)的 live 回合/段/块 notifier 一律存活,重进后
    // 块键与段键口径与退出前完全一致,进行中的任务完整恢复。
    _retainLiveSession(sessionId);
    _clearLiveStateOutsideRetained();
    // 跨会话:队列/回合忙态不串台。同会话(如 resync 清空 items 后重订)保留
    // 快照并拉一次权威值。
    final sameQueueSession = previousSid == sessionId;
    if (!sameQueueSession) {
      _resetQueueRuntime();
    }
    subscribedId.value = sessionId;
    items.value = [];
    _streamFlushTimer?.cancel();
    _streamFlushTimer = null;
    // G1(B5-1·M1): 双缓冲随 subscribe 双清；切会话不残留上一会话思维链
    _streamBufText.clear();
    _streamBufReasoning.clear();
    streamingText.value = '';
    streamingReasoning.value = '';
    processTail.value = '';
    _processTailTextStarted = false;
    agentRunning.value = false;
    lastTurnEnd.value = null;
    // 1.3.8:切会话即离开旧会话 → 取消旧卡残留的系统提醒
    for (final c in pendingRequests.value) {
      _emitInteractionSettled(c.id);
    }
    approvals.value = [];
    pendingRequests.value = [];
    // 需求2:权限快照随切会话清空(会话命名空间规则同 currentModel——挂着的
    // in-flight loadPermission 完成后若已换会话,结果会被下一次拉取覆盖,此处
    // 只保证 UI 不先显示上一会话的档位);currentModel 一并清空——修「切会话
    // 沿用上一会话模型」的既有问题,新会话模型等 model_catalog_req/快照回填。
    permissionState.value = null;
    sessionStats.value = null; // 1.2.1:切会话不沿用上一会话的统计
    subagents.value = null; // 需求5:切会话不沿用上一会话的子代理
    // 1.2.3: create-time/previous-push hint first, host `session_preset` then
    // corrects it (both are host-confirmed — never the mere user choice).
    sessionPreset.value = _presetHints[sessionId];
    currentModel.value = null;
    archivedBanner.value = null;
    _seenSeqs.clear();
    _pendingTailSeq = null;
    _tailClearPending = false;
    _tailRequireTurnEnd = false;
    _pendingEvents.clear();
    // 需求 A4 问题 7:live 回声(seq<0)里的 tool/call 是过程块的唯一来源之一
    // ——重进时 host 只回放 durable 事件,进行中回合的 tool/call 往往还没落
    // journal。丢弃它们会让过程块整体消失、主折叠变成打不开的空壳。因此
    // **保留本会话的 live 回声**,只清其它会话的。
    _pendingEchoes.removeWhere(
      (e) => !_retainsLiveSession(_echoSessionId(e)),
    );
    _pendingRows.clear();
    hasMoreHistory = false;
    loadingSnapshot.value = true;
    snapshotError.value = null;
    // 需求6:加载状态簿记重置;旧「订阅后 12 秒硬超时」改为停滞看门狗
    // (每收到帧重置、连续约 10 秒无帧才报,见 _armSnapshotStallWatch)。
    snapshotPhase.value = WorkSnapshotPhase.idle;
    snapshotProgress.value = const WorkSnapshotProgress();
    snapshotSlowHint.value = null;
    _snapshotReceived = 0;
    _snapshotBytesSeen = 0;
    _snapshotStartAt = DateTime.now();
    _rateMark = Duration.zero;
    _rateMarkBytes = 0;
    _snapshotOwnsFull = false;
    _subscribeDelta = false;
    _armSnapshotStallWatch();
    // pending rows of OTHER sessions die here; rows of THIS session survive
    // the re-entry (a failed/sending message must not vanish when the user
    // backs out and comes back). A durable echo with the same requestId later
    // adopts the row via _pendingRows.remove(rpcId) — no duplicates.
    _uncertainPromptSends.removeWhere((rid, _) {
      final row = _pendingRows[rid];
      return row == null ||
          (row.sessionKey != null && row.sessionKey != sessionId);
    });
    _pendingRows.removeWhere((rid, row) {
      final stale = row.sessionKey != null && row.sessionKey != sessionId;
      // their cached image bytes are dead weight the moment their row dies
      if (stale) _sentImageBytes.remove(rid);
      return stale;
    });
    // local-send bookkeeping follows the same session isolation: entries of
    // other sessions die, this session's survive re-entry (the durable rows
    // rebuilt from the journal still need their group/skill/order identity).
    _clientSends.removeWhere((rid, meta) => meta.sessionKey != sessionId);
    _clientCommandFolded.removeWhere((rid) => !_clientSends.containsKey(rid));
    // fold bookkeeping: THIS session's entries survive re-entry, and so do the
    // entries of recently-visited sessions (需求 A4 问题 7 —— 切走再切回必须
    // 完整恢复进行中的回合)。_turnExpand keys are `<sessionId>:<groupKey>`
    // (audit S2-03) — a prefix filter is safe because sessionIds never contain
    // ':'. _liveTurn is keyed by bare sessionId. 真正的淘汰走保留集
    // ([_clearLiveStateOutsideRetained],已在方法开头跑过)。
    _turnExpand.removeWhere((k, _) => !k.startsWith('$sessionId:'));
    // 需求3:归档思维链 key 是 `<sessionId>:t<turn>`,同前缀规则过滤(其他
    // 会话的条目随切会话死亡,本会话条目存活——与 _liveTurn 同哲学)。
    _liveReasoningByTurn.removeWhere((k, _) => !k.startsWith('$sessionId:'));
    _clearProcessStateForSession(sessionId);
    // 需求 A4:块展开态同 _turnExpand 的 S2-03 命名空间规则(切会话清其他
    // 会话的条目);正文块模式复位——上一个会话的 tool/call 不跨会话生效。
    // 问题 7:`_streamTextToBlock` 只有在「跨会话」时才必须复位;本会话重进
    // 时它必须保持,否则重进后的正文 delta 会跑回主输出气泡而不是接着写
    // 该 step 的次级输出段(正在流的内容当场断流)。owner/step 口径同样保留。
    _blockExpand.removeWhere((k, _) => !k.startsWith('$sessionId:'));
    if (_streamSessionId != sessionId) {
      _streamTextToBlock = false;
      _streamTurn = null;
      _streamRequestId = null;
      _streamStep = null;
      _streamSessionId = null;
    }
    // 需求6 hydrate 优先:有 complete 缓存 → 先灌缓存再按缓存头部拉增量
    // (loading 语义为 delta,不显示全量转圈);无缓存/缓存不完整 → 现行全量
    // (订阅不带 sinceSeq)。
    final meta = _cache?.metaFor(sessionId);
    final hydratable =
        meta != null &&
        meta.complete &&
        meta.foldVersion == kWorkCacheFoldVersion &&
        meta.schemaVersion == kWorkCacheSchemaVersion &&
        meta.cachedMaxSeq >= 0;
    if (hydratable) {
      snapshotPhase.value = WorkSnapshotPhase.applyingDelta;
      unawaited(_hydrate(gen, sessionId));
    } else {
      _snapshotOwnsFull = true; // 全量订阅,done 时才允许 markComplete
      _sendSubscribe(sessionId);
    }
    // 需求4改动6:订阅后拉一次待办富化状态(host 会在 subscribe-replay 里回放
    // 真 payload 卡,但 answerable 只读镜像要靠 approval_state 富化帧;新
    // reqId、12 秒静默超时,unawaited 不阻塞 UI、不报错)
    unawaited(requestPendingInteractions());
    // 同会话重订:队列快照仍在,拉一次权威值兜底(新 host 也会在订阅时推)。
    if (sameQueueSession) unawaited(_queueRefreshIfSupported());
  }

  /// 需求6:显式重同步(UI 错误态的「重新加载」按钮)——无视「同会话 +
  /// items 非空」短路,丢弃当前折叠态从缓存 hydrate + 拉增量重建。
  void resyncSession() {
    final sid = subscribedId.value;
    if (sid == null) return;
    items.value = [];
    subscribe(sid);
  }

  /// 需求6:统一订阅发送入口——记录 reqId(快照帧对账用)与增量语义;
  /// ack 走 statusFrame 以拿到拒绝 reason:「会话不存在」→ 删本地缓存并
  /// 就地报错(不再傻等停滞看门狗 10 秒)。旧 host 的 ack 形状不变,ok 缺省
  /// true 分支静默通过。
  ///
  /// 不走 [_request]:它的 `future.timeout` 会创建一个 12 秒 Timer,而订阅
  /// ack 在旧 host/测试环境下可能永远不来,testWidgets 的 !timersPending
  /// 不变量就会被挂起的 Timer 炸掉。这里手工登记 _PendingAck(超时是惰性
  /// 的——[_newReqId] 在下次发请求时 reap 过期条目,不建任何 Timer)。
  /// [distrustRetry]=true 是 [_ingestSnapshot] 的 distrust 重订(每个订阅周期
  /// 最多一次):不重置重试预算,其余入口(进入/重连/回前台/hydrate)都算新
  /// 订阅周期,预算复位。
  void _sendSubscribe(
    String sessionId, {
    int? since,
    bool distrustRetry = false,
  }) {
    // 新订阅 = host 的分片编号从 1 重新开始:已见分片集合必须清空,
    // 否则上一轮残留的编号会让封口门(chunksAll)误判。
    _snapshotChunksSeen.clear();
    if (!distrustRetry) _distrustRetried.remove(sessionId);
    final reqId = _newReqId();
    _subscribeReqId = reqId;
    _subscribeDelta = (since ?? 0) > 0;
    final c = Completer<Map<String, dynamic>?>();
    _statusAcks.add(reqId);
    _pendingAcks[reqId] = _PendingAck(
      c,
      DateTime.now().add(const Duration(seconds: 12)),
    );
    unawaited(
      c.future.then((res) {
        if (subscribedId.value != sessionId) return;
        if (res != null && res['ok'] == false) {
          final reason = res['reason']?.toString() ?? '';
          if (reason.contains('会话不存在')) {
            unawaited(_cache?.delete(sessionId));
            _snapshotStallTimer?.cancel();
            loadingSnapshot.value = false;
            snapshotPhase.value = WorkSnapshotPhase.idle;
            snapshotError.value = reason;
          }
        }
      }),
    );
    _send({
      'type': 'session_subscribe',
      'reqId': reqId,
      'sessionId': sessionId,
      if (_subscribeDelta) 'sinceSeq': since,
    });
  }

  /// 需求6:从缓存灌入已完成的会话日志(loading 语义为 delta,不显示全量
  /// 转圈),再以缓存头部 seq 发订阅拉增量。load 失败(文件损坏等)→ 删残档
  /// 回退全量订阅。gen/sid 双重校验:换代际或换会话的迟到灌入直接丢弃。
  Future<void> _hydrate(int gen, String sessionId) async {
    final cache = _cache;
    if (cache == null) return;
    final snap = await cache.load(sessionId);
    if (gen != _subscribeGen || subscribedId.value != sessionId) return;
    if (snap == null || snap.events.isEmpty) {
      unawaited(cache.delete(sessionId));
      _snapshotOwnsFull = true;
      _sendSubscribe(sessionId);
      return;
    }
    for (final e in snap.events) {
      // cacheWrite:false——事件已在缓存文件里,灌内存即可,不要回写
      _mergeEvent(e, cacheWrite: false);
    }
    _sortPendingEvents();
    _refold();
    _snapshotOwnsFull = true; // 缓存本身是完整前缀,增量 done 可继续 markComplete
    snapshotPhase.value = WorkSnapshotPhase.applyingDelta;
    if (items.value.isNotEmpty) loadingSnapshot.value = false;
    _sendSubscribe(sessionId, since: _maxSeenSeq());
  }

  /// 需求6:停滞看门狗——每收到快照相关帧(begin/分片)重置;连续约 10 秒
  /// 无任何帧才报「加载会话超时」。已有内容在显示(缓存灌入/delta 完成)时
  /// 不再全屏报错,增量断流由 linkDown 横幅兜底。
  void _armSnapshotStallWatch() {
    _snapshotStallTimer?.cancel();
    _snapshotStallTimer = Timer(const Duration(seconds: 10), () {
      if (subscribedId.value == null) return;
      if (items.value.isNotEmpty) {
        loadingSnapshot.value = false;
        snapshotPhase.value = WorkSnapshotPhase.done;
        return;
      }
      if (!loadingSnapshot.value) return;
      loadingSnapshot.value = false;
      snapshotPhase.value = WorkSnapshotPhase.idle;
      snapshotError.value = '加载会话超时，请检查电脑端连接';
    });
  }

  /// Highest durable seq already folded for the CURRENT session (null = we
  /// hold nothing): rides session_subscribe so a reconnecting host can skip
  /// the replayed prefix (contract 3 sinceSeq). Fresh subscribes clear the
  /// set first and thus naturally send none.
  int? _maxSeenSeq() {
    final sid = subscribedId.value;
    if (sid == null) return null;
    final seen = _seenSeqs[sid];
    if (seen == null || seen.isEmpty) return null;
    var m = seen.first;
    for (final v in seen) {
      if (v > m) m = v;
    }
    return m;
  }

  void _ingestSnapshot(Map<String, dynamic> frame) {
    // Ownership guard (lane-03 issue 1 / contract 3): every snapshot frame —
    // first-shot AND history_page paged — carries the session it belongs to.
    // host pushSnapshot is async (readSession up to 60s): a stale frame sent
    // after the user switched sessions must NOT fold its events into the new
    // timeline, let alone poison the per-session seq set.
    final fsid = frame['sessionId'] as String?;
    if (fsid == null || fsid != subscribedId.value) {
      debugPrint(
        'WorkStore: dropped stale snapshot (frame sessionId=$fsid, subscribed=${subscribedId.value})',
      );
      return;
    }
    // 需求6 对账①:帧 reqId 与当前订阅不符 = 上一代订阅的迟到分片,丢弃。
    // tail-refresh / 旧 host 帧不带 reqId(null)→ 放行(ownership guard 已挡
    // 跨会话污染)。
    final frameReqId = frame['reqId']?.toString();
    if (frameReqId != null && frameReqId != _subscribeReqId) {
      debugPrint(
        'WorkStore: dropped snapshot with stale reqId (frame=$frameReqId, current=$_subscribeReqId)',
      );
      return;
    }
    // 需求6 对账②:停滞看门狗重置(每收到帧重新计时,连续约 10 秒无帧才报)。
    _snapshotStartAt ??= DateTime.now();
    _armSnapshotStallWatch();

    final events = frame['events'] as List<dynamic>? ?? [];
    final kind = frame['kind']?.toString();
    final reset = frame['reset'] == true;
    final headSeq = (frame['headSeq'] as num?)?.toInt();
    // done 缺省 = true:旧 host / 单帧无分片即完整。它只是「末帧提示」——
    // 真正的封口还要过分片/总量/hasMore/ownership 四道门(见下方 canSeal)。
    final done = frame['done'] != false;
    final eventTotal = (frame['eventTotal'] as num?)?.toInt();
    // 需求6 多分片:host 对每一片都带 kind(full/delta)、chunkIndex/chunkTotal,
    // 末片另带 done(bridge sendSnapshot)。只有首片允许执行重置清空,其余片
    // 即使 host 再宣告 full/reset 也只能 merge——否则多片快照只剩最后一片。
    final chunkIndex = (frame['chunkIndex'] as num?)?.toInt();
    final chunkTotal = (frame['chunkTotal'] as num?)?.toInt();
    final isFirstChunk = chunkIndex == null || chunkIndex <= 1;
    final anchor = frame['anchor'] is Map
        ? (frame['anchor'] as Map).cast<String, dynamic>()
        : null;

    // 需求6 对账③(拆分「主机权威声明」与「App 自身 distrust」):
    // - hostReset:host 明确宣告 full/reset → 清空重建是安全的(帧本身是全量);
    // - distrust:本地基线与主机分叉(头部 seq 倒退 / anchor 不符)。若本帧是
    //   delta,它只含增量,拿它重建 = 前缀永久丢失,必须重发全量订阅。
    final cachedMax = _maxSeenSeq() ?? _cache?.metaFor(fsid)?.cachedMaxSeq;
    final hostReset = reset || kind == 'full';
    final distrust =
        (headSeq != null && cachedMax != null && headSeq < cachedMax) ||
        !_anchorMatches(fsid, anchor);
    final frameIsDelta = kind == 'delta' || (kind == null && _subscribeDelta);
    var degradedNoSeal = false;
    if (distrust && frameIsDelta && !hostReset) {
      // 本帧不得当作重建基线:丢弃本帧事件,清空本地折叠态与缓存,重发一次
      // 不带 sinceSeq 的全量订阅(新 reqId);全量快照会覆盖这段空窗。
      _seenSeqs.remove(fsid);
      _pendingEvents.clear();
      _pendingEchoes.clear();
      if (_cache != null) unawaited(_cache!.delete(fsid));
      _snapshotOwnsFull = false;
      if (_distrustRetried.add(fsid)) {
        _subscribeDelta = false;
        _sendSubscribe(fsid, distrustRetry: true);
        return;
      }
      // 已重试过仍 distrust:退化为「清空 + 按本帧重建 + 不封口」,不再重订。
      // 不封口保证下次进入重新全量拉取,前缀不会永久丢失。
      degradedNoSeal = true;
    }
    final needFullReset = hostReset || distrust;
    // 非首片即使 host 带 full/reset 也不清空,直接 merge(防御多片快照)。
    if (needFullReset && isFirstChunk) {
      _seenSeqs.remove(fsid);
      _pendingEvents.clear();
      _pendingEchoes.clear();
      if (_cache != null) unawaited(_cache!.delete(fsid));
      _snapshotOwnsFull = !degradedNoSeal;
      _snapshotChunksSeen.clear();
    }

    // 需求6 加载语义分化(旧「第一帧即撤 loading」):
    // - delta(帧 kind=='delta',或旧 host 无 kind 但本订阅按增量发送):
    //   不撤 loading 提示,阶段切「正在进行增量更新」;
    // - full / 全量重建:撤转圈,UI 改走进度文案(downloadingFull)。
    final deltaMode = !needFullReset && frameIsDelta;
    if (deltaMode) {
      snapshotPhase.value = WorkSnapshotPhase.applyingDelta;
      snapshotError.value = null;
    } else {
      loadingSnapshot.value = false;
      snapshotError.value = null;
      snapshotPhase.value = WorkSnapshotPhase.downloadingFull;
    }

    // 进度与慢提示(需求6 文案分级的数据源)
    _snapshotReceived += events.length;
    _snapshotBytesSeen =
        (frame['bytesTotal'] as num?)?.toInt() ?? _snapshotBytesSeen;
    snapshotProgress.value = WorkSnapshotProgress(
      receivedEvents: _snapshotReceived,
      totalEvents: eventTotal ?? snapshotProgress.value.totalEvents,
    );
    _evalSnapshotSlowHint();

    // merge: snapshots carry the newest window (tail); dedupe by seq, keep order
    for (final e in events) {
      if (e is Map<String, dynamic>) _mergeEvent(e);
    }
    _sortPendingEvents();
    hasMoreHistory = frame['hasMore'] == true;
    _refold();
    // 分片到账记录:封口前必须保证 chunkTotal 片全部见过(chunksAll)。
    if (chunkIndex != null) _snapshotChunksSeen.add(chunkIndex);
    // 需求6 封口门:done 只是「末帧提示」;还必须是末片、分片/事件全部到齐、
    // 没有降级 hasMore 窗口、且本订阅拥有完整视图(_snapshotOwnsFull——纯
    // delta 补丁不允许把残缺事件集标成完整缓存)。旧 host 无 chunk 字段且无
    // done 字段(单帧全量)时四门全过 = 保持原行为,不打死旧 host。
    final isLastChunk = (chunkTotal != null && chunkIndex != null)
        ? chunkIndex >= chunkTotal
        : done;
    final chunksAll =
        chunkTotal == null || _snapshotChunksSeen.length >= chunkTotal;
    final receivedAll = eventTotal == null || _snapshotReceived >= eventTotal;
    final canSeal =
        isLastChunk &&
        chunksAll &&
        receivedAll &&
        frame['hasMore'] != true &&
        _snapshotOwnsFull;
    // delta 模式的 loading 收尾与封口解耦:有内容可看即撤转圈,即便本帧
    // 不满足封口条件(缺分片/缺事件)也不把 UI 挂在全屏 loading 上。
    if (deltaMode && items.value.isNotEmpty) loadingSnapshot.value = false;
    if (canSeal) {
      if (_cache != null) {
        String? title;
        String? cwd;
        for (final r in sessions.value) {
          if (r.sessionId == fsid) {
            title = r.title;
            cwd = r.cwd;
            break;
          }
        }
        unawaited(
          _cache!.markComplete(
            fsid,
            headSeq: headSeq ?? _maxSeenSeq(),
            title: title,
            cwd: cwd,
          ),
        );
      }
      snapshotPhase.value = WorkSnapshotPhase.done;
      // 全量基线已封口:本会话的 distrust 重试预算复位(下次分叉还能重订)。
      if (hostReset) _distrustRetried.remove(fsid);
    }
  }

  /// 需求6 对账④:anchor 是 host 从其 journal 取出的一条 {seq,type,time}——
  /// 与本地同 seq 条目比对 type/time,不符 = 本地缓存已与主机分叉,必须
  /// 回退全量。本地没有该 seq(缓存只覆盖更早/更晚窗口)→ 无从比对,放行。
  bool _anchorMatches(String fsid, Map<String, dynamic>? anchor) {
    if (anchor == null) return true;
    final seq = (anchor['seq'] as num?)?.toInt();
    if (seq == null || seq < 0) return true;
    final seen = _seenSeqs[fsid];
    if (seen == null || !seen.contains(seq)) return true;
    Map<String, dynamic>? local;
    for (final e in _pendingEvents) {
      if ((e['seq'] as num?)?.toInt() == seq) {
        local = e;
        break;
      }
    }
    if (local == null) return true;
    final anchorType = anchor['type']?.toString();
    final localType = local['type']?.toString();
    if (anchorType != null && localType != null && anchorType != localType) {
      return false;
    }
    final anchorTime = (anchor['time'] as num?)?.toInt();
    final localTime = (local['time'] as num?)?.toInt();
    if (anchorTime != null && localTime != null && anchorTime != localTime) {
      return false;
    }
    return true;
  }

  /// 需求6:慢提示评估(每帧驱动,无额外定时器)——优先级:超 20 秒兜底 >
  /// 0 字节仍在读 > 3 秒窗口速率 < 约 32KB/s。旧 host 无 bytesTotal(字节
  /// 信息缺失)→ 速率档不评估,不瞎猜。
  void _evalSnapshotSlowHint() {
    final start = _snapshotStartAt;
    if (start == null) return;
    final elapsed = DateTime.now().difference(start);
    if (elapsed > const Duration(seconds: 20)) {
      snapshotSlowHint.value = kWorkSnapshotSlowFinalHint;
      return;
    }
    if (_snapshotBytesSeen == 0 && elapsed > const Duration(seconds: 5)) {
      snapshotSlowHint.value = '电脑端正在读取会话，请稍候…';
      return;
    }
    if (_snapshotBytesSeen > 0) {
      final inWindow = elapsed - _rateMark;
      if (inWindow >= const Duration(seconds: 3)) {
        final deltaBytes = _snapshotBytesSeen - _rateMarkBytes;
        if (deltaBytes >= 0) {
          final bps = deltaBytes / (inWindow.inMilliseconds / 1000.0);
          snapshotSlowHint.value = bps < 32 * 1024 ? '网络较慢，仍在下载…' : null;
        }
        _rateMark = elapsed;
        _rateMarkBytes = _snapshotBytesSeen;
      }
    }
  }

  /// 需求6 GC:session_list 驱动的缓存回收——
  /// - 新 host 的 archivedSessionIds 命中即删;
  /// - 「明确不在列表也不在归档集合」连续 2 次确认后删(计数持久化在缓存
  ///   index 里);
  /// - 列表为空(host 抖动)永远不删,沿用 wasListed 保护哲学。
  void _gcCacheOnSessionList(Set<String> listedIds, Set<String>? archivedIds) {
    final cache = _cache;
    if (cache == null) return;
    if (listedIds.isEmpty) return; // 空列表不当「全归档」处理
    for (final sid in cache.cachedSessionIds()) {
      if (archivedIds != null && archivedIds.contains(sid)) {
        unawaited(cache.delete(sid));
        continue;
      }
      if (listedIds.contains(sid)) {
        cache.setMissingStreak(sid, 0);
        continue;
      }
      final streak = (cache.metaFor(sid)?.missingStreak ?? 0) + 1;
      if (streak >= 2) {
        unawaited(cache.delete(sid));
      } else {
        cache.setMissingStreak(sid, streak);
      }
    }
  }

  /// Fold one durable-shaped event; live echoes (seq=-1) update in place.
  /// [cacheWrite]=false 时不落缓存(hydrate 回灌——事件已在缓存文件里,
  /// 再 append 会触发一次无意义的整文件重写)。
  void _mergeEvent(Map<String, dynamic> ev, {bool cacheWrite = true}) {
    final seq = (ev['seq'] as num?)?.toInt() ?? -1;
    if (seq >= 0) {
      // per-session namespace (recheck-3: dsh seq restarts at 0 per session);
      // '' is unreachable in production — every caller gates on subscribedId
      final seen = _seenSeqs.putIfAbsent(subscribedId.value ?? '', () => {});
      if (seen.contains(seq)) return;
      seen.add(seq);
      // merge only APPENDS — callers sort once after their batch, never per
      // event (a snapshot of N events used to pay N full-list sorts:
      // O(N²·log N), seconds of CPU on long sessions — recheck-4 P2b)
      _pendingEvents.add(ev);
      // 需求6:durable 事件追加进缓存(seq=-1 live 帧/乐观行/图片字节永不落盘;
      // debounce 800ms 由 WorkCache 控制)
      if (cacheWrite) {
        final sid = subscribedId.value;
        if (sid != null && _cache != null) unawaited(_cache!.append(sid, [ev]));
      }
    } else {
      // live echo (seq=-1): kept in its OWN list. Mixing it into _pendingEvents
      // let the -1 sort to the HEAD of the fold order, so the echo folded
      // before its durable twin, adopted the optimistic row and appended it at
      // rows[0] — the message bubble visually "vanished" (it sat at the very
      // oldest end of the reversed list while the viewport follows the tail).
      // 需求 A4 问题 7:回声记下所属会话,切会话时才能只清别的会话的——
      // 进行中回合的 tool/call 回声是过程块的唯一来源,丢了就只剩空壳。
      ev['_echoSessionId'] = subscribedId.value;
      _pendingEchoes.add(ev);
      // 过程尾部预览:live tool/call 摘要行(durable 历史绝不进框)。
      _noteProcessEcho(ev);
    }
  }

  /// live 回声所属会话(见 [_mergeEvent] 写入的 `_echoSessionId`)。
  String? _echoSessionId(Map<String, dynamic> ev) =>
      ev['_echoSessionId']?.toString() ?? subscribedId.value;

  void _sortPendingEvents() {
    _pendingEvents.sort(
      (a, b) => ((a['seq'] as num?) ?? 0).compareTo((b['seq'] as num?) ?? 0),
    );
  }

  void _ingestEvent(Map<String, dynamic> ev) {
    _mergeEvent(ev);
    _sortPendingEvents();
    _refold();
  }

  int? _streamTurn;
  String? _streamRequestId;
  String? _streamStep;

  /// 需求 A4 问题 7:当前 stream 状态(`_streamTurn` / `_streamRequestId` /
  /// `_streamStep` / `_streamTextToBlock`)所属会话。subscribe 只有在**跨会话**
  /// 时才复位它们;本会话重进必须原样保留,否则重进后的正文 delta 会跑回
  /// 主输出气泡,而不是接着写该 step 的次级输出段(正在流的内容当场断流)。
  String? _streamSessionId;

  /// 需求 A4:live tool/call 之后,正文 delta 改写到该 step 的次级输出块
  /// (不再进主输出 streamingText);stream `start` 与 subscribe 复位。
  bool _streamTextToBlock = false;

  /// 当前 stream 的 step(数字形态)。旧 host 的 start 帧可能不带 step,
  /// 此时由 [_nextReasoningStep] 计数补出,同样是纯数字。
  int? get _streamStepInt => int.tryParse(_streamStep ?? '');

  /// Associate a stream with the oldest local prompt that still has no host
  /// turn. Once turn/start claims the owner, later streams use that mapping.
  String? _resolveStreamRequest(int? turn, Map<String, dynamic> frame) {
    final sid = subscribedId.value;
    if (sid == null) return null;
    final requestId = frame['requestId']?.toString();
    if (requestId != null && _pendingProcessGroups.containsKey(requestId)) {
      return requestId;
    }
    if (turn != null) {
      final mapped = _processRequestByTurn['$sid:t$turn'];
      if (mapped != null) return mapped;
    }
    String? owner;
    for (final entry in _pendingProcessGroups.entries) {
      final group = entry.value;
      if (group.turn != null && group.turn != turn) continue;
      if (group.turn == null) {
        owner ??= entry.key;
      } else {
        owner = entry.key;
      }
    }
    return owner;
  }

  void _beginProcessStream(Map<String, dynamic> frame) {
    final sid = subscribedId.value;
    if (sid == null) return;
    final turn = (frame['turn'] as num?)?.toInt();
    final requestId = _resolveStreamRequest(turn, frame);
    final process = requestId == null
        ? null
        : _pendingProcessGroups[requestId];
    if (requestId != null && process != null) {
      process.placeholder = false;
      if (turn != null && process.turn == null) {
        process.turn = turn;
        _processRequestByTurn['$sid:t$turn'] = requestId;
        _handoffTurnExpand(process.key, 't$turn');
      }
    }
    if (turn != null) _liveTurn[sid] = turn;
    _streamSessionId = sid;
    _streamTurn = turn;
    _streamRequestId = requestId;
    _streamStep = frame['step']?.toString() ?? _nextReasoningStep(requestId);
    agentRunning.value = true;
    // The wrapper now exists (or its turn binding changed) even when no tool
    // or durable event has arrived. This is the missing first-fold trigger.
    _refold();
  }

  void _ingestStreamFrame(Map<String, dynamic>? frame) {
    if (frame == null) return;
    switch (frame['type']) {
      case 'start':
        // Flush the previous attempt before clearing, otherwise a lost end
        // eats the unflushed tail. Reasoning is retained by step.
        _streamFlushTimer?.cancel();
        _streamFlushTimer = null;
        _flushStreamBuffer();
        _streamBufText.clear();
        _streamBufReasoning.clear();
        _archiveLiveReasoning(_liveTurn[subscribedId.value ?? '']);
        streamingReasoning.value = '';
        final newTurn = (frame['turn'] as num?)?.toInt();
        final prevTurn = _liveTurn[subscribedId.value ?? ''];
        if (newTurn != null && prevTurn != newTurn) {
          streamingText.value = '';
          _clearProcessTail();
        }
        // 过程重新开始:新 step 的思考/工具重新进框(同 turn 多 step 保留
        // 上一 step 的过程预览,不在这里清空)。
        _processTailTextStarted = false;
        // 需求 A4:新 step 的正文默认又是「主输出」;只有再出现 tool/call 才
        // 转进该 step 的次级输出块。
        _streamTextToBlock = false;
        _beginProcessStream(frame);
        break;
      case 'chunk':
        final (textPart, reasoningPart) = _extractChunkParts(frame['chunk']);
        if (textPart.isNotEmpty) _streamBufText.write(textPart);
        if (reasoningPart.isNotEmpty) _streamBufReasoning.write(reasoningPart);
        _streamFlushTimer ??= Timer(
          const Duration(milliseconds: 50),
          _flushStreamBuffer,
        );
        break;
      case 'end':
        _streamFlushTimer?.cancel();
        _streamFlushTimer = null;
        // 尾巴一次性走同一个 flush:正文/思维链的块分流与 50ms tick 同款,
        // 否则最后一段正文会漏回主输出气泡(需求 A4)。
        _flushStreamBuffer();
        final outcome = frame['outcome'];
        final abandoned = outcome is Map<String, dynamic> &&
            outcome['kind'] == 'abandoned';
        if (abandoned) {
          streamingText.value = '';
          streamingReasoning.value = '';
          _clearProcessTail();
          final requestId = _streamRequestId ??
              _resolveStreamRequest(_streamTurn, const {});
          if (requestId != null) {
            _discardPendingProcessGroup(requestId, reason: 'aborted');
          }
        }
        // 回合正常结束:过程预览常驻到回合定稿(session_state running:false /
        // session_tail_done 才清)——用户仍能看到刚跑完的过程尾部。
        _processTailTextStarted = false;
        final outcomeSeq = outcome is Map ? outcome['seq'] : null;
        final expectSeq = outcomeSeq is num && outcomeSeq >= 0
            ? outcomeSeq.toInt()
            : null;
        agentRunning.value = false;
        _refreshTail(clearStreaming: true, expectSeq: expectSeq);
        _refold();
        break;
    }
  }

  void _appendProcessTail(String text) {
    if (text.isEmpty) return;
    final next = processTail.value + text;
    processTail.value = _processTailTail(next);
  }

  void _appendProcessTailLine(String line) {
    if (line.isEmpty) return;
    _appendProcessTail(processTail.value.isEmpty ? line : '\n$line');
  }

  void _clearProcessTail() {
    if (processTail.value.isEmpty) return;
    processTail.value = '';
  }

  String _processTailTail(String text) {
    if (text.length <= _processTailMaxChars) return text;
    var cut = text.length - _processTailMaxChars;
    if (cut > 0 && cut < text.length) {
      final c = text.codeUnitAt(cut);
      if (c >= 0xDC00 && c <= 0xDFFF) cut++;
    }
    return text.substring(cut);
  }

  void _appendMainStreamText(String text) {
    if (!_processTailTextStarted) {
      _clearProcessTail();
      _processTailTextStarted = true;
    }
    streamingText.value = streamingText.value + text;
  }

  void _noteProcessEcho(Map<String, dynamic> ev) {
    if (ev['type']?.toString() != 'tool/call') return;
    final data = ev['data'];
    final map = data is Map<String, dynamic> ? data : null;
    final callId = map?['callId']?.toString();
    if (callId?.contains(':ptc:') == true) return;
    final name = map?['name']?.toString() ?? '工具';
    _appendProcessTailLine(_processToolLine(name, map?['arguments']));
  }

  String _processToolLine(String name, dynamic args) {
    var decoded = args;
    if (args is String && args.trim().isNotEmpty) {
      try {
        decoded = jsonDecode(args);
      } catch (_) {
        decoded = args;
      }
    }
    var detail = '';
    if (decoded is Map) {
      for (final k in const [
        'path',
        'file',
        'file_path',
        'command',
        'cmd',
        'query',
        'pattern',
        'url',
        'description',
      ]) {
        final v = decoded[k];
        if (v is String && v.isNotEmpty) {
          detail = v;
          break;
        }
      }
      if (detail.isEmpty) {
        for (final v in decoded.values) {
          if (v is String && v.isNotEmpty) {
            detail = v;
            break;
          }
        }
      }
    } else if (decoded is String) {
      detail = decoded;
    }
    detail = detail.split('\n').first.trim();
    if (detail.length > 60) detail = '${detail.substring(0, 60)}…';
    return detail.isEmpty ? '→ $name' : '→ $name · $detail';
  }

  void _flushStreamBuffer() {
    _streamFlushTimer = null;
    final sid = subscribedId.value;
    // 需求 A4:正文与思维链都要能落到「块」——owner 与 tool/call live 回声
    // 同口径(本地发送优先,其次当前 turn),stream 没有待处理组时也不丢。
    final owner =
        _streamRequestId ??
        _liveReasoningOwner(sid ?? '') ??
        (_streamTurn != null ? 'turn:$_streamTurn' : null);
    if (_streamBufText.isNotEmpty) {
      final text = _streamBufText.toString();
      _streamBufText.clear();
      if (_streamTextToBlock) {
        // live tool/call 之后的正文属于该 step 的「次级输出」,写块 notifier;
        // 该 step 已由 durable 正文定稿时丢弃 live delta(durable 为准)。
        final step = _streamStepInt;
        if (sid != null && owner != null && step != null) {
          if (!_durableBlockSteps.contains('$sid:$owner:$step')) {
            _liveBlockText
                .putIfAbsent('$sid:$owner:t:$step', () => ValueNotifier(''))
                .value += text;
            if (!_processTailTextStarted) _appendProcessTail(text);
          }
        } else {
          // 定不了块(旧 host 无 step / 无 owner)→ 退回主输出,宁可不分层也
          // 不丢字(_enterBlockTextMode 的正常路径不会置位,这里兜底)。
          _appendMainStreamText(text);
        }
      } else {
        _appendMainStreamText(text);
      }
    }
    if (_streamBufReasoning.isNotEmpty) {
      final delta = _streamBufReasoning.toString();
      _streamBufReasoning.clear();
      // 过程尾部预览:思考 delta 与 owner/step 是否可解析无关(旧 host 也
      // 要进框);正文已开始后不再追加(框已关,过程段结束)。
      if (!_processTailTextStarted) _appendProcessTail(delta);
      final requestId = _streamRequestId ?? _liveReasoningOwner(sid ?? '');
      final turn = _streamTurn ?? _liveTurn[sid ?? ''];
      final step =
          _streamStepInt ??
          _activeReasoningStep[_reasoningStepKey(sid ?? '', requestId)];
      if (sid != null && owner != null && step != null) {
        final segmentKey = 'live-reasoning-step:$owner:$step';
        final segments = _liveReasoningSegments.putIfAbsent(
          '$sid:$owner',
          () => {},
        );
        final first = !segments.containsKey(segmentKey);
        final row = segments.putIfAbsent(
          segmentKey,
          () => WorkItem(
            key: segmentKey,
            kind: 'reasoning',
            text: '',
            seq: -1,
            step: step,
            turn: turn,
          ),
        );
        row.text += delta;
        row.turn = turn;
        // 需求 A4:文本先进块 notifier(渲染层自监听,块内独立流式);只有
        // 新段首次出现才 refold 一次建块——每 50ms tick 全量重折会把长会话
        // 的视口顶飞(旧实现每次 flush 都 _refold)。
        if (!_durableBlockSteps.contains('$sid:$owner:$step')) {
          _liveBlockText
              .putIfAbsent('$sid:$owner:r:$step', () => ValueNotifier(''))
              .value += delta;
        }
        if (first) _refold();
      }
      streamingReasoning.value = streamingReasoning.value + delta;
    }
  }

  /// live tool/call 之后进入「块内正文」模式(契约 A3/A4):已流出的正文
  /// (含未 flush 的缓冲尾巴)搬进该 step 的次级输出块——不丢字;清空主输出
  /// 流,后续 delta 由 [_flushStreamBuffer] 直接写块。stream `start` 复位。
  void _enterBlockTextMode(String? owner, int? step) {
    final sid = subscribedId.value;
    // 定不了块(旧 host 无 step / 无 owner)就不改流:正文继续走主输出气泡,
    // 定时器与缓冲原封不动——宁可少分层也不丢字。
    if (sid == null || owner == null || step == null) return;
    _streamFlushTimer?.cancel();
    _streamFlushTimer = null;
    final pending = streamingText.value + _streamBufText.toString();
    _streamBufText.clear();
    if (pending.isNotEmpty &&
        !_durableBlockSteps.contains('$sid:$owner:$step')) {
      _liveBlockText
          .putIfAbsent('$sid:$owner:t:$step', () => ValueNotifier(''))
          .value += pending;
      // 过程尾部预览:被搬进次级输出块的正文也是过程输出,继续留在框里。
      _appendProcessTail(pending);
    }
    streamingText.value = '';
    _streamTextToBlock = true;
    // 过程重新开始(后续正文属于次级输出,不再是主输出正文),框可重现。
    _processTailTextStarted = false;
  }

  /// WS died mid-session (link loss, not a user detach): raise the in-chat
  /// banner. Recovery is _onFrame's work_hello path (re-list + re-subscribe),
  /// which clears this again.
  void _onLinkDown() {
    linkDown.value = true;
    // 已连接后掉线：autoSelect 立刻探测其他已配对电脑（首连失败走
    // WorkSocket.beforeReconnect，见 _beforeWorkReconnect）。
    unawaited(_maybeAutoSelectReceiver());
  }

  /// WorkSocket 定时重连前的钩子：前两次退避先自救（避免每次断线都触发
  /// 3s×N 探测把重连拖慢），第 3 次起才尝试 autoSelect。
  Future<bool> _beforeWorkReconnect(int attempt) async {
    if (attempt < 3) return false;
    return _maybeAutoSelectReceiver();
  }

  /// 「自动选择可用连接」的工作页分支（2026-12-27 需求5）：当前 receiver
  /// 不可达时探测其他已配对电脑，命中则切 active + attach 重建 socket。
  /// 取景页有同一套逻辑（共用 LensStore.pickReachableReceiver）；15 秒冷却
  /// 防止两台都不可达时来回切换。返回 true = 已切换（本 socket 已被
  /// attach 重建，调用方不要再重连自己）。
  ///
  /// 1.3.7 修复：切网后单次探测会落空且不再重试 → 改为窗口内重试（并行探测），
  /// 并用 autoSelectStatus 给用户可见的寻找/成功/失败提示。
  DateTime? _autoSelectCooldownUntil;
  bool _autoSelecting = false;

  Future<bool> _maybeAutoSelectReceiver() async {
    final store = _store;
    if (store == null || !store.autoSelect) return false;
    if (_autoSelecting) return false;
    if (store.servers().length < 2) return false;
    final until = _autoSelectCooldownUntil;
    if (until != null && DateTime.now().isBefore(until)) return false;
    final current = store.server;
    if (current == null) return false;
    _autoSelecting = true;
    var notifiedSearching = false;
    try {
      final hit = await store.pickReachableReceiverRetrying(
        sharedLensApi.reachable,
        isCancelled: () =>
            _store != store ||
            !store.autoSelect ||
            store.server?.id != current.id ||
            (_socket?.isConnected ?? false),
        onRetryWait: () {
          if (notifiedSearching || _store != store) return;
          notifiedSearching = true;
          _setAutoSelectStatus('当前电脑不可达，正在自动寻找可用连接…');
        },
      );
      if (hit == null) {
        if (_store == store &&
            store.autoSelect &&
            store.server?.id == current.id &&
            !(_socket?.isConnected ?? false)) {
          _setAutoSelectStatus(
            '自动选择连接：未找到可用的已配对电脑',
            clearAfter: const Duration(seconds: 8),
          );
        } else if (_store == store) {
          _setAutoSelectStatus(null);
        }
        return false;
      }
      _autoSelectCooldownUntil = DateTime.now().add(const Duration(seconds: 15));
      await store.setActive(hit.id);
      attach(store); // host/port/token 变化 → 重建 socket（本实例随之 dispose）
      linkDown.value = false;
      _setAutoSelectStatus(
        '已自动切换到 ${hit.name}${hit.typeLabel != null ? ' · ${hit.typeLabel}' : ''}',
        clearAfter: const Duration(seconds: 6),
      );
      return true;
    } finally {
      _autoSelecting = false;
    }
  }

  void _syncHostRefused() {
    hostRefused.value = _socket?.hostRefused.value ?? false;
  }

  void _syncRelayBlocked() {
    relayBlocked.value = _socket?.relayBlocked.value ?? false;
  }

  /// Pull the newest tail events after a stream end / turn end / cancel, so
  /// the durable records (assistant/message, tool results, turn/end reason)
  /// land without a full snapshot reload.
  /// Set when a stream end asked the pending tail refresh to also drop the
  /// live buffers (text + reasoning, G1 双清) — later _refreshTail() callers
  /// (agent status etc.) must NOT erase this flag, they only ever add to the
  /// pending refresh.
  bool _tailClearPending = false;

  /// 1.2.3: the durable seq the tail handoff must see folded before it may
  /// drop the live buffer (stream `end`'s committed `outcome.seq` or the new
  /// host's `session_tail_done.endSeq`). Retained as the last watermark so a
  /// following session_state(running:false) can require turn/end as well.
  /// null = old host, no expectation.
  int? _pendingTailSeq;

  /// Sticky: when the trigger is「run is over」(session_state running:false /
  /// session_tail_done), hold the live buffer until the matching `turn/end`
  /// has folded too — an assistant/message alone leaves the answer under an
  /// OPEN「执行中…」group. Stream-end refreshes do NOT set this: an attempt's
  /// assistant record is already the visible answer, and multi-step turns must
  /// not hold the buffer across steps.
  bool _tailRequireTurnEnd = false;

  /// sid → newest folded durable `turn/end` seq (see _tailRequireTurnEnd).
  final Map<String, int> _lastTurnEndSeq = {};

  void _refreshTail({
    bool clearStreaming = false,
    int? expectSeq,
    bool requireTurnEnd = false,
  }) {
    if (clearStreaming) _tailClearPending = true;
    if (requireTurnEnd) _tailRequireTurnEnd = true;
    if (expectSeq != null && expectSeq >= 0) _pendingTailSeq = expectSeq;
    // debounce bursts (turn end + agent status arrive together)
    _kickDebounce?.cancel();
    _kickDebounce = Timer(
      const Duration(milliseconds: 400),
      () => _runTailRefresh(0),
    );
  }

  /// One verified tail fetch. The single-shot version used to clear the live
  /// buffer no matter what came back — when the 400ms fetch raced the durable
  /// `turn/end` (or the link hiccuped), the last answer stayed folded under
  /// 「执行中…」and the truncated live line stuck at the bottom until a full
  /// re-subscribe. Now:
  ///   attempt 0: incremental (sinceSeq = our newest folded seq)
  ///   attempt 1-2: NO sinceSeq — recovers seq holes the max-watermark skips
  ///   final: targeted re-subscribe (readSession delta = the proven "re-enter"
  ///          channel) and a last check.
  /// The live buffer is cleared only when the expected seq (or, on old hosts,
  /// whatever the fetch returned) is actually folded.
  Future<void> _runTailRefresh(int attempt) async {
    final sid = subscribedId.value;
    final clear = _tailClearPending;
    if (sid == null) {
      _pendingTailSeq = null;
      return;
    }
    if (!(_socket?.isConnected ?? false)) {
      // A dead link cannot be reconciled here; the reconnect path re-subscribes.
      if (clear) {
        _archiveLiveReasoning(_liveTurn[sid]);
        streamingText.value = '';
        streamingReasoning.value = '';
        _tailClearPending = false;
      }
      return;
    }
    final expected = _pendingTailSeq;
    final since = attempt == 0 ? _maxSeenSeq() : null;
    final data = await _request({
      'type': 'history_page',
      'sessionId': sid,
      'maxMessages': 40,
      if (since != null && since > 0) 'sinceSeq': since,
    });
    // user switched sessions while the fetch was in flight
    if (subscribedId.value != sid) return;
    if (data != null) {
      _refold();
      final folded = _seenSeqs[sid] ?? const <int>{};
      final turnEnd = _lastTurnEndSeq[sid] ?? -1;
      final satisfied =
          expected == null ||
          (folded.contains(expected) &&
              (!_tailRequireTurnEnd || turnEnd >= expected));
      if (satisfied) {
        // Keep the seq as the last handoff watermark: a following
        // session_state(running:false) reuses it to require turn/end too.
        _tailRequireTurnEnd = false;
        if (clear) {
          _archiveLiveReasoning(_liveTurn[sid]);
          streamingText.value = '';
          streamingReasoning.value = '';
        }
        _tailClearPending = false;
        return;
      }
    }
    if (attempt < 2) {
      // 900ms / 1800ms backoff, each retry drops sinceSeq
      Timer(Duration(milliseconds: 900 * (attempt + 1)), () {
        if (subscribedId.value == sid) _runTailRefresh(attempt + 1);
      });
      return;
    }
    // Last resort: the re-enter channel (subscribe delta). Its snapshot writes
    // the real durable records; after it settles, re-check the expected seq.
    _sendSubscribe(sid, since: _maxSeenSeq());
    Timer(const Duration(milliseconds: 1500), () {
      if (subscribedId.value != sid) return;
      final want = _pendingTailSeq;
      final folded = _seenSeqs[sid] ?? const <int>{};
      final turnEnd = _lastTurnEndSeq[sid] ?? -1;
      if (want == null ||
          (folded.contains(want) &&
              (!_tailRequireTurnEnd || turnEnd >= want))) {
        _tailRequireTurnEnd = false;
        if (_tailClearPending) {
          _archiveLiveReasoning(_liveTurn[sid]);
          streamingText.value = '';
          streamingReasoning.value = '';
        }
        _tailClearPending = false;
      }
      // Still missing: keep the live tail (better a duplicated-looking line
      // than a silently swallowed answer); the next turn/reconnect reconciles.
    });
  }

  /// Older-history paging cap: without it, holding "load older" grows items,
  /// _seenSeqs and every _refold pass without bound. 2000 rows is far past
  /// any sane reading session; paging just stops there.
  static const _maxRows = 2000;

  Future<void> loadOlder() async {
    final sid = subscribedId.value;
    if (sid == null || loadingOlder.value || !hasMoreHistory) return;
    if (items.value.length >= _maxRows) {
      // capped — stop paging; the UI's "已到最早记录" hint keys off this.
      // hasMoreHistory is a plain bool (no notifier): republish so the list
      // rebuilds and the hint actually shows up.
      hasMoreHistory = false;
      _publishItems();
      return;
    }
    // oldest of THIS session's seqs (per-session namespace, recheck-3): the
    // old global-min cursor was polluted by any other session's numbers
    final seen = _seenSeqs[sid];
    final oldest = (seen == null || seen.isEmpty)
        ? null
        : seen.reduce((a, b) => a < b ? a : b);
    loadingOlder.value = true;
    final data = await _request({
      'type': 'history_page',
      'sessionId': sid,
      'beforeSeq': oldest,
      'maxMessages': 60,
    });
    loadingOlder.value = false;
    if (data == null) return;
    _refold();
  }

  /// G1(B5-1·M1): 由旧 _extractChunkText 演化——上游 StreamChunk 协议里
  /// 思维链与正文天生分流（dsh-llm types.ts:496-508：'text-delta' vs
  /// 'reasoning-delta'），但两种 delta 的文本字段同名都叫 text，按字段取值
  /// 就会混淆（旧实现因此把思维链混进正文流直出）。分道规则：
  /// - 'text-delta' → 正文；
  /// - 'reasoning-delta' → 思维链（即使带 delta 字段也只认 text）；
  /// - 兼容兜底（旧宿主/mock 流，bridge.ts 的 text-delta 形状不受影响）：
  ///   chunk is String 或 Map 无 type 字段 → 正文；
  /// - 未知 type 维持 text/delta 字段兜底（宽容原则延续——block-start/end、
  ///   usage、finish 等顶层无 text/delta 字段 → 空串，与旧行为一致）。
  (String, String) _extractChunkParts(dynamic chunk) {
    if (chunk is String) return (chunk, '');
    if (chunk is Map) {
      if (chunk['type'] == 'reasoning-delta') {
        final t = chunk['text'];
        return ('', t is String ? t : '');
      }
      final t = chunk['text'] ?? chunk['delta'];
      if (t is String) return (t, '');
    }
    return ('', '');
  }

  // ── folding (events → rows) ───────────────────────────────────────────────

  void _refold() {
    final rows = <WorkItem>[];
    final toolRows = <String, WorkItem>{}; // callId → row
    // user-message identity → folded row: the SAME message reaches us as a
    // live echo (seq=-1) AND as a durable event (seq>=0); without this map
    // each occurrence folds its own bubble (the duplicate-bubble bug).
    final userRows = <String, WorkItem>{};
    // commandId → folded /command row (run pairs with done across events)
    final commandRows = <String, WorkItem>{};
    // requestId → command row folded THIS pass: a durable event and its live
    // echo (seq=-1) both arrive for the same send; the second one must reuse
    // the row instead of appending a duplicate.
    final commandRowsByRid = <String, WorkItem>{};
    // Turn folding: tool calls + intermediate narration fold into a
    // WorkTurnGroup behind a summary line. 答案口径（问题 4 之后的 0.4.0 修正）：
    // 普通回合在 turn/end 时把「所有有正文且不含工具调用块的 assistant 消息」
    // 提升为答案（带 tool-call 的文本是过程叙述，留在组内；一条纯文本都没有
    // 时回退「最后一条非空 note」，work_fold_test ④）；停在阻塞式提问
    // (ask_user_question) 的回合，额外把**与提问工具同 step** 的 assistant
    // 正文（即提问时的方案/说明，带 tool-call 块）提升到组外，避免方案被
    // 折叠头吞掉——但只限提问所在 step，回答续写后的 0.4.0 进度更新句
    // （带 tool-call）仍留在组内折叠。两种判定都只依赖 durable 事件里的
    // step（[_askSteps]），live 与冷加载/退出重进结果一致，不维护粘性内存态。
    WorkTurnGroup? current;
    final closedGroups = <WorkTurnGroup>[];
    // Loose rows folded while NO durable group was open (their turn/start
    // fell outside the paging window). Only turn-content kinds collect here;
    // user/command/system rows are never collected — they never belong
    // inside a turn. The tail below NEVER drops them: it flushes them flat
    // before the wrapper (durable open group), files them into the synthetic
    // live-turn group by their turn marker, or degrades to flat rows.
    final looseNotes = <WorkItem>[];
    final looseTools = <WorkItem>[];
    // 需求3:无 durable 组时折叠的思维链行——尾部装配三分支与 notes/tools
    // 对称处理(flush flat / 按 turn 标记归入 synthetic 组)。
    final looseReasoning = <WorkItem>[];
    // Newest workspace/changes seq seen this pass outside a durable group —
    // the synthetic group hangs it so the lazy "edited N files" card still
    // gets its line-count summary.
    int? liveChangesSeq;
    int lastKey = 0;
    String nk() => 'k${lastKey++}';
    // identities/callIds folded from DURABLE events THIS pass — their echo
    // twins (seq=-1, re-evaluated on every refold) are pure re-fold cost once
    // the durable row owns the identity, and get pruned at the end of the pass.
    final durableUserIdentities = <String>{};
    final durableToolCallIds = <String>{};
    // tool/result 的 durable 配对（与 call 分开收：call 落盘不代表结果已
    // 落盘，回声剪枝必须等结果本身到达，否则结果文本永久丢失）。
    final durableToolResultIds = <String>{};
    // Catalog-derived skill names: the ONLY way a durable user row rebuilt
    // after an App restart (no local send metadata) can still read as a skill
    // bubble. Empty until the composer has fetched the catalog.
    final skillNames = _skillCatalogNames();

    void closeGroup(WorkTurnGroup g, {String? reason, int? endTime}) {
      g.endReason = reason;
      g.endTime = endTime;
      _deriveFileEdits(g);
      _countCategories(g);
      // 答案口径（2026-11-29 真机数据修正 + 2026-12-29 0.4.0 进度更新修正）：
      // 回合内**所有**「有正文且不含工具调用块」的 assistant 消息都属于回答
      // 内容，全部提升到组外；带 tool-call 的文本是过程叙述，留在组内折叠。
      // 唯一例外：与提问工具同 step 的 assistant 正文（提问随附的方案/说明，
      // 带 tool-call）也提升——只认 ask step，不按「粘性全量提升」把回答续写
      // 后的进度句一起搬出（0.4.0 progress-updates 让每步都有进度句，旧的全量
      // 粘性逻辑会把它们全平铺成顶层气泡，即用户报的「有时不折叠」）。
      // 不再采用桌面 latestAnswer 的「只看最后一个 step」：真实长任务里模型
      // 常「先给结论（step18，9458 字）→ 调工具收尾（step19）→ 再说一句
      // 结束语（step20，170 字）」，只取最后一步会让收起态只剩结束语，真正
      // 的结论被折进过程组（手机窄屏尤其致命）。
      // 一条纯文本回答都没有的回合（纯工具步 / 异常收尾）→ 回退旧规则
      // 「最后一条非空 note」，宁可保守也不让答案气泡整条消失。
      final askSteps = _askSteps(g);
      final promoted = <WorkItem>[];
      for (final n in g.notes) {
        // 只提升 assistant 正文行；agent/error 等过程行留在组内折叠
        // （P4-④ 中断/超时回合断言「连接中断」留在组内）。
        if (n.kind != 'assistant' || n.text.trim().isEmpty) continue;
        // 无 step 的旧数据/单测若同回合有带 step 的提问行，按「未知 step」
        // 一并视作方案正文；真实 0.4.0 durable 行都带 step。
        final isAskPlan = askSteps.isNotEmpty &&
            (n.step == null || askSteps.contains(n.step));
        if (!n.hasToolCall || isAskPlan) promoted.add(n);
      }
      if (promoted.isEmpty) {
        for (final n in g.notes.reversed) {
          if (n.text.isNotEmpty) {
            promoted.add(n);
            break;
          }
        }
      }
      g.notes.removeWhere(promoted.contains);
      g.answer.addAll(promoted);
      rows.add(
        WorkItem(
          key: 'turnwrap-${g.key}',
          kind: 'turnGroup',
          group: g,
          seq: g.startSeq,
        ),
      );
      rows.addAll(promoted);
      closedGroups.add(g);
    }

    // Durable events FIRST (seq order), echoes LAST: an echo that adopts its
    // optimistic row appends at the tail (newest), never at the head — the
    // bubble stays where the viewport can see it.
    //
    // 会话隔离(2026-12-07):回声按保留集跨会话存活([_retainLiveSession])，
    // 但折叠只能吃当前订阅会话的回声。否则上一个会话残留的 tool/result
    // (其 tool/call 回声已被 durable 剪枝、配不上对)会在本会话落成
    // `(result)` 孤儿行，平铺在时间线尾部——冷会话里凭空多出一串工具结果。
    // 无会话标记的回声(旧路径/测试注入)按当前会话放行，维持旧行为。
    final echoSession = subscribedId.value;
    // PTC 嵌套子调用计数（旧 host 兼容）：新 host 已过滤 tool/ptc-dispatch* 事件
    // 并在 root tool/call 的 data.ptcCount 里注入；旧 host 的 snapshot 里仍有
    // 原始事件，按 rootCallId 数出次数回填给 root 工具行。
    final ptcCounts = <String, int>{};
    for (final ev in _pendingEvents) {
      if (ev['type']?.toString() == 'tool/ptc-dispatch-start') {
        final d = ev['data'];
        if (d is Map) {
          final root = d['rootCallId']?.toString();
          if (root != null && root.isNotEmpty) {
            ptcCounts[root] = (ptcCounts[root] ?? 0) + 1;
          }
        }
      }
    }
    final currentEchoes = <Map<String, dynamic>>[
      for (final e in _pendingEchoes)
        if (e['_echoSessionId'] == null || e['_echoSessionId'] == echoSession) e,
    ];
    for (final ev in [..._pendingEvents, ...currentEchoes]) {
      final type = ev['type']?.toString() ?? '';
      final data = ev['data'];
      final map = data is Map<String, dynamic> ? data : null;
      final seq = (ev['seq'] as num?)?.toInt() ?? -1;
      final evTime = (ev['time'] as num?)?.toInt();
      switch (type) {
        case 'user/message':
        case 'agent/inbox/inserted':
          {
            // live echoes carry {message:{…}}; durable events are flattened
            final msg = (map?['message'] as Map<String, dynamic>?) ?? map;
            final source = msg?['source'];
            final sourceKind = source is Map
                ? source['kind']?.toString()
                : null;
            // Prompt injections and synthetic context events are dropped completely
            // to keep mobile bandwidth low and the chat clean
            if (sourceKind != null && sourceKind != 'user') {
              break;
            }
            // real user message: fold ONCE per identity
            final identity = _userIdentity(msg);
            WorkItem? row = identity != null ? userRows[identity] : null;
            if (row == null) {
              final rpcId = _sourceRpcId(msg);
              final meta = rpcId != null ? _clientSends[rpcId] : null;
              final pending = rpcId != null ? _pendingRows.remove(rpcId) : null;
              if (rpcId != null) _uncertainPromptSends.remove(rpcId);
              if (pending != null) {
                row = pending..sendState = 'delivered';
                // asPrompt-only skill sends (older composer) carry no explicit
                // slashKind; the catalog can still type the bubble correctly.
                row.slashKind ??= _skillSlashKindForText(row.text, skillNames);
                // Durable seq upgrade: the adopted object is what this pass
                // renders; later passes rebuild the row from the event and use
                // [_clientSends] below to keep group/skill identity.
                if (seq >= 0) row.seq = seq;
                // Adopt branch: this row still holds the REAL bytes this phone
                // sent. The durable event is the first place the attachment ids
                // appear, so this single instant is the only one where bytes and
                // ids coexist — bind them here and persist the pixels, then the
                // row survives every later refold, restart and cache hydration.
                _bindDurableAttachments(row, msg);
                // free the per-send byte map or it pins ~1.2MB per image until detach
                if (rpcId != null) _sentImageBytes.remove(rpcId);
              } else {
                final parts = _messageParts(msg);
                if (parts.$1.isEmpty && parts.$2.isEmpty && parts.$3.isEmpty) {
                  break; // empty user part (retry marker) — skip
                }
                final rowText = parts.$1.join('\n');
                row = WorkItem(
                  key: nk(),
                  kind: 'user',
                  text: rowText,
                  images: parts.$2,
                  files: parts.$3,
                  seq: seq,
                  sendState: 'delivered',
                  // A local send's durable echo must keep the split-send identity
                  // it was created with (skill bubble / command+body block) even
                  // though the optimistic object is gone by now. Without local
                  // metadata (restart / cache hydration) an exact leading
                  // `/skill-name` token is still recovered from the catalog.
                  requestId: rpcId,
                  slashKind:
                      meta?.slashKind ??
                      _skillSlashKindForText(rowText, skillNames),
                  clientGroupId: meta?.groupId,
                  clientOrdinal: meta?.ordinal,
                );
                // this phone sent those images (but the echo got here first):
                // restore the real thumbnails, then bind their durable ids.
                final sent = rpcId != null
                    ? _sentImageBytes.remove(rpcId)
                    : null;
                if (sent != null && row.images.length == sent.length) {
                  row.images = sent;
                }
                _bindDurableAttachments(row, msg);
              }
              if (identity != null) userRows[identity] = row;
              if (identity != null && seq >= 0) {
                durableUserIdentities.add(identity);
              }
              rows.add(row);
            } else if (seq >= 0) {
              row.seq = seq; // later durable occurrence upgrades the echo row
              if (identity != null) durableUserIdentities.add(identity);
            }
            break;
          }
        case 'command/run':
          {
            // durable journal event written by the host's CommandRuntime when a
            // /command executes (the phone's own optimistic row settles via the
            // send ack instead — these rows only appear on snapshot rebuilds)
            final cid = _nonEmptyId(map?['commandId']);
            final rid = _eventRequestId(map);
            final name = map?['name']?.toString() ?? '';
            if (name.isEmpty) break;
            // ack may deliver commandId late; an empty id must never pair two
            // different runs, so only non-empty ids hit the maps
            if (cid != null && commandRows.containsKey(cid)) {
              break; // duplicate echo
            }
            if (rid != null && commandRowsByRid.containsKey(rid)) {
              break; // echo twin
            }
            // identity-less run (no commandId, no requestId): the durable seq is
            // the only stable key, so an already-folded run of this seq must not
            // append a twin on the next refold
            if (cid == null &&
                rid == null &&
                seq >= 0 &&
                rows.any((r) => r.kind == 'command' && r.seq == seq)) {
              break;
            }
            // The optimistic row to adopt: same requestId first (the reliable
            // identity when the host omits commandId), then a row already settled
            // by its ack carrying this commandId, then a single unambiguous
            // same-session command row of the same name (old hosts).
            WorkItem? twin = rid != null ? _pendingRows[rid] : null;
            if (twin != null &&
                (twin.kind != 'command' ||
                    (twin.sessionKey != null &&
                        twin.sessionKey != subscribedId.value))) {
              twin = null;
            }
            if (twin == null && cid != null) {
              for (final p in _pendingRows.values) {
                if (p.kind == 'command' &&
                    p.commandId == cid &&
                    (p.sessionKey == null ||
                        p.sessionKey == subscribedId.value)) {
                  twin = p;
                  break;
                }
              }
            }
            if (twin == null) {
              // Last resort (host minted a commandId that its ack reported as
              // empty, or an old host omits both ids): only an UNAMBIGUOUS
              // same-session pending row of the same command name may be
              // adopted. A row already folded by a previous pass is still the
              // right twin for THIS run event — re-adopting it keeps the
              // durable position stable instead of minting a duplicate.
              final sameName = _pendingRows.values
                  .where(
                    (p) =>
                        p.kind == 'command' &&
                        p.commandName == name &&
                        (p.sessionKey == null ||
                            p.sessionKey == subscribedId.value),
                  )
                  .toList();
              if (sameName.length == 1) {
                twin = sameName.single;
              } else if (sameName.length > 1) {
                final fresh = sameName
                    .where(
                      (p) =>
                          p.requestId == null ||
                          !_clientCommandFolded.contains(p.requestId),
                    )
                    .toList();
                if (fresh.length == 1) twin = fresh.single;
              }
            }
            if (twin == null) {
              // 第四级兜底(2026-12-12 别名修复):上面的同名匹配对别名必然
              // 失败——用户手输 /压缩 时乐观行 commandName='压缩',而 journal
              // 的 command/run 记的是规范名 'compact'(host 内置命令 token 映射);
              // 这条 durable 事件不带 requestId,ack 又还没到(没有 commandId)。
              // 压缩期间回前台(kick → 增量订阅)就会把它带回来,旧逻辑因此
              // 另起一行,时间线上出现两条命令气泡(一条 /compact、一条
              // /压缩 发送中)。
              //
              // 手机侧命令目录不一定带别名(旧 host / 冷会话),所以不靠别名表,
              // 改用唯一性:同会话、仍在发送中、尚未被任何 run 收养过的命令
              // 乐观行**恰好一条**时,认定就是它。有多条时不猜——退回新建一行,
              // 至多保留「少合并一次」的旧表现,绝不会把两个不同的命令并成一条。
              final unfolded = _pendingRows.values
                  .where(
                    (p) =>
                        p.kind == 'command' &&
                        p.sendState == 'sending' &&
                        (p.sessionKey == null ||
                            p.sessionKey == subscribedId.value) &&
                        (p.requestId == null ||
                            !_clientCommandFolded.contains(p.requestId)),
                  )
                  .toList();
              if (unfolded.length == 1) twin = unfolded.single;
            }
            WorkItem row;
            if (twin != null) {
              // adopt IN PLACE: keep the optimistic key (row identity is stable)
              // and the object itself, so a later ack can still settle the
              // outcome on the row the list is rendering.
              row = twin;
              if (seq >= 0) row.seq = seq;
              row.sendState = 'delivered';
              row.commandName = name;
              if (cid != null) row.commandId = cid;
              row.commandArgs ??= map?['args']?.toString();
              row.requestId ??= rid;
              row.slashKind ??= 'command';
              final key = row.requestId ?? rid;
              if (key != null) _clientCommandFolded.add(key);
            } else {
              final meta = rid != null ? _clientSends[rid] : null;
              row = WorkItem(
                key: cid != null ? 'cmd-$cid' : nk(),
                kind: 'command',
                text: '/$name',
                commandName: name,
                commandId: cid,
                commandArgs: map?['args']?.toString(),
                seq: seq,
                sendState: 'delivered',
                requestId: rid,
                slashKind: meta?.slashKind ?? 'command',
                clientGroupId: meta?.groupId,
                clientOrdinal: meta?.ordinal,
              );
            }
            if (cid != null) commandRows[cid] = row;
            // the ack may have supplied the commandId before the journal event;
            // register it too so a later command/done (which only carries the
            // commandId) still pairs with this adopted row
            final rowCid = row.commandId;
            if (rowCid != null && rowCid.isNotEmpty) commandRows[rowCid] = row;
            if (rid != null) commandRowsByRid[rid] = row;
            if (row.requestId != null) commandRowsByRid[row.requestId!] = row;
            // the same adopted object must not be appended twice in one pass
            // (durable event + live echo of the same identity-less run)
            if (!rows.any((r) => identical(r, row))) rows.add(row);
            break;
          }
        case 'command/done':
          {
            final cid = _nonEmptyId(map?['commandId']);
            final rid = _eventRequestId(map);
            WorkItem? row = cid != null ? commandRows[cid] : null;
            row ??= rid != null ? commandRowsByRid[rid] : null;
            if (row == null && rid != null) {
              // done in a later pass than its run: the run row already lives in
              // the rebuilt list — pair it through the requestId it kept.
              for (var i = rows.length - 1; i >= 0; i--) {
                final r = rows[i];
                if (r.kind == 'command' && r.requestId == rid) {
                  row = r;
                  break;
                }
              }
            }
            final text = map?['text']?.toString();
            // compact 的可辨识落点：成功态气泡本会只显示 host 原文或兜底的
            // 「已执行」，压缩是否生效无从辨认 —— 命令名为 compact 时给文案
            // 带「已压缩对话」字样。名字优先取 run 行的 commandName（实测字段），
            // done-without-run 时退而探测 done 事件的 name（形状未实测，缺了
            // 就维持原样，绝不 throw）。
            final name = row?.commandName ?? map?['name']?.toString() ?? '';
            // 只有成功结束的 /compact 才是压缩边界:失败的 compact（参数错误、
            // 摘要失败）同样走 command/done，若也追加「已压缩对话」，定位条
            // 的压缩起点会把根本未压缩的历史裁掉。
            final suffix =
                name == 'compact' && map?['kind']?.toString() == 'success'
                ? '已压缩对话'
                : null;
            String withSuffix(String? base) {
              if (suffix == null) return base ?? '';
              if (base == null || base.isEmpty) return suffix;
              return base.contains(suffix) ? base : '$base · $suffix';
            }

            if (row != null) {
              row.commandKind = map?['kind']?.toString();
              if (text != null && text.isNotEmpty) row.commandText = text;
              if (suffix != null) row.commandText = withSuffix(row.commandText);
            } else {
              // done without its run (paging window clipped it) — still show it
              rows.add(
                WorkItem(
                  key: cid != null ? 'cmd-$cid' : nk(),
                  kind: 'command',
                  text: '/${cid ?? '命令'}',
                  commandId: cid,
                  commandKind: map?['kind']?.toString(),
                  commandText: text != null || suffix != null
                      ? withSuffix(text)
                      : null,
                  seq: seq,
                  sendState: 'delivered',
                  requestId: rid,
                  slashKind: 'command',
                ),
              );
            }
            break;
          }
        case 'system/message':
        case 'developer/message':
          // System/developer prompt injections dropped
          break;
        case 'turn/start':
          {
            final turn = (map?['turn'] as num?)?.toInt();
            current = WorkTurnGroup(
              key: turn != null ? 't$turn' : 't$seq',
              startSeq: seq,
              turn: turn,
              startTime: evTime,
            );
            break;
          }
        case 'assistant/message':
          {
            final msg = map?['message'] as Map<String, dynamic>?;
            final text = _messageText(msg);
            // 答案口径只需要一条信息：content 是否含工具调用块。带 tool-call
            // 的文本是过程叙述（"我这就去查…"），不是回答内容。
            final step = (map?['step'] as num?)?.toInt();
            final hasToolCall = _hasToolCallBlock(msg);
            // 需求3:思维链双路——reasoning 块非空即建行(current 归组 / 无组入
            // looseReasoning),永不进 notes/answer(纯思考回合不吞行、不提升)。
            final blocks = _reasoningBlocks(msg);
            if (blocks.isNotEmpty) {
              final rrow = WorkItem(
                key: nk(),
                kind: 'reasoning',
                text: blocks.join('\n'),
                seq: seq,
                // 需求 A4:思维链行与正文同 step——块分层按 step 归并,缺了它
                // durable 思考链就落不进对应的「次级思考链与工具链」块。
                step: step,
                turn: (map?['turn'] as num?)?.toInt(),
              );
              if (current != null) {
                current.reasoningRows.add(rrow);
              } else {
                looseReasoning.add(rrow);
              }
            }
            if (text.isNotEmpty) {
              final row = WorkItem(
                key: nk(),
                kind: 'assistant',
                text: text,
                seq: seq,
                interrupted: map?['interrupted'] == true,
                usage: _usageText(map?['usage']),
                step: step,
                hasToolCall: hasToolCall,
                turn: (map?['turn'] as num?)?.toInt(),
              );
              if (current != null) {
                current.notes.add(
                  row,
                ); // promoted to the exposed answer at turn/end
                // 问题 4：组内最新一条是正文行（不是工具行）→ 不构成「提问/工具
                // 结尾」，普通回合不当场提升。
                current.trailerIsTool = false;
              } else {
                looseNotes.add(row);
              }
            }
            break;
          }
        case 'tool/call':
          {
            final callId = map?['callId']?.toString() ?? '';
            // 旧 host（≤1.2.5）仍把 PTC 嵌套子调用（callId 形如 `<root>:ptc:N`）
            // 当独立 tool/call 回声推送；durable 里没有对应 tool/call（只有
            // tool/ptc-dispatch 事件），剪枝配不上对 → 回合结束后平铺在主回答
            // 后面。直接跳过：子调用明细折叠在 root 的 cua_run_code 行里。
            if (seq < 0 && callId.contains(':ptc:')) break;
            // Live echo (seq<0) whose durable twin already folded this pass
            // (tail refresh lands while _pendingEchoes still holds the
            // pre-execute copies): skip, or the call renders twice — folded
            // inside its group AND exposed after the answer. Mirrors the
            // commandRows.containsKey / userRows identity checks. Live echoes
            // still build exposed running-detail rows: no durable tool/call
            // exists yet while the turn is live, so the map has no twin to hit.
            if (seq < 0 && callId.isNotEmpty && toolRows.containsKey(callId)) {
              break;
            }
            final row = WorkItem(
              key: nk(),
              kind: 'tool',
              toolName: map?['name']?.toString() ?? 'tool',
              // 只有 tool 行携带 callId（界面不读、不参与布局）：留给折叠域把
              // 工具行与后续结果/卡片配对。
              callId: callId.isEmpty ? null : callId,
              argsText: _toolArgsText(
                map?['name']?.toString() ?? '',
                map?['arguments'],
              ),
              seq: seq,
              // 需求 A4:工具行带 step 才能与同 step 的思考链归并成一个过程块。
              // live 回声(seq<0)缺 step 时取当前 stream 的 step——start 帧没带
              // step 的旧 host 也能落到正确的块。
              step:
                  (map?['step'] as num?)?.toInt() ??
                  (seq < 0 ? _streamStepInt : null),
              turn:
                  (map?['turn'] as num?)?.toInt() ??
                  (seq < 0 && current != null ? current.turn : null),
              toolPath: _mutationPath(
                map?['name']?.toString() ?? '',
                map?['arguments'],
              ),
              ptcCount:
                  (map?['ptcCount'] as num?)?.toInt() ?? ptcCounts[callId],
            );
            toolRows[callId] = row;
            if (seq >= 0 && callId.isNotEmpty) durableToolCallIds.add(callId);
            if (seq < 0) {
              // Live tool echo: this step's narration is over — remember the
              // step so the block layer can mint a synthetic secondary block,
              // and move the text stream out of the main answer.
              final owner = _liveOwnerForTool(current);
              if (owner != null && row.step != null) {
                _processStepKeys.add(
                  '${subscribedId.value ?? ''}:$owner:${row.step}',
                );
              }
              _enterBlockTextMode(owner, row.step);
            }
            if (current != null) {
              current.toolRows.add(row);
              // 问题 4：组内最新一条是工具行——ask 工具以本次调用结尾即「提问
              // 阻塞」，回合在卡片待答期间不会有 turn/end。
              current.trailerIsTool = true;
            } else {
              looseTools.add(row);
            }
            break;
          }
        case 'tool/result':
          {
            final msg = map?['message'];
            // the pairing id lives at data.callId on some hosts, but the real
            // dsh shape carries it inside the result message:
            // message.source.callId == message.toolCallId == the call's callId
            String? callId = map?['callId']?.toString();
            if (callId == null || callId.isEmpty) {
              callId = msg is Map
                  ? (msg['source'] is Map
                        ? msg['source']['callId']?.toString()
                        : null)
                  : null;
            }
            if (callId == null || callId.isEmpty) {
              callId = msg is Map ? msg['toolCallId']?.toString() : null;
            }
            if (seq < 0 && callId != null && callId.contains(':ptc:')) break;
            if (seq >= 0 && callId != null && callId.isNotEmpty) {
              durableToolResultIds.add(callId);
            }
            // Live echo whose durable twin folded THIS pass (durable events
            // always precede echoes): the durable record is authoritative —
            // letting the echo through would overwrite it with the live text
            // until the next refold. Mirrors the tool/call skip above.
            if (seq < 0 &&
                callId != null &&
                callId.isNotEmpty &&
                durableToolResultIds.contains(callId)) {
              break;
            }
            final row = (callId != null && callId.isNotEmpty)
                ? toolRows[callId]
                : null;
            final mt = _messageText(msg);
            final resultText = mt.isNotEmpty ? mt : _prettyJson(msg);
            final failed =
                map?['error'] != null || (msg is Map && msg['isError'] == true);
            if (row != null) {
              row.toolOk = !failed;
              row.resultText = resultText;
              row.ptcCount ??= (map?['ptcCount'] as num?)?.toInt();
              // 1.4.0: remember the tool/result event's durable seq so a
              // within-session `tool-result` search hit can resolve to this
              // call row.
              if (seq >= 0) row.resultSeq = seq;
              // 需求 A4:结果帧带 step,回填调用行(调用帧缺 step 时补上,
              // 已有非空 step 不覆盖——同一调用不会跨 step)。
              row.step ??= (map?['step'] as num?)?.toInt();
              // 结果落到本回合已有的工具行 = 组内最新一条仍是工具行。只认
              // current 自己的行：上一回合（已闭合）的结果不得翻转本回合标记。
              if (current != null && current.toolRows.contains(row)) {
                current.trailerIsTool = true;
              }
            } else if (current != null) {
              // orphan result inside an active turn (its call fell outside the
              // paging window) — fold it like a call so the detail stays coherent
              current.toolRows.add(
                WorkItem(
                  key: nk(),
                  kind: 'tool',
                  toolName: '(result)',
                  callId: (callId != null && callId.isNotEmpty) ? callId : null,
                  resultText: resultText,
                  toolOk: !failed,
                  seq: seq,
                  step: (map?['step'] as num?)?.toInt(),
                  turn: (map?['turn'] as num?)?.toInt(),
                ),
              );
              current.trailerIsTool = true;
            } else {
              looseTools.add(
                WorkItem(
                  key: nk(),
                  kind: 'tool',
                  toolName: '(result)',
                  callId: (callId != null && callId.isNotEmpty) ? callId : null,
                  resultText: resultText,
                  toolOk: !failed,
                  seq: seq,
                  step: (map?['step'] as num?)?.toInt(),
                ),
              );
            }
            break;
          }
        case 'workspace/changes':
          {
            // per-turn mutation announcement: just the seq (line counts come
            // from the host's summary service, fetched lazily by the card)
            if (current != null) current.changesSeq = seq;
            // newest this pass, recorded regardless of a durable group: the
            // synthetic live-turn group hangs it too (V1 P10) so its header
            // keeps the +X -Y summary while its turn/start stays out of window
            liveChangesSeq = seq;
            break;
          }
        case 'turn/end':
          {
            final reason = map?['reason'];
            final kind = reason is Map
                ? (reason['kind']?.toString() ?? reason.toString())
                : reason?.toString();
            lastTurnEnd.value = kind;
            final g = current;
            current =
                null; // a duplicate turn/end lands with current==null: no-op
            if (g != null) {
              closeGroup(g, reason: kind, endTime: evTime);
            }
            // the durable end retires the live-turn marker (journal turn/end
            // carries data.turn) — a stale marker must never resurrect a
            // finished turn behind _refold's closedGroups guard
            final endTurn = (map?['turn'] as num?)?.toInt();
            final sid = subscribedId.value ?? '';
            if (seq >= 0) _lastTurnEndSeq[sid] = seq;
            if (endTurn != null && _liveTurn[sid] == endTurn) {
              _liveTurn.remove(sid);
            }
            // 需求3:回合定稿即退役该 turn 的 live 思维链归档——journal 里该回合
            // 的 reasoning 要么已折叠(reasoningRows 非空,归档段本就被防重复跳过)
            // 要么缺失(live 段随回合结束一并丢弃,见 _archiveLiveReasoningInto)。
            if (endTurn != null) _liveReasoningByTurn.remove('$sid:t$endTurn');
            break;
          }
        case 'agent/error':
          {
            // 回声归属(2026-12-11):agent/error 只有 live 回声(seq<0),host
            // 以 data.turn 标记所属回合,没有 durable 双胞胎——每趟 refold 都
            // 会重放它。必须把它折回自己的回合组:回合进行中进 current,已
            // 闭合去 closedGroups 找;组已不在分页窗口就直接丢弃,绝不落
            // looseNotes,否则每轮结束后它都会平铺到时间线尾部,在输入框
            // 上方显示成一条「错误」工具行。
            final errTurn = (map?['turn'] as num?)?.toInt();
            final row = WorkItem(
              key: nk(),
              kind: 'tool',
              toolName: '错误',
              toolOk: false,
              resultText: map?['error']?.toString() ?? '模型调用出错',
              seq: seq,
              turn: errTurn,
            );
            if (current != null &&
                (errTurn == null ||
                    current.turn == null ||
                    current.turn == errTurn)) {
              current.notes.add(row..text = row.resultText ?? '');
              // 错误行按正文 note 渲染（不是工具行）→ 不构成工具结尾
              current.trailerIsTool = false;
            } else if (errTurn != null) {
              WorkTurnGroup? closed;
              for (final cg in closedGroups) {
                if (cg.turn == errTurn) {
                  closed = cg;
                  break;
                }
              }
              if (closed != null) {
                // 回合已在本趟 refold 内闭合:错误明细仍折进该回合组,
                // 收起态不可见,展开可见。
                closed.notes.add(row..text = row.resultText ?? '');
                closed.trailerIsTool = false;
              } else if (errTurn == _liveTurn[subscribedId.value ?? '']) {
                // 本回合 live、durable turn/start 尚未折进来:沿用旧行为,
                // 由尾部合成组(按 turn 标记)接住。
                looseNotes.add(row..text = row.resultText ?? '');
              }
              // else:该回合的 turn/start 已不在分页窗口——丢弃。宁可丢失
              // 细节,也不让历史错误平铺到时间线尾部(组头/lastTurnEnd 仍
              // 能表达该回合异常)。
            } else {
              // 老 host 不带 turn:无法归属,保持旧行为(looseNotes),
              // 避免误丢 live 错误。text is filled: loose rows join a group
              // whose notes render item.text (flat _ToolRow rendering reads
              // resultText, unaffected).
              looseNotes.add(row..text = row.resultText ?? '');
            }
            break;
          }
        case 'session/title':
          final sid = subscribedId.value;
          if (sid != null && map?['title'] != null) {
            for (final s in sessions.value) {
              if (s.sessionId == sid) s.title = map!['title']?.toString();
            }
            sessions.value = [...sessions.value];
          }
          break;
        case 'assistant/attempt':
          {
            // 需求3:形状同 assistant/message(有 data.message.content 就走同一
            // helper)——reasoning/text 双路折叠,纯思考 attempt 不再整条被吞
            // (旧实现该事件落 default 全部丢弃)。interrupted/usage 字段缺失时
            // 宽容读取(形状未实测,缺省即默认)。
            final msg = map?['message'] as Map<String, dynamic>?;
            final text = _messageText(msg);
            // 与 assistant/message 同口径：attempt 也带 step / content 块，
            // 纯文本 attempt 与正式消息一样属于回答内容。
            final step = (map?['step'] as num?)?.toInt();
            final hasToolCall = _hasToolCallBlock(msg);
            final blocks = _reasoningBlocks(msg);
            if (blocks.isNotEmpty) {
              final rrow = WorkItem(
                key: nk(),
                kind: 'reasoning',
                text: blocks.join('\n'),
                seq: seq,
                // 与 assistant/message 同口径：attempt 的思维链也带 step,供
                // 块分层归并(否则 durable attempt 思考链会退到无 step 块)。
                step: step,
                turn: (map?['turn'] as num?)?.toInt(),
              );
              if (current != null) {
                current.reasoningRows.add(rrow);
              } else {
                looseReasoning.add(rrow);
              }
            }
            if (text.isNotEmpty) {
              final row = WorkItem(
                key: nk(),
                kind: 'assistant',
                text: text,
                seq: seq,
                interrupted: map?['interrupted'] == true,
                usage: _usageText(map?['usage']),
                step: step,
                hasToolCall: hasToolCall,
                turn: (map?['turn'] as num?)?.toInt(),
              );
              if (current != null) {
                current.notes.add(row);
                current.trailerIsTool = false;
              } else {
                looseNotes.add(row);
              }
            }
            break;
          }
        default:
          break; // compaction, sandbox, job/* … stay invisible for now
      }
    }

    // Tail assembly, three shapes. Loose rows (turn-content rows folded
    // while NO durable group was open — e.g. the previous turn's tail when
    // its start AND end both fell outside the paging window) must NEVER be
    // dropped: branches 1 and 2 both flush them flat BEFORE the wrapper.
    // Flat flush order is notes first then tools — a readability layout,
    // NOT the old per-event time order (the collector holds rows in two
    // lists, so the interleaving is unrecoverable here).
    // 1) durable OPEN group (turn/start landed, turn/end not yet): flush
    //    the loose rows, then emit the wrapper — every echo re-folds from
    //    scratch, so the header counts grow live with each tool call. NOT
    //    closeGroup(): no endReason/endTime, no closedGroups entry. 问题 4:
    //    这里必须补 _promoteAskPlan——回合卡在 ask_user_question 上时 turn/end
    //    不会到达，不提升与提问同 step 的方案正文就会一直留在折叠头里。
    // 2) NO durable group but a live turn is streaming (its turn/start fell
    //    outside the paging window): synthesize one from the loose rows.
    //    Rows carrying a DIFFERENT turn number (previous turn's tail) flush
    //    flat instead of being misfiled under this group's header; rows
    //    without a turn marker (echoes rarely carry one) follow the live
    //    window. Key is the same `t<turn>` the durable turn/start would
    //    mint, so an expand override carries across the synthetic→durable
    //    handoff. The closedGroups guard stops an ALREADY-ENDED turn (its
    //    turn/end arrived while its start stayed clipped) from resurrecting;
    //    once the durable end lands it retires on the next refold. The
    //    synthetic group never calls closeGroup and never enters
    //    closedGroups.
    // 3) neither (no live-turn marker, e.g. a snapshot-only view): flat
    //    tail rows — notes first then tools, same readability layout.
    final g = current;
    final liveTurn = _liveTurn[subscribedId.value ?? ''];
    bool belongsToSynth(WorkItem r) => r.turn == null || r.turn == liveTurn;
    if (g != null) {
      // 需求3:durable journal 缺本回合 reasoning 时,live 归档段兜底并入。
      _archiveLiveReasoningInto(g);
      rows
        ..addAll(looseReasoning)
        ..addAll(looseNotes)
        ..addAll(looseTools);
      _deriveFileEdits(g);
      _countCategories(g);
      rows.add(
        WorkItem(
          key: 'turnwrap-${g.key}',
          kind: 'turnGroup',
          group: g,
          seq: g.startSeq,
        ),
      );
      // 问题 4 主症状修复点：open 回合（提问待答）也把提问 step 的方案正文
      // 提升到组外——提升行按 items 顺序排在折叠头之后，界面沿用
      // _AssistantBubble；新 step 的进度句不匹配 ask step，留在组内折叠。
      _promoteAskPlan(g);
      if (g.answer.isNotEmpty) rows.addAll(g.answer);
    } else if (liveTurn != null &&
        !closedGroups.any((cg) => cg.turn == liveTurn)) {
      rows
        ..addAll(looseReasoning.where((r) => !belongsToSynth(r)))
        ..addAll(looseNotes.where((r) => !belongsToSynth(r)))
        ..addAll(looseTools.where((r) => !belongsToSynth(r)));
      final synth = WorkTurnGroup(
        key: 't$liveTurn',
        startSeq: -1,
        turn: liveTurn,
        startTime: DateTime.now().millisecondsSinceEpoch,
      );
      // 需求3:合成组同样吃 live 归档兜底(其 turn/start 落在分页窗口外,
      // journal 里 assistant/message 大概率同样缺位)。
      _archiveLiveReasoningInto(synth);
      synth
        ..reasoningRows.addAll(looseReasoning.where(belongsToSynth))
        ..notes.addAll(looseNotes.where(belongsToSynth))
        ..toolRows.addAll(looseTools.where(belongsToSynth))
        ..changesSeq = liveChangesSeq;
      _deriveFileEdits(synth);
      _countCategories(synth);
      rows.add(
        WorkItem(
          key: 'turnwrap-${synth.key}',
          kind: 'turnGroup',
          group: synth,
          seq: synth.startSeq,
        ),
      );
      // 同为提问待答的承载形态（turn/start 落在分页窗口外）：合成组也要
      // 提升提问 step 的方案正文，否则方案被折叠头吞掉。
      _promoteAskPlan(synth);
      if (synth.answer.isNotEmpty) rows.addAll(synth.answer);
    } else {
      // No durable group and no live turn: a tool echo can still beat the
      // stream start (tools/pre-execute has no turn on the wire). Attach those
      // live rows to the newest local process group so the FIRST tool call is
      // folded too; durable orphan rows from older turns stay flat.
      final liveProcess = _pendingProcessGroups.values.isEmpty
          ? null
          : _pendingProcessGroups.values.last;
      final liveTools = <WorkItem>[];
      final flatTools = <WorkItem>[];
      for (final row in looseTools) {
        if (liveProcess != null && (row.seq ?? -1) < 0) {
          liveTools.add(row);
        } else {
          flatTools.add(row);
        }
      }
      if (liveProcess != null && liveTools.isNotEmpty) {
        liveProcess.toolRows.addAll(liveTools);
        liveProcess.placeholder = false;
        _countCategories(liveProcess);
      }
      rows
        ..addAll(looseReasoning)
        ..addAll(looseNotes)
        ..addAll(flatTools);
    }

    // Still-unconfirmed optimistic rows. Legacy ungrouped rows keep queue
    // semantics at the bottom (newest = list tail = visual bottom of the
    // reverse ListView). Rows carrying a clientGroupId are a split send (bare
    // /command + trailing body, skill prompt): their order is fixed by
    // (clientOrdinal, local send order), never by ack arrival, and the block
    // is anchored next to the durable rows of the SAME local send — a
    // command's ack/journal can land after the body it precedes, and blindly
    // appending put the command BELOW its own body.
    final currentSid = subscribedId.value;
    final pendingGroups = <String, List<WorkItem>>{};
    final ungroupedPending = <WorkItem>[];
    for (final row in _pendingRows.values) {
      if (row.sessionKey != null &&
          currentSid != null &&
          row.sessionKey != currentSid) {
        continue;
      }
      // A queued optimistic row belongs to the pending-queue UI, not to the
      // timeline — showing it here is exactly the "already sent" illusion the
      // queue protocol fixes. A FAILED row stays visible (retry affordance).
      if (_clientSends[row.requestId]?.placement == 'queued' &&
          row.sendState != 'failed') {
        continue;
      }
      if (row.kind == 'command') {
        // command/run already placed this row in the durable timeline (same
        // object, same key) — folding it again at the tail would duplicate it.
        // The marker only holds while the durable row is really present this
        // pass: a re-subscribe can rebuild from a paging window that clipped
        // the run event, and the command must then fall back to the tail
        // instead of vanishing.
        final rid = row.requestId;
        if (rid != null && _clientCommandFolded.contains(rid)) {
          final present = rows.any(
            (r) =>
                r.kind == 'command' &&
                (r.requestId == rid ||
                    (row.commandId != null && r.commandId == row.commandId)),
          );
          if (present) continue;
          _clientCommandFolded.remove(rid);
        }
        // a command row settled by its ack carrying a commandId must not
        // duplicate the journal row the same command produced on a snapshot
        // rebuild — the journal row folds into rows first
        if (row.commandId != null &&
            row.commandId!.isNotEmpty &&
            rows.any(
              (r) =>
                  r != row &&
                  r.kind == 'command' &&
                  r.commandId == row.commandId,
            )) {
          continue;
        }
      }
      final gid = row.clientGroupId;
      if (gid != null && gid.isNotEmpty) {
        pendingGroups.putIfAbsent(gid, () => []).add(row);
      } else {
        ungroupedPending.add(row);
      }
    }
    if (pendingGroups.isEmpty) {
      rows.addAll(ungroupedPending);
    } else {
      // Local send order comes from the requestId bookkeeping, NOT from the
      // pending map / ack order. Null = a row we did not send (history / other
      // device); it sorts as "oldest" and never forces an insertion point.
      int? sendOrderOf(WorkItem r) =>
          r.requestId != null ? _clientSends[r.requestId]?.seq : null;
      final insertIndex = <WorkItem, int>{};
      var pendingIdx = 0;
      for (final r in _pendingRows.values) {
        insertIndex[r] = pendingIdx++;
      }
      final orderedGroups = <MapEntry<String, List<WorkItem>>>[];
      for (final entry in pendingGroups.entries) {
        entry.value.sort((a, b) {
          final oa = a.clientOrdinal;
          final ob = b.clientOrdinal;
          if (oa != ob) {
            if (oa == null) return 1;
            if (ob == null) return -1;
            return oa.compareTo(ob);
          }
          final sa = sendOrderOf(a) ?? (1 << 30);
          final sb = sendOrderOf(b) ?? (1 << 30);
          if (sa != sb) return sa.compareTo(sb);
          // Dart's sort is not stable; keep the insertion order as a final
          // tie-break so identical input always folds byte-identically.
          return (insertIndex[a] ?? 0).compareTo(insertIndex[b] ?? 0);
        });
        orderedGroups.add(entry);
      }
      int groupEarliest(List<WorkItem> g) {
        var m = 1 << 30;
        for (final r in g) {
          final o = sendOrderOf(r);
          if (o != null && o < m) m = o;
        }
        return m;
      }

      orderedGroups.sort((a, b) {
        final ea = groupEarliest(a.value);
        final eb = groupEarliest(b.value);
        if (ea != eb) return ea.compareTo(eb);
        return a.key.compareTo(b.key); // deterministic tie-break
      });
      // Insert each block right before the first durable row produced by a
      // LATER local send. Durable order itself is never touched.
      final merged = <WorkItem>[];
      var gi = 0;
      for (final durable in rows) {
        final order = sendOrderOf(durable);
        while (gi < orderedGroups.length && order != null) {
          if (groupEarliest(orderedGroups[gi].value) < order) {
            merged.addAll(orderedGroups[gi++].value);
          } else {
            break;
          }
        }
        merged.add(durable);
      }
      while (gi < orderedGroups.length) {
        merged.addAll(orderedGroups[gi++].value);
      }
      merged.addAll(ungroupedPending);
      rows
        ..clear()
        ..addAll(merged);
    }
    // Echoes whose durable twin folded THIS pass would only re-evaluate on
    // every future refold (identity map hit → no-op) — pure fold cost that
    // grew linearly over a long session (lane-03 issue-4). The durable rows
    // own the timeline from here; prune the twins.
    if (durableUserIdentities.isNotEmpty ||
        durableToolCallIds.isNotEmpty ||
        durableToolResultIds.isNotEmpty) {
      _pendingEchoes.removeWhere((e) {
        final type = e['type']?.toString() ?? '';
        if (type == 'user/message' || type == 'agent/inbox/inserted') {
          final d = e['data'];
          final map = d is Map<String, dynamic> ? d : null;
          final msg = map?['message'] ?? map;
          final id = _userIdentity(msg);
          return id != null && durableUserIdentities.contains(id);
        }
        if (type == 'tool/call') {
          final d = e['data'];
          final callId = d is Map<String, dynamic>
              ? (d['callId']?.toString() ?? '')
              : '';
          if (callId.contains(':ptc:')) return true;
          return callId.isNotEmpty && durableToolCallIds.contains(callId);
        }
        if (type == 'tool/result') {
          // durable 结果已折叠:回声只是重复文本。缺了这步,每个跑过工具的
          // 会话都会把几百条 result 回声背到被挤出保留集为止,而且它们
          // 跨会话存活时会以 `(result)` 孤儿行的形式漏进别的会话。
          final d = e['data'];
          String? callId;
          if (d is Map) {
            callId = d['callId']?.toString();
            if (callId == null || callId.isEmpty) {
              final msg = d['message'];
              if (msg is Map) {
                final src = msg['source'];
                if (src is Map) callId = src['callId']?.toString();
                callId ??= msg['toolCallId']?.toString();
              }
            }
          }
          return callId != null &&
              (callId.contains(':ptc:') ||
                  (callId.isNotEmpty && durableToolResultIds.contains(callId)));
        }
        return false;
      });
    }
    // Attach live first-step reasoning to the group that actually rendered.
    // Do this before appending placeholders: once a durable/synthetic group
    // exists, its own wrapper is the one and only process container.
    final handledProcess = <String>{};
    final renderedTurns = <int>{};
    for (final row in rows) {
      if (row.kind != 'turnGroup' || row.group == null) continue;
      final group = row.group!;
      final turn = group.turn;
      if (turn != null) renderedTurns.add(turn);
      final owner = _processOwnerForGroup(group);
      if (owner != null) {
        handledProcess.add(owner);
        final pending = _pendingProcessGroups[owner];
        if (pending != null) pending.placeholder = false;
      }
      // 需求 A4:live 段/块 notifier 的 owner 与组 owner 同口径——没有本地
      // 发送的 durable 回合(电脑端发起)用 `turn:<turn>` 也能挂上。
      final liveOwner = _liveSegmentOwner(group);
      if (liveOwner != null) _attachLiveReasoningInto(group, liveOwner);
      if (group.endReason != null) {
        // Durable turn has finalized; the local placeholder and its live
        // segment cache have handed off completely.
        if (owner != null) {
          _pendingProcessGroups.remove(owner);
        }
        if (liveOwner != null) {
          _clearLiveOwnerState(subscribedId.value, liveOwner);
        }
        _processRequestByTurn.removeWhere((_, rid) => rid == owner);
      }
    }
    // A process placeholder belongs directly under its user message. It is
    // visible from the instant the user taps send, so the first reasoning
    // chunk never gets an unprotected white rendering. Failed sends hide it
    // (the user bubble owns retry/abandon); no-turn hosts still show it.
    for (final entry in _pendingProcessGroups.entries) {
      final rid = entry.key;
      final group = entry.value;
      if (handledProcess.contains(rid)) continue;
      if (group.turn != null && renderedTurns.contains(group.turn)) continue;
      final pendingRow = _pendingRows[rid];
      if (pendingRow != null && pendingRow.sendState == 'failed') continue;
      _attachLiveReasoningInto(group, rid);
      final wrapper = WorkItem(
        key: 'turnwrap-${group.key}',
        kind: 'turnGroup',
        group: group,
        seq: -1,
      );
      var at = -1;
      for (var i = rows.length - 1; i >= 0; i--) {
        final row = rows[i];
        if (row.kind == 'user' && row.requestId == rid) {
          at = i;
          break;
        }
      }
      if (at >= 0) {
        rows.insert(at + 1, wrapper);
      } else {
        rows.add(wrapper);
      }
    }
    // 需求 A4:每个回合组重建分层块(在发布 rows 之前,块随组同一帧可见)。
    for (final row in rows) {
      if (row.kind == 'turnGroup' && row.group != null) {
        _rebuildBlocks(row.group!);
      }
    }
    // rows without seq (synthetic) keep their position; the list is already
    // seq-ordered because durable events fold first and echoes last
    items.value = rows;
    // Stable busy signal: any turn group still open keeps the composer in
    // stop/queue state even while `agentRunning` blinks false between stream
    // attempts (the send-arrow flicker bug).
    final anyOpen = rows.any(
      (r) => r.kind == 'turnGroup' && (r.group?.open ?? false),
    );
    if (turnOpen.value != anyOpen) turnOpen.value = anyOpen;
    // Keep the merged queue view in sync with optimistic-row bookkeeping.
    _publishQueue();
  }

  /// 需求3:把 [streamingReasoning] 当前值归档进 [_liveReasoningByTurn]——
  /// turn 边界双清前的抢救步骤,键取该回合号([_liveTurn] 标记或 start 帧的
  /// 新 turn 号)。空值 / 无 turn 标记 / 未订阅时 no-op(无处可挂,只能丢)。
  void _archiveLiveReasoning(int? turn) {
    final v = streamingReasoning.value;
    if (turn == null || v.isEmpty) return;
    final sid = subscribedId.value;
    if (sid == null) return;
    _liveReasoningByTurn['$sid:t$turn'] = v;
  }

  /// 需求3:把归档的 live 思维链段并入组(_refold 尾部 current/synth 通用)。
  /// durable 已有该回合的 reasoning 行时跳过并入(防重复——journal 已承载,
  /// live 段只是 step 边界残留);条目保留在 map 里(每次 _refold 全量重建
  /// rows,删除会让兜底行下一帧消失),直到 durable turn/end / detach /
  /// subscribe 正式清理。兜底行 key 跨 refold 稳定(`live-reasoning-t<turn>`,
  /// 同回合同 key;高度缓存契约与 turnwrap 同级)。
  void _archiveLiveReasoningInto(WorkTurnGroup g) {
    if (g.turn == null) return;
    final sid = subscribedId.value ?? '';
    // Per-step live segments are richer than the turn-level fallback below;
    // only use that fallback when no step segment was captured.
    final owner = _liveSegmentOwner(g);
    if (owner != null &&
        (_liveReasoningSegments['$sid:$owner']?.isNotEmpty ?? false)) {
      return;
    }
    final live = _liveReasoningByTurn['$sid:t${g.turn}'];
    if (live == null || live.isEmpty) return;
    if (g.reasoningRows.isNotEmpty) return; // durable 已覆盖 → 丢弃 live 段,防重复
    g.reasoningRows.add(
      WorkItem(
        key: 'live-reasoning-t${g.turn}',
        kind: 'reasoning',
        text: live,
        seq: -1,
        turn: g.turn,
      ),
    );
  }

  /// The local send that owns a durable/synthetic turn group: the explicit
  /// turn map first, then a turn match on a still-pending placeholder.
  String? _processOwnerForGroup(WorkTurnGroup g) {
    final sid = subscribedId.value ?? '';
    final turn = g.turn;
    if (turn != null) {
      final mapped = _processRequestByTurn['$sid:t$turn'];
      if (mapped != null) return mapped;
      for (final entry in _pendingProcessGroups.entries) {
        if (entry.value.turn == turn) return entry.key;
      }
    }
    return g.localRequestId;
  }

  /// Fold the first live reasoning step into the visible group before the
  /// durable journal catches up. Segments are keyed by requestId + step, so
  /// later starts no longer overwrite the first one. Once durable reasoning
  /// has arrived for the group it wins wholesale (the journal is complete and
  /// mixing both copies would duplicate text).
  void _attachLiveReasoningInto(WorkTurnGroup g, String? owner) {
    if (owner == null) return;
    // Durable journal rows win wholesale. Live rows already attached on this
    // pass are merged by their stable segment key, so a later step is ADDED
    // instead of replacing the first one.
    if (g.reasoningRows.any(
      (r) => !r.key.startsWith('live-reasoning'),
    )) {
      return;
    }
    final sid = subscribedId.value ?? '';
    final segments = _liveReasoningSegments['$sid:$owner'];
    if (segments == null || segments.isEmpty) return;
    final ordered = segments.values.toList()
      ..sort((a, b) {
        final sa = a.step ?? 0;
        final sb = b.step ?? 0;
        return sa.compareTo(sb);
      });
    for (final row in ordered) {
      if (row.text.trim().isEmpty) continue;
      if (g.reasoningRows.any((existing) => existing.key == row.key)) continue;
      g.reasoningRows.add(
        WorkItem(
          key: row.key,
          kind: 'reasoning',
          text: row.text,
          seq: -1,
          step: row.step,
          turn: g.turn ?? row.turn,
        ),
      );
    }
    if (g.reasoningRows.isNotEmpty) g.placeholder = false;
  }

  /// 块 liveKey 的统一构造:无 session / owner / step 时返回 null(旧 host、
  /// 无主 turn),渲染层退化为只看 durable 行。
  String? _blockKey(String sid, String? owner, String kind, int? step) {
    if (sid.isEmpty || owner == null || step == null) return null;
    return '$sid:$owner:$kind:$step';
  }

  /// 需求 A4:把回合组重排成分层内容段(契约 #1)。每次 _refold 尾部全量重建:
  /// · reasoningRows + toolRows 按 step 归并为**过程块** [WorkProcessBlock]
  ///   (同 step 内 durable 按 seq;seq<0 保持插入序且 reasoning 先于 tool);
  /// · notes 全量进**次级输出段** [WorkSecondaryOutput](不排除 !hasToolCall
  ///   ——open 期正文不消失);次级输出同样可折叠、默认收起,展开后由 UI
  ///   按 Markdown/LaTeX 渲染;
  /// · 有过程、无同 step note 且块 notifier 非空的 step 生成 synthetic 次级段;
  /// · durable 文本定稿的 step 标记 durable,并把 notifier 单调提升到不短于
  ///   durable(之后同 step 的 live delta 由 [_flushStreamBuffer] 丢弃);
  /// · durable 行带 step 时回填同 owner 下 step==null 的 live 行(不覆盖非空);
  /// · **相邻过程块合并**:两个过程块之间没有次级输出隔断时并成一个块(块内
  ///   按 [WorkProcessBlockPart] 逐 step 保留 rows 与 live 键),块 id 固定为
  ///   组内第一个 step——流式追加 step 时 id 不变,展开态稳定;
  /// · 空段不生成;段 id `p<step>` / `s<step>`,顺序最旧→最新(step 升序)。
  void _rebuildBlocks(WorkTurnGroup g) {
    final sid = subscribedId.value ?? '';
    final owner = _liveSegmentOwner(g);
    // 1) durable → live 的 step 回填。live 行通常紧跟其 durable 兄弟之后,
    //    顺序即上下文;只补 null,已有非空 step 一律不动。
    int? lastDurableStep;
    for (final r in [...g.reasoningRows, ...g.toolRows, ...g.notes]) {
      if (r.seq != null && r.seq! >= 0) {
        if (r.step != null) lastDurableStep = r.step;
      } else if (r.step == null && lastDurableStep != null) {
        r.step = lastDurableStep;
      }
    }
    // 2) 过程块:reasoning 先于 tool 的插入序,durable 行再按 seq 排。
    final process = <int?, List<WorkItem>>{};
    final order = <WorkItem, int>{};
    var seqOrder = 0;
    for (final r in g.reasoningRows) {
      order[r] = seqOrder++;
      (process[r.step] ??= []).add(r);
    }
    for (final r in g.toolRows) {
      order[r] = seqOrder++;
      (process[r.step] ??= []).add(r);
    }
    for (final rows in process.values) {
      rows.sort((a, b) {
        final aDurable = a.seq != null && a.seq! >= 0;
        final bDurable = b.seq != null && b.seq! >= 0;
        if (aDurable != bDurable) return aDurable ? -1 : 1;
        if (aDurable && bDurable && a.seq != b.seq) {
          return a.seq!.compareTo(b.seq!);
        }
        return (order[a] ?? 0).compareTo(order[b] ?? 0);
      });
    }
    // 3) 次级输出段:notes 全量按 step 归组,保持事件顺序。
    final secondary = <int?, List<WorkItem>>{};
    for (final n in g.notes) {
      (secondary[n.step] ??= []).add(n);
    }
    // 4) synthetic 次级段:该 step 有 live 工具过程但 durable 正文还没到。
    final syntheticSteps = <int>{};
    if (owner != null) {
      final prefix = '$sid:$owner:';
      for (final key in _processStepKeys) {
        if (!key.startsWith(prefix)) continue;
        final step = int.tryParse(key.substring(prefix.length));
        if (step == null || secondary.containsKey(step)) continue;
        final notifier = _liveBlockText['$sid:$owner:t:$step'];
        if (notifier == null || notifier.value.isEmpty) continue;
        syntheticSteps.add(step);
      }
    }
    // 5) durable 文本定稿:提升 notifier(只长不短)并标记 durable。
    void settleDurable(int? step, String kind, Iterable<WorkItem> rows) {
      final key = _blockKey(sid, owner, kind, step);
      if (key == null) return;
      final durable = rows
          .where((r) => r.seq != null && r.seq! >= 0 && r.text.isNotEmpty)
          .map((r) => r.text)
          .join('\n');
      if (durable.isEmpty) return;
      // durable 非空即定稿:即便 live notifier 还没建立(durable 先于 live 的
      // 顺序也要覆盖),先标记该 step——此后迟到的 live delta 一律丢弃,避免
      // 「durable 行 + live notifier」两份文本同时渲染(契约 #1)。
      _durableBlockSteps.add('$sid:$owner:$step');
      final notifier = _liveBlockText[key];
      if (notifier == null) return;
      if (durable.length > notifier.value.length) notifier.value = durable;
    }

    for (final entry in process.entries) {
      settleDurable(
        entry.key,
        'r',
        entry.value.where((r) => r.kind == 'reasoning'),
      );
    }
    for (final entry in secondary.entries) {
      settleDurable(entry.key, 't', entry.value);
    }
    // 6) 按 step 升序交替装配:过程块在前、次级输出段在后。
    final steps = <int?>{
      ...process.keys,
      ...secondary.keys,
      ...syntheticSteps,
    }.toList()..sort((a, b) => (a ?? -1).compareTo(b ?? -1));
    final segments = <WorkSegment>[];
    for (final step in steps) {
      final processRows = process[step];
      if (processRows != null && processRows.isNotEmpty) {
        final hasReasoning = processRows.any((r) => r.kind == 'reasoning');
        final part = WorkProcessBlockPart(
          step: step,
          rows: processRows,
          liveKey: hasReasoning ? _blockKey(sid, owner, 'r', step) : null,
        );
        final prev = segments.isEmpty ? null : segments.last;
        if (prev is WorkProcessBlock) {
          // 7) 相邻过程块合并:次级输出是分隔符,不参与合并。合并块 id 固定
          //    为组内第一个 step(`p<首个 step>`),流式过程中后续 step 追加
          //    进 parts 不改变 id——展开态键 `<sid>:<groupKey>#<blockId>` 因此
          //    在整条流里稳定,用户展开的块不会因新 step 到来而收起。
          segments[segments.length - 1] = WorkProcessBlock(
            id: prev.id,
            step: prev.step,
            parts: [...prev.parts, part],
          );
        } else {
          segments.add(
            WorkProcessBlock(
              id: 'p${step ?? 'n'}',
              step: step,
              parts: [part],
            ),
          );
        }
      }
      final secondaryRows = secondary[step];
      final synthetic = syntheticSteps.contains(step);
      if ((secondaryRows != null && secondaryRows.isNotEmpty) || synthetic) {
        segments.add(
          WorkSecondaryOutput(
            id: 's${step ?? 'n'}',
            step: step,
            rows: secondaryRows ?? const [],
            liveKey: _blockKey(sid, owner, 't', step),
            synthetic: synthetic,
          ),
        );
      }
    }
    g.segments = segments;
  }

  /// 需求3:归档 map 的测试观测口(私有字段无法被 test 直接引用)。
  @visibleForTesting
  Map<String, String> get debugLiveReasoningByTurn => _liveReasoningByTurn;

  /// Desktop activity() classification, mobile labels: drives the collapsed
  /// line's category summary ("已读取文件、执行了命令…") and the detail-line
  /// prefixes.
  static String _toolCategory(String name) {
    final n = name.toLowerCase();
    if (n == 'read' || n.startsWith('read_') || n.contains('_inspect')) {
      return '读取';
    }
    if (n.contains('grep') || n.contains('glob') || n.contains('search')) {
      return '搜索';
    }
    if (n == 'write') return '写入';
    if (n == 'edit' ||
        n == 'apply_patch' ||
        n.contains('str_replace') ||
        n.contains('notebook')) {
      return '编辑';
    }
    if (n.contains('bash') ||
        n.contains('pwsh') ||
        n.contains('exec') ||
        n.contains('terminal') ||
        n.contains('command') ||
        n.contains('shell') ||
        n.contains('script')) {
      return '命令';
    }
    if (n.contains('web_search') ||
        n.contains('webfetch') ||
        n.contains('web_fetch')) {
      return '网络';
    }
    if (n.contains('subagent')) return '子代理';
    if (n.contains('todo') || n.contains('goal') || n.contains('plan')) {
      return '计划';
    }
    if (n.contains('ask') || n.contains('question') || n.contains('input')) {
      return '提问';
    }
    if (n.contains('image') ||
        n.contains('screenshot') ||
        n.contains('camera')) {
      return '图像';
    }
    return '工具';
  }

  /// Desktop mutationPath(): file touched by a mutation call, from the raw
  /// arguments JSON. Only these fill the "edited N files" card.
  static String? _mutationPath(String? name, dynamic arguments) {
    final n = (name ?? '').toLowerCase();
    final isMutation =
        n == 'write' ||
        n == 'edit' ||
        n == 'apply_patch' ||
        n.contains('str_replace') ||
        n == 'multiedit' ||
        n == 'multi_edit';
    if (!isMutation) return null;
    if (arguments is Map) {
      for (final k in ['file_path', 'path', 'notebook_path']) {
        final v = arguments[k]?.toString();
        if (v != null && v.isNotEmpty) return v;
      }
    }
    return null;
  }

  void _deriveFileEdits(WorkTurnGroup g) {
    final byPath = <String, WorkFileEdit>{};
    for (final t in g.toolRows) {
      final p = t.toolPath;
      if (p == null || p.isEmpty) continue;
      if (t.toolOk != true) continue; // failed mutations are not "edits"
      final existing = byPath[p];
      if (existing != null) {
        // keep insertion order (first occurrence position) — desktop dedupes
        // the same way (one row per file, net change)
        continue;
      }
      final display =
          p
              .replaceAll('\\', '/')
              .split('/')
              .where((s) => s.isNotEmpty)
              .lastOrNull ??
          p;
      byPath[p] = WorkFileEdit(path: p, display: display);
    }
    g.fileEdits
      ..clear()
      ..addAll(byPath.values);
  }

  void _countCategories(WorkTurnGroup g) {
    g.categoryCounts.clear();
    // 需求3:思维链段计入「思考」类(折叠头分类摘要可见;纯思考回合也有一条
    /// 分类可读,不再是无任何迹象的空组)。
    if (g.reasoningRows.isNotEmpty) {
      g.categoryCounts['思考'] = g.reasoningRows.length;
    }
    for (final t in g.toolRows) {
      final c = _toolCategory(t.toolName ?? '');
      g.categoryCounts[c] = (g.categoryCounts[c] ?? 0) + 1;
    }
  }

  /// 问题 4：阻塞式提问工具（dsh-tool-ask-user 包）。仓库内只有这一个工具
  /// 名有证据；「request_user_input」等旧猜测不收录，避免误判普通工具。
  static const _askTools = {'ask_user_question'};

  /// 直接形态：组内最新一条是工具行，且最后一个工具正是提问工具——ask 是
  /// 阻塞工具，用户回答前 step/turn 都不会结束，turn/end 不会到。
  bool _isAskTrailer(WorkTurnGroup g) =>
      g.trailerIsTool &&
      g.toolRows.isNotEmpty &&
      _askTools.contains(g.toolRows.last.toolName);

  /// 卡片形态：待答提问卡的 callId 能配到本回合的工具行。卡片可能先于
  /// tool/call echo 到达、echo 也可能一直没来，任一侧缺 callId 时退化为
  /// 宽松判定（组尾是工具行 + 存在待答提问卡）；两侧都有 callId 却不匹配
  /// = 卡片属于别的回合（timed 模式的旧卡），不得提升本回合。
  bool _hasPendingQuestion(WorkTurnGroup g) {
    final pending = pendingRequests.value
        .where((c) => c.kind == 'question')
        .toList();
    if (pending.isEmpty) return false;
    final callIds = <String>{
      for (final t in g.toolRows)
        if (t.callId != null && t.callId!.isNotEmpty) t.callId!,
    };
    final cardCallIds = [
      for (final c in pending)
        if (c.callId != null && c.callId!.isNotEmpty) c.callId!,
    ];
    if (callIds.isEmpty || cardCallIds.isEmpty) return g.trailerIsTool;
    return cardCallIds.any((id) => callIds.contains(id));
  }

  /// 问题 4：本回合停在「等用户」上——提问工具结尾，或待答提问卡属于本组。
  /// 只作为「无 step 旧数据」的降级判据（有 step 的回合按 [_askSteps] 判定，
  /// 用户回答后 _pausedOnUser 变 false 也不会把已提升的方案折回去——closeGroup
  /// 同样按 ask step 提升）。
  bool _pausedOnUser(WorkTurnGroup g) =>
      _isAskTrailer(g) || _hasPendingQuestion(g);

  /// 提问所在 step 集合：组内 `ask_user_question` 工具行的 step。0.4.0 的
  /// `assistant/message` 与 `tool/call` 都带同一个 step——与提问同 step 的
  /// assistant 正文就是随提问给出的方案/说明（通常带 tool-call 块），必须
  /// 留在组外（问题 4）；回答续写后的 step 更大，不算 ask step。
  Set<int> _askSteps(WorkTurnGroup g) => {
    for (final t in g.toolRows)
      if (_askTools.contains(t.toolName) && t.step != null) t.step!,
  };

  /// 问题 4（提问回合的方案正文提升）：open/合成回合（turn/end 未到）在
  /// tail 装配时调用。只搬**与提问工具同 step** 的 assistant 正文到组外；
  /// 0.4.0 progress-updates 让回答续写后的每一步都带进度句（带 tool-call），
  /// 这些 step 不匹配 ask step，留在 notes 里跟着折叠进次级输出段。
  ///
  /// 旧数据没有 step（旧 host / 单测）时退回旧语义：仅在 `_pausedOnUser`
  /// 当下全量提升；不再维护「已判定」粘性内存态——回合闭合后的归属完全由
  /// closeGroup 按 durable step 重建（冷热一致）。
  /// 提升行仍是顶层 assistant WorkItem，排在 turnwrap 之后，界面沿用
  /// _AssistantBubble，无需新渲染分支。
  void _promoteAskPlan(WorkTurnGroup g) {
    final askSteps = _askSteps(g);
    final legacyPaused = askSteps.isEmpty && _pausedOnUser(g);
    if (askSteps.isEmpty && !legacyPaused) return;
    final promote = <WorkItem>[];
    for (final n in g.notes) {
      if (n.kind != 'assistant') continue;
      if (askSteps.isNotEmpty) {
        if (n.step == null || askSteps.contains(n.step)) promote.add(n);
      } else if (legacyPaused) {
        promote.add(n);
      }
    }
    if (promote.isEmpty) return;
    final promoted = promote.toSet();
    g.notes.removeWhere(promoted.contains);
    g.answer.addAll(promote);
  }

  /// Expand rule: the user's manual tap wins — an override survives every
  /// refold (groups are rebuilt, this store map is not). EVERYTHING else,
  /// running or closed, stays collapsed. Collapsing only hides the PROCESS
  /// (tool rows, error notes): a normal turn promotes its final answer out
  /// at turn/end, and a turn with a blocking question promotes the
  /// ask-step plan rows out (_promoteAskPlan) even though it stays open — so
  /// the visible transcript keeps its 正文/方案 either way.
  bool isTurnExpanded(WorkTurnGroup g) {
    return _turnExpand[_turnExpandKey(g.key)] ?? false;
  }

  /// Convenience for the row widgets: which turnGroup wrapper is the newest
  /// CLOSED one in the current items list — feeds ONLY the collapsed row's
  /// border highlight in _TurnGroupRow; expand defaults no longer read it.
  String? latestClosedGroupKey() {
    final list = items.value;
    for (var i = list.length - 1; i >= 0; i--) {
      final r = list[i];
      final g = r.group;
      if (r.kind == 'turnGroup' && g != null && !g.open) return g.key;
    }
    return null;
  }

  bool isGroupExpanded(WorkTurnGroup g) => isTurnExpanded(g);

  /// 需求 A4:块展开态(默认收起)。键 `<sid>:<groupKey>#<blockId>`;占位组
  /// 交接成 `t<turn>` 后块展开态允许丢失(契约 #2,默认收起即可)。
  ///
  /// **过程块(`p*`)与次级输出段(`s*`)都可折叠**——两类段都有自己的展开态,
  /// 默认收起;次级输出展开后才渲染 Markdown/LaTeX(见 `_WorkBlockTile`),
  /// 折叠态不构建内容。未知 id 一律返回 false / 写入被忽略。
  bool isBlockExpanded(String groupKey, String blockId) =>
      _isKnownBlockId(blockId) &&
      (_blockExpand['${subscribedId.value ?? ''}:$groupKey#$blockId'] ?? false);

  /// 块头 tap:只写内存(组每次 refold 重建,展开态必须挂在 store 上)。
  /// 过程块与次级输出段都支持(id 前缀 `p` / `s`);未知 id 忽略。
  void setBlockExpanded(String groupKey, String blockId, bool expanded) {
    if (!_isKnownBlockId(blockId)) return;
    _blockExpand['${subscribedId.value ?? ''}:$groupKey#$blockId'] = expanded;
    _publishItems();
  }

  /// 可折叠块 id 判定(`p<step>`/`pn` 过程块,`s<step>`/`sn` 次级输出段)。
  static bool _isKnownBlockId(String blockId) =>
      blockId.startsWith('p') || blockId.startsWith('s');

  /// 主折叠 tap(契约 #2 扩展):
  /// · 写 `<sid>:<groupKey>`;本地发送占位组(`localRequestId != null`)且
  ///   turn 已知时同时写 `<sid>:t<turn>`——占位组换键成 durable 回合后展开
  ///   态不丢;
  /// · 收起时按 `<sid>:<groupKey>#` 与 `<sid>:t<turn>#` 两个前缀清**所有块**
  ///   的展开态(主折叠收起 = 所有次级折叠自动重置为收起,需求 A5;过程块与
  ///   次级输出一样复位);
  /// · 只 publish 一次。
  void setTurnExpanded(String groupKey, bool expanded) {
    final sid = subscribedId.value ?? '';
    _turnExpand[_turnExpandKey(groupKey)] = expanded;
    WorkTurnGroup? target;
    for (final r in items.value) {
      if (r.kind == 'turnGroup' && r.group?.key == groupKey) {
        target = r.group;
        break;
      }
    }
    if (expanded &&
        target != null &&
        target.localRequestId != null &&
        target.turn != null) {
      _turnExpand['$sid:t${target.turn}'] = true;
    }
    if (!expanded) {
      final prefixes = <String>['$sid:$groupKey#'];
      if (target?.turn != null) prefixes.add('$sid:t${target!.turn}#');
      _blockExpand.removeWhere(
        (k, _) => prefixes.any((p) => k.startsWith(p)),
      );
    }
    _publishItems();
  }

  /// Session-list group fold (B1): override wins; otherwise the default rule
  /// is "any member running → expanded, else collapsed". [anyRunning] is
  /// computed by the caller off the CURRENT members (the store holds no
  /// group structure — groups are a per-build derivation). Search
  /// punch-through is caller logic too: the UI bypasses this method
  /// entirely while _query is non-empty.
  bool isSessionListGroupExpanded(String key, {required bool anyRunning}) {
    return _groupExpand[key] ?? anyRunning;
  }

  /// 组头 tap：写内存 + fire-and-forget 落盘（跨启动记忆，detach 不清）。
  /// UI 重建由调用方 setState 负责——本方法不写任何 notifier（列表没有组
  /// notifier，组结构每次 build 派生），也不会被轮询/刷新自动调用。
  void setGroupExpanded(String key, bool expanded) {
    _groupExpand[key] = expanded;
    unawaited(_store?.setWorkGroupExpanded(key, expanded));
  }

  /// Line-count summary for a turn's "edited N files" card, fetched from the
  /// host's workspace-changes service against the turn's workspace/changes
  /// seq. Returns the cached copy immediately when present. Cache key includes
  /// the session: seq is per-session, a bare-seq key served one session's
  /// summary inside another (lane-06 issue-1).
  Map<String, dynamic>? changesSummary(String sessionId, int changesSeq) =>
      _changesCache['$sessionId:$changesSeq'];

  Future<void> ensureChangesSummary(String sessionId, int changesSeq) async {
    final key = '$sessionId:$changesSeq';
    if (_changesCache.containsKey(key) || _changesInflight.contains(key)) {
      return;
    }
    _changesInflight.add(key);
    try {
      final res = await _request({
        'type': 'changes_summary',
        'sessionId': sessionId,
        'seq': changesSeq,
      }, timeout: const Duration(seconds: 8));
      // no statusFrame: _ingestAck's default branch resolves the bare data
      // map (null on failure/timeout) — the {ok, reason, ...data} envelope
      // shape never exists here, so the old res['ok']/res['data'] checks
      // were always false and the cache was never written
      if (res != null) {
        _changesCache[key] = res;
        _publishItems();
      }
    } finally {
      _changesInflight.remove(key);
    }
  }

  /// Stable identity of a user message across its echo and durable shapes.
  String? _userIdentity(dynamic msg) {
    if (msg is! Map) return null;
    final src = msg['source'];
    if (src is Map && src['rpcId'] != null) return 'rpc:${src['rpcId']}';
    if (msg['id'] != null) return 'id:${msg['id']}';
    // Deformed message with neither rpcId nor id (lane-02 issue-11): fall
    // back to a text+image-count hash so the same echo — re-evaluated on
    // every refold — stops minting a fresh bubble each pass. Normal prompts
    // always carry source.rpcId (the host mints it), so this rarely fires.
    final parts = _messageParts(msg);
    final text = parts.$1.join('\n');
    if (text.isNotEmpty || parts.$2.isNotEmpty) {
      return 'hash:${text.hashCode}:${parts.$2.length}';
    }
    return null;
  }

  void _publishItems() {
    // force the notifier to fire after in-place row edits
    items.value = [...items.value];
  }

  String _messageText(dynamic msg) {
    if (msg is! Map) return msg?.toString() ?? '';
    final content = msg['content'];
    if (content is List) {
      return content
          .whereType<Map>()
          .map(
            (c) => c['type'] == 'text'
                ? (c['text']?.toString() ?? '')
                : (c['type'] == 'image'
                      ? '[图片]'
                      : (c['type'] == 'file' ? '[文件]' : '')),
          )
          .where((s) => s.isNotEmpty)
          .join('\n');
    }
    if (content is String) return content;
    return '';
  }

  /// assistant 消息的 content 里是否有工具调用块（桌面 latestAnswer 的
  /// 「不含 tool-call」条件）。原始 content 块的判别字段是 `type`；host /
  /// 工具侧的写法有 `tool-call`、`toolCall`、`tool_call`、`tool_use` 等，
  /// 去掉 `-`/`_` 并转小写后统一匹配 `toolcall` / `tooluse`。
  bool _hasToolCallBlock(dynamic msg) {
    if (msg is! Map) return false;
    final content = msg['content'];
    if (content is! List) return false;
    for (final b in content) {
      if (b is! Map) continue;
      final kind =
          b['type']?.toString().toLowerCase().replaceAll(RegExp(r'[-_]'), '') ??
          '';
      if (kind == 'toolcall' || kind == 'tooluse') return true;
    }
    return false;
  }

  /// 需求3:取消息 content 中 type=='reasoning' 块的 text 列表(durable 思维链
  /// 与正文同住 content、按 block type 分道——真机形状 .tmp-host-forward-probe/
  /// snapshots.json 的 assistant/message)。trim 空段(如 '\n\n' 占位)跳过不入
  /// 列,避免「思考 N 段」被空白段虚增;文本保留原文不 trim。
  List<String> _reasoningBlocks(dynamic msg) {
    if (msg is! Map) return const [];
    final content = msg['content'];
    if (content is! List) return const [];
    final out = <String>[];
    for (final b in content) {
      if (b is! Map || b['type'] != 'reasoning') continue;
      final t = b['text']?.toString() ?? '';
      if (t.trim().isNotEmpty) out.add(t);
    }
    return out;
  }

  /// Split a message's content blocks into (texts, images, files).
  ///
  /// Durable blocks carry an attachment REF, never bytes:
  /// - `{type:'image', attachment:{attachmentId,mediaType,bytes,width,height,name}}`
  /// - `{type:'file',  attachment:{attachmentId,name,bytes}}`
  ///
  /// Every ref field is kept (it is the key the asset cache and
  /// `attachment_read` need); only the pixels stay out of this path.
  (List<String>, List<WorkImage>, List<WorkFileAttachment>) _messageParts(
    dynamic msg,
  ) {
    if (msg is! Map) return ([msg?.toString() ?? ''], const [], const []);
    final content = msg['content'];
    if (content is List) {
      final texts = <String>[];
      final images = <WorkImage>[];
      final files = <WorkFileAttachment>[];
      for (final b in content) {
        if (b is! Map) continue;
        final type = b['type'];
        if (type == 'text') {
          final t = b['text']?.toString() ?? '';
          if (t.isNotEmpty) texts.add(t);
        } else if (type == 'image') {
          final att = b['attachment'];
          final m = att is Map ? att : const {};
          final name = m['name']?.toString();
          images.add(
            WorkImage(
              name: name != null && name.isNotEmpty ? name : '图片',
              attachmentId: m['attachmentId']?.toString(),
              mediaType: m['mediaType']?.toString(),
              size: (m['bytes'] as num?)?.toInt(),
              width: (m['width'] as num?)?.toInt(),
              height: (m['height'] as num?)?.toInt(),
            ),
          );
        } else if (type == 'file') {
          final att = b['attachment'];
          final m = att is Map ? att : const {};
          final name = m['name']?.toString();
          files.add(
            WorkFileAttachment(
              name: name != null && name.isNotEmpty ? name : '文件',
              attachmentId: m['attachmentId']?.toString(),
              size: (m['bytes'] as num?)?.toInt() ?? 0,
            ),
          );
        }
      }
      return (texts, images, files);
    }
    if (content is String) return ([content], const [], const []);
    return (const [], const [], const []);
  }

  String? _sourceRpcId(dynamic msg) {
    if (msg is Map) {
      final src = msg['source'];
      if (src is Map && src['rpcId'] != null) return src['rpcId'].toString();
    }
    return null;
  }

  /// Non-empty string or null — keeps pairing keys consistent (an empty
  /// commandId/requestId must never look like a valid identity).
  static String? _nonEmptyId(dynamic v) {
    final s = v?.toString() ?? '';
    return s.isEmpty ? null : s;
  }

  /// requestId a durable event can carry to pair with the optimistic row of
  /// the same send. Read from the event's flat fields or its `source` block
  /// (shape varies across hosts).
  static String? _eventRequestId(Map<String, dynamic>? map) {
    if (map == null) return null;
    final flat = _nonEmptyId(map['requestId']) ?? _nonEmptyId(map['rpcId']);
    if (flat != null) return flat;
    final src = map['source'];
    if (src is Map) {
      return _nonEmptyId(src['requestId']) ?? _nonEmptyId(src['rpcId']);
    }
    return null;
  }

  /// Bind the durable attachment ids of [msg] onto [row], and persist the
  /// pixels this row already holds.
  ///
  /// Called exactly where the two halves coexist: the adopted optimistic row
  /// still carries the real bytes this phone sent, while the durable content
  /// block is the first place `attachmentId` appears. Writing the bytes to the
  /// session's asset directory here is what makes the thumbnail survive the
  /// next `_refold` — without it the very next rebuild falls back to a
  /// name-only image and the card goes grey mid-conversation.
  ///
  /// Matching is by index (the host preserves content order), and only when
  /// the counts agree — a mismatch means the message was reshaped and the
  /// bytes cannot be attributed safely, so nothing is bound (the id is still
  /// recorded, letting the lazy `attachment_read` path fetch the right image).
  void _bindDurableAttachments(WorkItem row, dynamic msg) {
    if (msg is! Map) return;
    final content = msg['content'];
    if (content is! List) return;
    final durableImages = <Map>[];
    final durableFiles = <Map>[];
    for (final b in content) {
      if (b is! Map) continue;
      final att = b['attachment'];
      if (att is! Map) continue;
      if (b['type'] == 'image') durableImages.add(att);
      if (b['type'] == 'file') durableFiles.add(att);
    }
    final assets = <(String, Uint8List)>[];
    if (durableImages.length == row.images.length) {
      for (var i = 0; i < row.images.length; i++) {
        final id = durableImages[i]['attachmentId']?.toString();
        final bytes = row.images[i].bytes;
        row.images[i] = WorkImage(
          name: row.images[i].name,
          bytes: bytes,
          attachmentId: id,
          mediaType:
              durableImages[i]['mediaType']?.toString() ??
              row.images[i].mediaType,
          size:
              (durableImages[i]['bytes'] as num?)?.toInt() ??
              row.images[i].size,
          width:
              (durableImages[i]['width'] as num?)?.toInt() ??
              row.images[i].width,
          height:
              (durableImages[i]['height'] as num?)?.toInt() ??
              row.images[i].height,
        );
        if (id != null && id.isNotEmpty && bytes != null && bytes.isNotEmpty) {
          assets.add((id, bytes));
        }
      }
    }
    // Files never carry bytes on the phone (they go straight to the host), so
    // only the durable ref is bound here.
    if (durableFiles.isNotEmpty &&
        (row.files.isEmpty || row.files.length == durableFiles.length)) {
      row.files = [
        for (var i = 0; i < durableFiles.length; i++)
          WorkFileAttachment(
            name:
                durableFiles[i]['name']?.toString() ??
                (i < row.files.length ? row.files[i].name : '文件'),
            attachmentId: durableFiles[i]['attachmentId']?.toString(),
            size:
                (durableFiles[i]['bytes'] as num?)?.toInt() ??
                (i < row.files.length ? row.files[i].size : 0),
          ),
      ];
    }
    final sid = subscribedId.value;
    final cache = _cache;
    if (sid != null && cache != null && assets.isNotEmpty) {
      // fire-and-forget: the UI already has the bytes in memory this pass, the
      // disk copy only has to be there for the NEXT rebuild.
      unawaited(() async {
        for (final (id, bytes) in assets) {
          await cache.writeAsset(sid, id, bytes);
        }
      }());
    }
  }

  /// Lazily fetch the pixels of one durable image and cache them on disk.
  ///
  /// Order of resolution — local first, host second, never the reverse:
  /// 1. memory [WorkImage.bytes] (optimistic row, or already resolved);
  /// 2. the session's asset directory (a previous fetch);
  /// 3. `attachment_read` → host `sessionController.attachment` → base64,
  ///    written back to the asset directory so the next entry is free.
  ///
  /// Returns null when the image genuinely cannot be obtained (no
  /// attachmentId, host too old to expose the request, or the fetch failed).
  /// The caller renders the name-only placeholder for that case, which is the
  /// correct state for images this device never saw and cannot reach.
  Future<Uint8List?> resolveImageBytes(WorkImage image) async {
    final inline = image.bytes;
    if (inline != null && inline.isNotEmpty) return inline;
    final id = image.attachmentId;
    final sid = subscribedId.value;
    if (id == null || id.isEmpty || sid == null) return null;
    final cache = _cache;
    if (cache != null) {
      final hit = await cache.readAsset(sid, id);
      if (hit != null) return hit;
    }
    final ref = image.durableRef;
    if (ref == null) return null;
    if (_imageFetchInflight.contains(id)) return _imageFetchPending[id];
    final task = _fetchImageBytes(sid, id, ref, cache);
    _imageFetchInflight.add(id);
    _imageFetchPending[id] = task;
    try {
      return await task;
    } finally {
      _imageFetchInflight.remove(id);
      _imageFetchPending.remove(id);
    }
  }

  Future<Uint8List?> _fetchImageBytes(
    String sid,
    String id,
    Map<String, dynamic> ref,
    WorkCache? cache,
  ) async {
    if (!(_socket?.isConnected ?? false)) return null;
    try {
      final data = await _request({
        'type': 'attachment_read',
        'sessionId': sid,
        'attachment': ref,
      }, timeout: const Duration(seconds: 30));
      final b64 = data?['dataBase64']?.toString();
      if (b64 == null || b64.isEmpty) return null;
      final bytes = base64Decode(b64);
      if (bytes.isEmpty) return null;
      if (cache != null) await cache.writeAsset(sid, id, bytes);
      return bytes;
    } catch (e) {
      debugPrint('WorkStore: attachment_read $id failed ($e)');
      return null;
    }
  }

  /// attachmentId → in-flight fetch, so a list that rebuilds on every frame
  /// cannot stampede the host with the same request.
  final Set<String> _imageFetchInflight = {};
  final Map<String, Future<Uint8List?>> _imageFetchPending = {};

  // ── Markdown 图片回源(模型回复正文里的本地图片)──────────────────────────
  // 与附件图片完全不同的链路:模型图片只是 assistant 文本里的 Markdown 目标,
  // 没有 attachmentId。App 通过既有的 `file_read`(按会话 cwd 做 realpath
  // containment)把工作区文件读回来,不新增 host 路由。

  /// 单张图上限;超过视为不可内联,占位显示。
  static const int kMarkdownImageMaxBytes = 12 << 20; // 12MB

  /// 已成功的像素(按会话隔离)。条数上限做粗 LRU:图片不会无限堆积。
  final Map<String, Uint8List> _mdImageBytes = {};
  final Set<String> _mdImageNegative = {};
  final Map<String, Future<Uint8List?>> _mdImagePending = {};

  void _mdImageRemember(String key, Uint8List bytes) {
    _mdImageBytes[key] = bytes;
    // FIFO 上限(不是严格 LRU):文档里同时可见的图片数量远小于 24,够用即可。
    if (_mdImageBytes.length > 24) {
      _mdImageBytes.remove(_mdImageBytes.keys.first);
    }
  }

  /// 清掉一次失败/缓存,供占位卡片的"重试"按钮重新回源。
  void retryMarkdownImage(String path) {
    final sid = subscribedId.value;
    if (sid == null) return;
    final key = '$sid\u0000${path.trim()}';
    _mdImageNegative.remove(key);
    _mdImageBytes.remove(key);
  }

  /// 读取模型回复中一张本地图片的像素。
  ///
  /// [path] 是 [resolveMarkdownImageTarget] 归一化后的本地路径(绝对/相对均可,
  /// 相对路径由 host 按会话 cwd 解析)。返回 null = 无法获得(未连接、路径在
  /// 工作目录外、不存在、非图片、过大),调用方渲染占位。
  Future<Uint8List?> resolveMarkdownImageBytes(String path) async {
    final sid = subscribedId.value;
    final p = path.trim();
    if (sid == null || p.isEmpty) return null;
    final key = '$sid\u0000$p';
    final cached = _mdImageBytes[key];
    if (cached != null) return cached;
    if (_mdImageNegative.contains(key)) return null;
    final pending = _mdImagePending[key];
    if (pending != null) return pending;
    final task = _fetchMarkdownImageBytes(sid, p, key);
    _mdImagePending[key] = task;
    try {
      return await task;
    } finally {
      _mdImagePending.remove(key);
    }
  }

  Future<Uint8List?> _fetchMarkdownImageBytes(
    String sid,
    String path,
    String key,
  ) async {
    if (!(_socket?.isConnected ?? false)) return null;
    final out = BytesBuilder(copy: false);
    var offset = 0;
    try {
      while (true) {
        final res = await _request({
          'type': 'file_read',
          'sessionId': sid,
          'path': path,
          'offsetBytes': offset,
          'lengthBytes': 256 * 1024,
        }, timeout: const Duration(seconds: 30));
        if (res == null) {
          _mdImageNegative.add(key);
          return null;
        }
        final b64 = res['dataBase64']?.toString() ?? '';
        final chunk = b64.isEmpty ? Uint8List(0) : base64Decode(b64);
        if (chunk.isNotEmpty) out.add(chunk);
        if (out.length > kMarkdownImageMaxBytes) {
          // Over budget: remember the failure so rebuilds do not re-stream it.
          _mdImageNegative.add(key);
          return null;
        }
        final bytesRead = (res['bytesRead'] as num?)?.toInt() ?? chunk.length;
        offset += bytesRead;
        if (res['eof'] == true || chunk.isEmpty || bytesRead == 0) break;
      }
      final bytes = out.takeBytes();
      if (bytes.isEmpty) {
        _mdImageNegative.add(key);
        return null;
      }
      _mdImageRemember(key, bytes);
      return bytes;
    } catch (e) {
      debugPrint('WorkStore: markdown image $path failed ($e)');
      _mdImageNegative.add(key);
      return null;
    }
  }

  String? _usageText(dynamic usage) {
    if (usage is! Map) return null;
    final parts = <String>[];
    if (usage['inputTokens'] != null) {
      parts.add('入 ${(usage['inputTokens'] as num).toInt()}');
    }
    if (usage['outputTokens'] != null) {
      parts.add('出 ${(usage['outputTokens'] as num).toInt()}');
    }
    return parts.isEmpty ? null : parts.join(' · ');
  }

  /// 工具行参数摘要。`cua_run_code` 的 arguments 里 `code` 是整段 PTC 程序
  /// （包含所有嵌套 CUA 命令与参数）——手机端只显示人类可读的 description
  /// （子调用次数走 ptcCount 概览）。新 host 已在发送前剥掉 code，这里对旧
  /// host 再剥一次。
  String? _toolArgsText(String name, dynamic rawArgs) {
    if (name == 'cua_run_code') {
      try {
        final decoded = rawArgs is String ? jsonDecode(rawArgs) : rawArgs;
        if (decoded is Map) {
          final rest = <String, dynamic>{};
          decoded.forEach((k, v) {
            if (k.toString() != 'code') rest[k.toString()] = v;
          });
          return _prettyJson(rest);
        }
      } catch (_) {
        // fall through to the raw rendering
      }
    }
    return _prettyJson(rawArgs);
  }

  String? _prettyJson(dynamic v) {
    if (v == null) return null;
    if (v is String && v.trim().isEmpty) return null;
    try {
      final decoded = v is String ? jsonDecode(v) : v;
      final enc = JsonEncoder.withIndent('  ');
      final s = enc.convert(decoded);
      return s.length > 2000 ? '${s.substring(0, 2000)}…' : s;
    } catch (_) {
      return v.toString();
    }
  }

  // ── actions ───────────────────────────────────────────────────────────────

  /// Send a user message. Optimistic row first; the ack and the durable echo
  /// settle it. The SAME requestId rides every retry — the host dedupes by it.
  /// A leading-`/` text is folded as a command row; the host decides whether
  /// it dispatches through CommandRuntime (ack carries the execution result)
  /// or fails as unknown. Images ride as base64 image parts of the prompt.
  ///
  /// [slashKind] makes the routing explicit: `'command'` forces the command
  /// path even without a leading slash, `'skill'` forces the prompt path (a
  /// skill is `/name` text injected host-side, never commands.execute).
  /// [clientGroupId]/[clientOrdinal] describe a split send: the composer may
  /// send a bare command and its trailing body as two frames, and the two
  /// optimistic rows must stay adjacent in ordinal order regardless of which
  /// ack/echo lands first.
  Future<String?> send(
    String text, {
    String mode = 'queue',
    String? requestId,
    List<WorkSendAttachment> images = const [],
    List<WorkSendFile> files = const [],

    /// true = send as a normal prompt even with a leading "/" (skill picked
    /// from the slash menu; the host must not route it to commands.execute).
    bool asPrompt = false,

    /// 'command' | 'skill' — explicit slash surface for this send.
    String? slashKind,

    /// Split-send grouping key + position (see the class doc).
    String? clientGroupId,
    int? clientOrdinal,
  }) async {
    _lastCommandPlan = null;
    _lastCommandPlanReason = null;
    final sid = subscribedId.value;
    if (sid == null) return '未进入会话';
    final rid = requestId ?? const Uuid().v4();
    final trimmed = text.trim();
    final explicitKind = (slashKind == 'command' || slashKind == 'skill')
        ? slashKind
        : null;
    final promptLike = asPrompt || explicitKind == 'skill';
    final isCommand =
        !promptLike && (explicitKind == 'command' || trimmed.startsWith('/'));
    // Every LOCAL command (and explicit skill) gets a stable group even when
    // the caller does not split the send: the group key is the requestId and
    // the ordinal 0. Without it a bare /command stays an "ungrouped tail row"
    // and lands BELOW the durable rows of anything sent after it (the split
    // body's echo) until its own journal event arrives. Plain prompts keep the
    // legacy ungrouped queue semantics.
    final explicitGroup = (clientGroupId != null && clientGroupId.isNotEmpty)
        ? clientGroupId
        : null;
    final groupable = isCommand || explicitKind == 'skill';
    final effectiveGroupId = explicitGroup ?? (groupable ? rid : null);
    final effectiveOrdinal = clientOrdinal ?? (groupable ? 0 : null);
    // Where this send lands: while the agent runs (and the host speaks the
    // pending-queue protocol) an ordinary prompt is queued after the current
    // turn; an explicit steer is injected into it. Otherwise it is a normal
    // transcript message. The host still decides what `mode:'queue'` means —
    // this only governs the LOCAL presentation (no premature bubble).
    // modelBusy (not agentRunning) is deliberate: the latter blinks false
    // between tool steps, and a tap in that gap must still read as "running".
    // Slash commands never enter the host queue (they execute immediately via
    // CommandRuntime and produce no queue item) — keep them transcript-only.
    final placement = !hostSupportsQueue || isCommand
        ? 'transcript'
        : modelBusy
        ? (mode == 'steer' ? 'steering' : 'queued')
        : 'transcript';
    // remember the local send order BEFORE any await: send() is called
    // sequentially by the composer and the order is what anchors a still-
    // pending block against durable rows from later sends. A repeated
    // requestId (idempotent resend) keeps its original slot.
    _clientSends.putIfAbsent(
      rid,
      () => _ClientSendMeta(
        sessionKey: sid,
        seq: ++_localSendSeq,
        groupId: effectiveGroupId,
        ordinal: effectiveOrdinal,
        slashKind: explicitKind ?? (isCommand ? 'command' : null),
        placement: placement,
      ),
    );
    if (_clientSends.length > _clientSendsCap) {
      // drop the oldest bookkeeping entry (insertion order) — only affects
      // anchor precision for very old rows, never correctness of pending rows
      _clientSends.remove(_clientSends.keys.first);
    }
    final row = WorkItem(
      key: 'pending-$rid',
      kind: isCommand ? 'command' : 'user',
      text: text,
      sendState: 'sending',
      requestId: rid,
      asPrompt: promptLike,
      slashKind: explicitKind ?? (isCommand ? 'command' : null),
      clientGroupId: effectiveGroupId,
      clientOrdinal: effectiveOrdinal,
      images: [for (final a in images) WorkImage(name: a.name, bytes: a.bytes)],
      files: [
        for (final f in files)
          WorkFileAttachment(
            name: f.name,
            bytes: f.bytes,
            size: f.bytes.length,
          ),
      ],
    );
    if (isCommand) {
      final token = trimmed.split(RegExp(r'\s+')).first;
      row.commandName = token.length > 1 ? token.substring(1) : '';
    }
    _pendingRows[rid] = row;
    row.sessionKey = sid;
    if (row.images.isNotEmpty) _sentImageBytes[rid] = row.images;
    // Ordinary prompts and skills get a process group immediately, before the
    // host assigns a turn. This is the stable folded container the first
    // reasoning step (and the first tool call) folds into — without it the
    // first thought streamed unprotected and the first text delta put an
    // unattributed white bubble on screen. Commands never create one: they are
    // not model turns. Queued sends never create one either: they have no
    // turn until the host actually starts running them.
    if (!isCommand && placement != 'queued') {
      _pendingProcessGroups.putIfAbsent(
        rid,
        () => WorkTurnGroup(
          key: 'pending-process-$rid',
          startSeq: -1,
          localRequestId: rid,
          startTime: DateTime.now().millisecondsSinceEpoch,
          placeholder: true,
        ),
      );
    }
    // 乐观行必须走 _refold 而不是 _publishItems：命令没有 host live 回显，
    // _publishItems 只拷贝 items 列表、从不折 _pendingRows，命令行会永远
    // 等不到第一次 refold 而消失。_refold 尾段把未确认的乐观行并入 items。
    _refold();
    // A socket OBJECT surviving a suspended Wi-Fi link used to be treated as
    // connected: sink.add succeeded locally and the prompt vanished into the
    // dead peer (or the caller had already cleared the composer). The row now
    // exists FIRST, so a failed revive leaves a visible failed bubble with
    // 重发 — the text is never swallowed.
    final socket = _socket;
    if (socket == null) {
      row.sendState = 'failed';
      _refold();
      return '未连接接收端';
    }
    if (!socket.isConnected || socket.isLinkStale) {
      final ok = await socket.revive();
      if (!ok || !(socket.isConnected)) {
        row.sendState = 'failed';
        _refold();
        return '连接已断开，消息已保留，可重发';
      }
    }
    final frame = <String, dynamic>{
      'type': 'work_send',
      'sessionId': sid,
      'requestId': rid,
      'text': text,
      'mode': mode,
    };
    if (promptLike) frame['asPrompt'] = true;
    // Split-send identity rides the frame so hosts that echo it back in
    // command/run (or a commandPlan) can line the two frames up. Unknown
    // fields are ignored by older hosts.
    if (row.clientGroupId != null) frame['clientGroupId'] = row.clientGroupId;
    if (row.clientOrdinal != null) frame['clientOrdinal'] = row.clientOrdinal;
    if (row.slashKind != null) frame['slashKind'] = row.slashKind;
    if (images.isNotEmpty) {
      frame['images'] = [
        for (final a in images)
          {
            'mediaType': a.mediaType,
            'data': base64Encode(a.bytes),
            'name': a.name,
          },
      ];
    }
    if (files.isNotEmpty) {
      frame['files'] = [
        for (final f in files) {'data': base64Encode(f.bytes), 'name': f.name},
      ];
    }
    // commands execute synchronously on the host (compact can take a while);
    // image prompts pay the host's attachment admission (decode+normalize+
    // durable store per image); files pay a streamed stage each — all need a
    // bigger envelope than plain text.
    final heavy = images.isNotEmpty || files.isNotEmpty;
    final data = await _request(
      frame,
      timeout: isCommand
          ? const Duration(
              seconds: 300,
            ) // compact on long sessions can outlive the old 95s envelope
          : (heavy
                ? const Duration(seconds: 120)
                : const Duration(seconds: 20)),
      statusFrame:
          true, // surface the host's rejection reason (e.g. archived session)
    );
    if (data == null || data['ok'] != true) {
      // A queued send whose ack got lost is NOT failed when the host already
      // listed the item — the queue itself is the confirmation.
      if (data == null &&
          placement == 'queued' &&
          _hostQueue.items.any((i) => i.requestId == rid)) {
        return null;
      }
      final r = _pendingRows[rid];
      if (r != null) r.sendState = 'failed';
      // A timeout is ambiguous: the host may already have persisted the prompt.
      // Keep the original frame/requestId so work_hello can replay it safely
      // after reconnect. Commands are only auto-replayed on idempotent hosts.
      if (data == null &&
          (!isCommand ||
              hostCapabilities.value['commandIdempotency'] == true)) {
        _uncertainPromptSends[rid] = frame;
      }
      // Rebuild instead of merely notifying: the row is still rendered from
      // _pendingRows, and a failed placeholder must disappear from items.
      _refold();
      return data?['reason']?.toString() ?? '发送超时，重连后将自动重试';
    }
    return null;
  }

  /// Replay only ambiguous prompt sends, never commands unless the current host
  /// advertises command idempotency. Runs AFTER work_hello re-subscribes so the
  /// durable snapshot has a chance to settle already-persisted rows first.
  void _replayUncertainPromptSends() {
    if (_uncertainPromptSends.isEmpty || !(_socket?.isConnected ?? false)) {
      return;
    }
    final pending = List<Map<String, dynamic>>.of(
      _uncertainPromptSends.values,
    );
    for (final frame in pending) {
      final rid = frame['requestId']?.toString();
      if (rid == null) continue;
      final row = _pendingRows[rid];
      if (row == null) {
        _uncertainPromptSends.remove(rid);
        continue;
      }
      row.sendState = 'sending';
      unawaited(_replayPromptFrame(rid, frame));
    }
    _refold();
  }

  Future<void> _replayPromptFrame(
    String rid,
    Map<String, dynamic> frame,
  ) async {
    final data = await _request(
      Map<String, dynamic>.from(frame),
      timeout: const Duration(seconds: 30),
      statusFrame: true,
    );
    final row = _pendingRows[rid];
    if (data == null) return; // remain queued for the next work_hello
    if (row != null) row.sendState = data['ok'] == true ? 'sent' : 'failed';
    if (data['ok'] == true || data['ok'] == false) {
      _uncertainPromptSends.remove(rid);
    }
    _publishItems();
  }

  /// Retry a failed send with the ORIGINAL requestId (the host dedupes by it,
  /// so a prompt it already accepted can never execute twice). Commands have
  /// NO host-side idempotency (execute mints its own commandId) — a manual
  /// retry may run the command again; the UI only retries on user tap.
  Future<void> retry(WorkItem row) async {
    final rid = row.requestId;
    if (rid == null) return;
    final sid = subscribedId.value;
    // defensive: the failed row belongs to the session it was sent to
    // (row.sessionKey); if the user somehow re-entered a different one since,
    // resending would fire at the wrong chat (lane-03 issue-7)
    if (sid == null || (row.sessionKey != null && row.sessionKey != sid)) {
      // mirror send(): a stale row must land on failed, or the UI loses its
      // only resend affordance (which renders in the failed state) and the
      // row spins as "sending" forever
      row.sendState = 'failed';
      _publishItems();
      return;
    }
    row.sendState = 'sending';
    // Same placement rule as send(): a failed queued row retried while the
    // agent still runs stays queued (no bubble); retried while idle it goes
    // back to a normal transcript send. Commands always stay transcript.
    final placement = !hostSupportsQueue || row.kind == 'command'
        ? 'transcript'
        : modelBusy
        ? 'queued'
        : 'transcript';
    final meta = _clientSends[rid];
    if (meta != null) {
      _clientSends[rid] = _ClientSendMeta(
        sessionKey: meta.sessionKey,
        seq: meta.seq,
        groupId: meta.groupId,
        ordinal: meta.ordinal,
        slashKind: meta.slashKind,
        placement: placement,
      );
    }
    if (row.kind != 'command' && placement != 'queued') {
      _pendingProcessGroups.putIfAbsent(
        rid,
        () => WorkTurnGroup(
          key: 'pending-process-$rid',
          startSeq: -1,
          localRequestId: rid,
          startTime: DateTime.now().millisecondsSinceEpoch,
          placeholder: true,
        ),
      );
    }
    _refold();
    final frame = <String, dynamic>{
      'type': 'work_send',
      'sessionId': sid,
      'requestId': rid,
      'text': row.text,
      'mode': 'queue',
    };
    if (row.asPrompt) frame['asPrompt'] = true;
    if (row.clientGroupId != null) frame['clientGroupId'] = row.clientGroupId;
    if (row.clientOrdinal != null) frame['clientOrdinal'] = row.clientOrdinal;
    if (row.slashKind != null) frame['slashKind'] = row.slashKind;
    final retryImages = [
      for (final img in row.images)
        if (img.bytes != null)
          WorkSendAttachment(bytes: img.bytes!, name: img.name),
    ];
    if (retryImages.isNotEmpty) {
      frame['images'] = [
        for (final a in retryImages)
          {
            'mediaType': a.mediaType,
            'data': base64Encode(a.bytes),
            'name': a.name,
          },
      ];
    }
    final retryFiles = [
      for (final f in row.files)
        if (f.bytes != null) WorkSendFile(bytes: f.bytes!, name: f.name),
    ];
    if (retryFiles.isNotEmpty) {
      frame['files'] = [
        for (final f in retryFiles)
          {'data': base64Encode(f.bytes), 'name': f.name},
      ];
    }
    // Command retries must share send()'s 300s envelope: /compact on a long
    // session routinely outlives 95s, and a shorter retry timeout would fail
    // an operation the host is still (successfully) running.
    final heavy = retryImages.isNotEmpty || retryFiles.isNotEmpty;
    final data = await _request(
      frame,
      timeout: row.kind == 'command'
          ? const Duration(seconds: 300)
          : (heavy
                ? const Duration(seconds: 120)
                : const Duration(seconds: 20)),
      statusFrame: true,
    );
    if (data == null || data['ok'] != true) {
      row.sendState = 'failed';
      if (data == null &&
          (row.kind != 'command' ||
              hostCapabilities.value['commandIdempotency'] == true)) {
        _uncertainPromptSends[rid] = frame;
      }
      _refold();
    }
  }

  /// User tapped 「放弃」 on a failed send: drop the optimistic row and the
  /// image bytes pinned for it (≤1.2MB per image until now — the only exit
  /// while staying in the session; leaving the session used to be the sole
  /// release path, lane-04 #3).
  void abandonSend(WorkItem row) {
    final rid = row.requestId;
    if (rid != null) {
      _pendingRows.remove(rid);
      _uncertainPromptSends.remove(rid);
      _sentImageBytes.remove(rid);
      _clientSends.remove(rid);
      _clientCommandFolded.remove(rid);
      _discardPendingProcessGroup(rid);
    }
    // Rebuild rather than dropping only the user row: its process placeholder
    // is a separate turnGroup row and must leave the timeline with it.
    _refold();
  }

  Future<String?> cancel() async {
    final sid = subscribedId.value;
    if (sid == null) return '未进入会话';
    cancelPending.value = true;
    try {
      final data = await _request({
        'type': 'work_cancel',
        'sessionId': sid,
      }, timeout: const Duration(seconds: 15));
      if (data == null) return '停止失败';
      // An interrupt pauses the host queue: nothing queued fires while the
      // user decides. Optimistically mirror it (the host also pushes
      // queue_state, which is authoritative).
      if (_hostQueue.queuedCount > 0) {
        _hostQueue = _hostQueue.copyWith(paused: true, running: false);
        _publishQueue();
      }
      return null;
    } finally {
      cancelPending.value = false;
    }
  }

  // ── pending queue actions ─────────────────────────────────────────────────

  /// Shared shell for the `queue_*` request frames: 15s timeout, host reason
  /// surfaced as the returned error text (null = accepted).
  Future<String?> _queueOp(
    String type, {
    String? itemId,
    String? text,
    String failText = '操作失败',
  }) async {
    if (!hostSupportsQueue) return '当前接收端不支持待发送队列';
    final sid = subscribedId.value;
    if (sid == null) return '未进入会话';
    final res = await _request({
      'type': type,
      'sessionId': sid,
      if (itemId != null) 'itemId': itemId,
      if (text != null) 'text': text,
    }, timeout: const Duration(seconds: 15), statusFrame: true);
    if (res == null) return failText;
    if (res['ok'] == false) return res['reason']?.toString() ?? failText;
    return null;
  }

  /// Ask the host for a fresh `queue_state` (also used on same-session
  /// re-entry — multi-device changes are otherwise only broadcast-driven).
  Future<String?> queueRefresh() =>
      _queueOp('queue_req', failText: '刷新队列失败');

  /// Replace the text of a queued item (attachments are host-retained; the
  /// caller checks [hostSupportsQueueEditAttachments] first).
  Future<String?> queueEdit(String itemId, String text) =>
      _queueOp('queue_edit', itemId: itemId, text: text, failText: '编辑失败');

  Future<String?> queueRemove(String itemId) =>
      _queueOp('queue_remove', itemId: itemId, failText: '删除失败');

  /// Send one queued item now: an explicit steer while the model runs, or an
  /// ordinary send when the queue is paused/idle.
  Future<String?> queueSendNow(String itemId) =>
      _queueOp('queue_send_now', itemId: itemId, failText: '发送失败');

  /// Resume a paused queue (explicit「继续」; a new ordinary send also resumes
  /// it host-side).
  Future<String?> queueResume() async {
    if (!hostSupportsQueueResume) return '当前接收端不支持恢复队列';
    return _queueOp('queue_resume', failText: '继续失败');
  }

  Future<String?> selectModel(
    String provider,
    String model,
    String? effort,
  ) async {
    final sid = subscribedId.value;
    if (sid == null) return '未进入会话';
    final frame = {
      'type': 'work_select_model',
      'sessionId': sid,
      'provider': provider,
      'model': model,
    };
    if (effort != null) frame['reasoningEffort'] = effort;
    final data = await _request(frame, timeout: const Duration(seconds: 15));
    if (data == null) return '切换失败';
    final selected = data['selected'];
    if (selected is Map) {
      currentModel.value = {
        'provider': selected['provider']?.toString() ?? provider,
        'model': selected['model']?.toString() ?? model,
        if (selected['reasoningEffort'] != null)
          'reasoningEffort': selected['reasoningEffort'].toString(),
      };
    }
    if (data['catalog'] is Map) _ingestCatalog(data['catalog'] as Map);
    return null;
  }

  /// 需求2:入口 sheet 预取与模型弹窗共用同一 in-flight Future——并发调用不
  /// 重复发帧,完成后字段归 null(下次调用重新拉)。host ack 里的 current 只在
  /// 带 sessionId 时回填,所以请求携带当前会话 id。
  Future<void>? _catalogInflight;
  Future<void> loadCatalog() {
    return _catalogInflight ??= _loadCatalogNow().whenComplete(
      () => _catalogInflight = null,
    );
  }

  Future<void> _loadCatalogNow() async {
    final sid = subscribedId.value;
    final data = await _request({
      'type': 'model_catalog_req',
      if (sid != null) 'sessionId': sid,
    }, timeout: const Duration(seconds: 12));
    if (data != null) _ingestCatalog(data);
  }

  /// 需求2:权限快照拉取(6 秒超时)。入口 sheet 预取与权限弹窗复用同一
  /// in-flight Future(同 [loadCatalog] 规则)。旧 host 静默丢弃未知类型 →
  /// 超时返回 null 且 permissionState 保持原值,不抛异常(UI 显示「插件需要
  /// 升级」);未进入会话同样返回 null。
  Future<WorkPermissionState?>? _permissionInflight;
  Future<WorkPermissionState?> loadPermission() {
    return _permissionInflight ??= _loadPermissionNow().whenComplete(
      () => _permissionInflight = null,
    );
  }

  Future<WorkPermissionState?> _loadPermissionNow() async {
    final sid = subscribedId.value;
    if (sid == null) return null;
    final data = await _request({
      'type': 'permission_catalog_req',
      'sessionId': sid,
    }, timeout: const Duration(seconds: 6));
    if (data == null || data['ok'] == false) return null;
    final parsed = _parsePermissionSnapshot(data);
    if (parsed != null) permissionState.value = parsed;
    return parsed;
  }

  /// 1.2.1:会话统计拉取(6 秒超时;入口 sheet 预取与上下文弹层复用同一
  /// in-flight Future,同 [loadPermission] 规则)。旧 host 对未知类型静默丢弃
  /// → 超时返回 null 且 sessionStats 保持原值(卡片显示「—」);未进入会话
  /// 同样返回 null。[force] 供二级卡打开时绕过复用直接刷新。
  Future<WorkSessionStats?>? _statsInflight;
  Future<WorkSessionStats?> loadSessionStats({bool force = false}) {
    if (force) _statsInflight = null;
    return _statsInflight ??= _loadSessionStatsNow().whenComplete(
      () => _statsInflight = null,
    );
  }

  /// 1.2.3: the subscribed session's Agent preset. The subscribe push normally
  /// already delivered it; this pull is the fallback for a push lost on a
  /// half-open link (and for hosts that only implement the request). Old hosts
  /// never ack the unknown frame — the 6s timeout just leaves the title plain.
  /// Never blocks the settings sheet.
  Future<void>? _presetInflight;
  Future<void> loadSessionPreset() {
    return _presetInflight ??= _loadSessionPresetNow().whenComplete(
      () => _presetInflight = null,
    );
  }

  Future<void> _loadSessionPresetNow() async {
    final sid = subscribedId.value;
    if (sid == null) return;
    final data = await _request({
      'type': 'session_preset_req',
      'sessionId': sid,
    }, timeout: const Duration(seconds: 6));
    if (data == null || data['ok'] == false) return;
    final preset = data['preset']?.toString() ?? '';
    if (preset.isEmpty || subscribedId.value != sid) return;
    _presetHints[sid] = preset;
    sessionPreset.value = preset;
  }

  Future<WorkSessionStats?> _loadSessionStatsNow() async {
    final sid = subscribedId.value;
    if (sid == null) return null;
    final data = await _request({
      'type': 'session_stats_req',
      'sessionId': sid,
    }, timeout: const Duration(seconds: 6));
    if (data == null || data['ok'] == false) return null;
    final parsed = WorkSessionStats.fromJson(data);
    // ack ok but no usable figure (old host answered an empty map): keep the
    // previous snapshot instead of blanking the card
    if (parsed.isEmpty) return null;
    sessionStats.value = parsed;
    return parsed;
  }

  /// 需求5:子代理列表拉取(6 秒超时;入口 sheet 预取与二级弹层刷新复用同一
  /// in-flight Future,同 [loadSessionStats] 规则)。旧 host 对未知类型静默丢
  /// 弃 → 超时返回 null 且 [subagents] 保持原值(null 时 UI 走本地兜底);未
  /// 进入会话同样返回 null。[force] 供二级弹层刷新按钮绕过复用。
  ///
  /// 帧名与 host 实现一致:`subagents_req`(ack data `{subagents,
  /// parentAvailable?}`),广播是 `subagents`。
  Future<List<WorkSubagent>?>? _subagentsInflight;
  Future<List<WorkSubagent>?> loadSubagents({bool force = false}) {
    if (force) _subagentsInflight = null;
    return _subagentsInflight ??= _loadSubagentsNow().whenComplete(
      () => _subagentsInflight = null,
    );
  }

  Future<List<WorkSubagent>?> _loadSubagentsNow() async {
    final sid = subscribedId.value;
    if (sid == null) return null;
    final data = await _request({
      'type': 'subagents_req',
      'sessionId': sid,
    }, timeout: const Duration(seconds: 6));
    if (data == null || data['ok'] == false) return null;
    if (subscribedId.value != sid) return null; // 期间已切走会话
    final parsed = _parseSubagents(data['subagents']);
    if (parsed == null) return null; // 没带列表:保持原值,不误清空
    subagents.value = parsed;
    return parsed;
  }

  /// `subagents` 数组 → [WorkSubagent] 列表。非 List 返回 null(缺字段 ≠
  /// 空列表);逐行防御:缺 id 跳过、重复 id 去重,其余字段容错。
  List<WorkSubagent>? _parseSubagents(Object? raw) {
    if (raw is! List) return null;
    final out = <WorkSubagent>[];
    final seen = <String>{};
    for (final r in raw) {
      final row = WorkSubagent.tryParse(r);
      if (row == null || !seen.add(row.id)) continue;
      out.add(row);
    }
    return WorkSubagent.sorted(out);
  }

  /// 需求5:标准子代理工具名 —— `subagent` / `subagent_fork`(dsh 没有叫
  /// `task` 的模型工具;`task_board_*` 是待办板,不算)。`task` 保留为兼容名。
  static bool isSubagentToolName(String name) {
    final n = name.toLowerCase();
    return n.contains('subagent') || n == 'task';
  }

  /// 需求5:旧 host 兜底 —— 从已折叠的 [WorkItem] 列表里抽子代理行。
  ///
  /// 数据来自两个形态:回合组行的 `group.toolRows`(带 `group.open` 判活)与
  /// 平铺的 `kind == 'tool'` 行(无组可依,只能看 [agentRunning])。`tool/result`
  /// 的文本是 `started subagent <id>` 时只算「已提交后台」——continuable 模式
  /// 下工具立即返回,**绝不能当完成**。
  static List<WorkSubagent> extractSubagents(
    List<WorkItem> items, {
    bool agentRunning = false,
  }) {
    final out = <WorkSubagent>[];
    final seen = <String>{};

    void consider(WorkItem t, {required bool groupOpen, required bool flat}) {
      final name = t.toolName ?? '';
      if (!isSubagentToolName(name)) return;
      final callId = (t.callId ?? '').trim();
      final id = callId.isNotEmpty ? callId : t.key;
      if (!seen.add(id)) return;
      final WorkSubagentState state;
      if (t.toolOk == null) {
        // 没有结果:回合组还开着 → 运行中;组已闭合/平铺行 → 已结束
        // (平铺且 agent 还在跑 = 进行中)。
        state = flat
            ? (agentRunning
                  ? WorkSubagentState.running
                  : WorkSubagentState.ended)
            : (groupOpen
                  ? WorkSubagentState.running
                  : WorkSubagentState.ended);
      } else if (t.toolOk == true) {
        final r = (t.resultText ?? '').trimLeft();
        state =
            (r.startsWith('started subagent ') ||
                r.startsWith('started background subagent job '))
            ? WorkSubagentState.started
            : WorkSubagentState.done;
      } else {
        state = WorkSubagentState.failed;
      }
      out.add(
        WorkSubagent(
          id: id,
          label: _subagentLabelFromCall(t, name, id),
          state: state,
          toolName: name,
          seq: t.seq,
        ),
      );
    }

    for (final row in items) {
      if (row.kind == 'turnGroup' && row.group != null) {
        final open = row.group!.open;
        for (final t in row.group!.toolRows) {
          consider(t, groupOpen: open, flat: false);
        }
      } else if (row.kind == 'tool') {
        consider(row, groupOpen: false, flat: true);
      }
    }
    return WorkSubagent.sorted(out);
  }

  /// 本地兜底行的标题:arguments(JSON 字符串)依次取
  /// description → name → prompt 首行,再退 toolName → callId 前 8 位。
  static String _subagentLabelFromCall(
    WorkItem row,
    String toolName,
    String id,
  ) {
    String? pick;
    final args = row.argsText;
    if (args != null && args.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(args);
        if (decoded is Map) {
          for (final key in const ['description', 'name', 'prompt']) {
            final v = decoded[key];
            if (v is String && v.trim().isNotEmpty) {
              pick = v.split('\n').first;
              break;
            }
          }
        }
      } catch (_) {
        // arguments 不是合法 JSON:继续走 toolName 兜底,不抛。
      }
    }
    final label = pick ?? (toolName.isEmpty ? null : toolName);
    return WorkSubagent.cleanLabel(label, id);
  }

  /// PermissionSnapshot(ack data)→ [WorkPermissionState];缺 options 字段视为
  /// 非法快照返回 null(保持 permissionState 原值)。
  WorkPermissionState? _parsePermissionSnapshot(Map data) {
    final rawOptions = data['options'];
    if (rawOptions is! List) return null;
    final options = <WorkPermissionOption>[];
    for (final o in rawOptions) {
      if (o is! Map) continue;
      final value = o['value']?.toString() ?? '';
      if (value.isEmpty) continue;
      options.add(
        WorkPermissionOption(
          value: value,
          name: o['name']?.toString() ?? value,
          description: o['description']?.toString(),
        ),
      );
    }
    return WorkPermissionState(
      options: options,
      current: data['current']?.toString() ?? '',
      defaultPreset: data['defaultPreset']?.toString(),
      writable: data['writable'] == true,
    );
  }

  /// 需求2:切换会话权限档位。返回 null = 成功(快照 current 已随 ack 的
  /// selected 并入 permissionState);非 null = host reason 文案。30 秒超时
  /// (电脑端经由 /permission 命令执行,比普通 ack 慢);statusFrame:true 保留
  /// ok/reason 信封——失败原因必须能透传给 UI。
  Future<String?> selectPermission(String value) async {
    final sid = subscribedId.value;
    if (sid == null) return '未进入会话';
    final data = await _request(
      {'type': 'work_select_permission', 'sessionId': sid, 'permission': value},
      timeout: const Duration(seconds: 30),
      statusFrame: true,
    );
    if (data == null) return '切换失败';
    if (data['ok'] != true) {
      final reason = data['reason'];
      return reason is String && reason.isNotEmpty ? reason : '切换失败';
    }
    final selected = data['selected']?.toString() ?? '';
    // ack 带回的是完整快照（折叠后表达能力的变化可能增删档位），整体替换优先；
    // selected 是权威当前值，快照 current 理论上一致，仍以 ack 字段修正一次。
    final parsed = _parsePermissionSnapshot(data);
    if (parsed != null) {
      permissionState.value = selected.isEmpty
          ? parsed
          : parsed.copyWith(current: selected);
    } else {
      final cur = permissionState.value;
      if (selected.isNotEmpty && cur != null) {
        permissionState.value = cur.copyWith(current: selected);
      }
    }
    return null;
  }

  // ── slash commands & @-mentions (composer support) ────────────────────────

  List<WorkCommandInfo>? _commandsCache;
  DateTime _commandsFetchedAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// A `skillsError` means "could not tell right now" (blank/unprojected
  /// session, transient host error) — it must NOT be cached as an
  /// authoritative empty skill list, so the next `/` open refetches.
  bool _skillsTransient = false;

  /// Skill names currently known from the fetched slash catalog. Empty before
  /// the first load — callers must treat "unknown" as "leave the row alone".
  Set<String> _skillCatalogNames() {
    final cache = _commandsCache;
    if (cache == null) return const <String>{};
    return {
      for (final c in cache)
        if (c.isSkill) c.name,
    };
  }

  /// `'skill'` when [text] starts with an EXACT `/name` token whose name is a
  /// known skill; null otherwise. Deliberately exact (no prefix guessing): a
  /// hand-typed `/code-rev` is not `/code-review`, and a normal user message
  /// must never be re-typed as a skill bubble.
  static String? _skillSlashKindForText(String text, Set<String> skillNames) {
    if (skillNames.isEmpty) return null;
    final t = text.trimLeft();
    if (!t.startsWith('/')) return null;
    final token = t.substring(1).split(RegExp(r'\s+')).first;
    if (token.isEmpty) return null;
    return skillNames.contains(token) ? 'skill' : null;
  }

  /// Re-type already-loaded user rows once the slash catalog arrives: durable
  /// history (restart / cache hydration) has no local send metadata, so a
  /// skill message would otherwise render as a plain bubble. Only rows whose
  /// slashKind is still null are touched — an explicit `command`/`skill` from
  /// the send path always wins.
  void _backfillSkillSlashKinds() {
    final names = _skillCatalogNames();
    if (names.isEmpty) return;
    var changed = false;
    for (final row in items.value) {
      if (row.kind != 'user' || row.slashKind != null) continue;
      if (_skillSlashKindForText(row.text, names) == null) continue;
      row.slashKind = 'skill';
      changed = true;
    }
    if (changed) items.value = [...items.value];
  }

  /// Host slash catalog for the popup: commands + user-invocable skills, merged
  /// into one list (commands first, then skills, each by name). 60s cache; the
  /// host pushes commands_changed to invalidate; a transient skills error
  /// forces a refetch on the next open. Stale results beat none.
  Future<List<WorkCommandInfo>?> loadCommands({bool force = false}) async {
    if (!force &&
        _commandsCache != null &&
        !_skillsTransient &&
        DateTime.now().difference(_commandsFetchedAt) <
            const Duration(seconds: 60)) {
      return _commandsCache;
    }
    final sid = subscribedId.value ?? '';
    final data = await _request({
      'type': 'commands_list',
      'sessionId': sid,
    }, timeout: const Duration(seconds: 8));
    if (data == null) return _commandsCache;
    final list = data['commands'];
    if (list is List) {
      final commands = list
          .whereType<Map>()
          .map(
            (c) => WorkCommandInfo(
              name: c['name']?.toString() ?? '',
              description: c['description']?.toString(),
              aliases:
                  (c['aliases'] as List?)?.map((a) => a.toString()).toList() ??
                  const [],
              attachments: c['attachments'] == true,
              hint: c['hint']?.toString(),
              inputMode: c['inputMode']?.toString(),
            ),
          )
          .where((c) => c.name.isNotEmpty)
          .toList();
      final rawSkills = data['skills'];
      final skills = (rawSkills is List ? rawSkills : const [])
          .whereType<Map>()
          .map(
            (s) => WorkCommandInfo(
              name: s['name']?.toString() ?? '',
              description: s['description']?.toString(),
              kind: WorkSlashKind.skill,
              modelInvocable: s['modelInvocable'] != false,
              whenToUse: s['whenToUse']?.toString(),
              inputMode: s['inputMode']?.toString(),
            ),
          )
          .where((s) => s.name.isNotEmpty)
          .toList();
      // Old hosts omit `skills` entirely (never supported); a present
      // skillsError means transient failure → do not pin the empty list.
      final skillsError = data['skillsError']?.toString() ?? '';
      _skillsTransient = rawSkills == null && skillsError.isNotEmpty;
      _commandsCache = [...commands, ...skills];
      _commandsFetchedAt = DateTime.now();
      // The catalog just became authoritative about skill names — re-type any
      // durable skill message already in the list (App restart case) and
      // rebuild so the fold picks the same rule up for future rows.
      _backfillSkillSlashKinds();
      if (items.value.isNotEmpty) _refold();
    }
    return _commandsCache;
  }

  /// @-mention candidates for the current composer query (files under the
  /// session cwd + referenced sessions, merged host-side).
  Future<WorkMentionResult?> mentionQuery(String query) async {
    final sid = subscribedId.value;
    if (sid == null) return null;
    final data = await _request({
      'type': 'mention_query',
      'sessionId': sid,
      'query': query,
    }, timeout: const Duration(seconds: 9));
    if (data == null) return null;
    return WorkMentionResult(
      files: (data['files'] as List? ?? [])
          .whereType<Map>()
          .map(
            (f) => WorkMentionFile(
              path: f['path']?.toString() ?? '',
              kind: f['kind'] == 'directory' ? 'directory' : 'file',
            ),
          )
          .where((f) => f.path.isNotEmpty)
          .toList(),
      sessions: (data['sessions'] as List? ?? [])
          .whereType<Map>()
          .map(
            (s) => WorkMentionSession(
              label: s['label']?.toString() ?? '',
              title: s['title']?.toString(),
              mention: s['mention']?.toString() ?? '',
            ),
          )
          .where((s) => s.mention.isNotEmpty)
          .toList(),
      degraded: data['degraded']?.toString(),
    );
  }

  void _ingestCatalog(Map data) {
    final groups = <WorkModelGroup>[];
    for (final g in (data['groups'] as List? ?? [])) {
      if (g is! Map) continue;
      final models = <WorkModelInfo>[];
      for (final m in (g['models'] as List? ?? [])) {
        if (m is! Map) continue;
        final efforts = <WorkEffortInfo>[];
        final r = m['reasoning'];
        if (r is Map) {
          for (final e in (r['efforts'] as List? ?? [])) {
            if (e is Map) {
              efforts.add(
                WorkEffortInfo(
                  id: e['id']?.toString() ?? '',
                  name: e['name']?.toString(),
                  description: e['description']?.toString(),
                ),
              );
            }
          }
        }
        models.add(
          WorkModelInfo(
            id: m['id']?.toString() ?? '',
            name: m['name']?.toString() ?? m['id']?.toString() ?? '',
            description: m['description']?.toString(),
            efforts: efforts,
            defaultEffort: r is Map ? r['defaultEffort']?.toString() : null,
          ),
        );
      }
      groups.add(
        WorkModelGroup(
          id: g['id']?.toString() ?? '',
          name: g['name']?.toString() ?? '',
          models: models,
        ),
      );
    }
    final failures = ((data['failures'] as List? ?? []))
        .map(
          (f) => f is Map
              ? '${f['name'] ?? f['id']}: ${f['message'] ?? ''}'
              : f.toString(),
        )
        .toList();
    catalog.value = WorkModelCatalog(
      groups: groups,
      defaultSelection: data['default'] is Map
          ? (data['default'] as Map).cast<String, String>()
          : null,
      failures: failures,
    );
    // 需求2:host ack 新增可选 current(本会话实际生效模型)——回填覆盖兜底;
    // 无该字段(旧 host)保持 currentModel 现状,弹层 initState 走
    // defaultSelection 兜底。provider/model 缺一不可。
    final cur = data['current'];
    if (cur is Map) {
      final provider = cur['provider']?.toString() ?? '';
      final model = cur['model']?.toString() ?? '';
      if (provider.isNotEmpty && model.isNotEmpty) {
        currentModel.value = {
          'provider': provider,
          'model': model,
          if (cur['reasoningEffort'] != null)
            'reasoningEffort': cur['reasoningEffort'].toString(),
        };
      }
    }
  }

  Future<List<WorkFileEntry>?> listFiles(String path) async {
    final sid = subscribedId.value;
    if (sid == null) return null;
    final data = await _request({
      'type': 'file_list',
      'sessionId': sid,
      'path': path,
    });
    if (data == null) return null;
    return ((data['entries'] as List? ?? []))
        .whereType<Map>()
        .map(
          (e) => WorkFileEntry(
            name: e['name']?.toString() ?? '',
            type: e['type']?.toString() ?? 'file',
            size: (e['size'] as num?)?.toInt(),
            mtimeMs: (e['mtimeMs'] as num?)?.toInt(),
          ),
        )
        .toList();
  }

  /// 递归搜索会话工作目录（host `file_search`，1.2.2）。
  ///
  /// [query] 为空 = 返回整棵目录树里的全部文件，供「一键下载全部 / 增量更新」
  /// 批量比对；[limit] 上限由 host 再夹到 2000。旧 host 不认识该消息 → 永远
  /// 不回 ack → 这里超时返回 null，调用方必须有「旧 host 不支持」的兜底文案
  /// （不能把 null 当空目录）。
  Future<WorkFileSearchResult?> searchFiles(
    String query, {
    String path = '.',
    int limit = 200,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final sid = subscribedId.value;
    if (sid == null) return null;
    final data = await _request({
      'type': 'file_search',
      'sessionId': sid,
      'query': query,
      'path': path,
      'limit': limit,
    }, timeout: timeout);
    if (data == null) return null;
    final entries = ((data['entries'] as List? ?? []))
        .whereType<Map>()
        .map(
          (e) => WorkFileSearchEntry(
            path: e['path']?.toString() ?? e['name']?.toString() ?? '',
            name: e['name']?.toString() ?? '',
            type: e['type']?.toString() ?? 'file',
            size: (e['size'] as num?)?.toInt(),
            mtimeMs: (e['mtimeMs'] as num?)?.toInt(),
          ),
        )
        .where((e) => e.path.isNotEmpty)
        .toList();
    return WorkFileSearchResult(
      entries: entries,
      truncated: data['truncated'] == true,
    );
  }

  String currentWorkspaceName() {
    final sid = subscribedId.value;
    if (sid == null) return '默认工作区';
    for (final s in sessions.value) {
      if (s.sessionId == sid && s.cwd != null && s.cwd!.isNotEmpty) {
        return cwdBaseName(s.cwd!) ?? s.cwd!;
      }
    }
    return sid.length > 8 ? sid.substring(0, 8) : sid;
  }

  /// Basename of a cwd — used as the session-list group DISPLAY-name  /// fallback (registry title first) and by the devices sheet's "same
  /// project" tier. NOT the list's group key anymore: the key is
  /// [normPath] (contract A1), which matches the desktop's
  /// resolveWorkspaceId byte-for-byte.
  static String? cwdBaseName(String cwd) {
    final parts = cwd
        .replaceAll('\\', '/')
        .split('/')
        .where((p) => p.isNotEmpty)
        .toList();
    return parts.isNotEmpty ? parts.last : null;
  }

  /// One display-name rule for a workspace row (registry title first, else the
  /// cwd basename). Shared by [buildSessionGroups] and the rename dialog so
  /// the "unchanged"/duplicate checks compare exactly what the header shows.
  static String workspaceDisplayTitle(WorkWorkspaceRow w) {
    final t = w.title?.trim() ?? '';
    return t.isNotEmpty ? t : (cwdBaseName(w.path) ?? w.path);
  }

  /// Session-list group-key normalization (contract A1). BYTE-FOR-BYTE
  /// equivalent of the host's `norm` inside resolveWorkspaceId
  /// (packages/phone-lens/src/work/bridge.ts:2236):
  /// `p.replace(/[\\/]+/g, "/").replace(/\/+$/, "").toLowerCase()`.
  /// 等价要求写死：任何一侧口径漂移（多/少折叠一段尾斜杠、大小写差异）都
  /// 会让 App 组键与 registry path 对不上 → registry 组永远 0 成员，其 '+'
  /// 回落 bare cwd createSession → 电脑端 resolveWorkspaceId 匹配失败 →
  /// 会话在电脑端落 ungrouped。
  static String normPath(String p) {
    if (p.isEmpty) return p; // 空串返回空串（host resolveWorkspaceId 的 !target 同款防空）
    return p
        .replaceAll(RegExp(r'[\\/]+'), '/')
        .replaceAll(RegExp(r'/+$'), '')
        .toLowerCase();
  }

  /// The trailing pseudo-group that catches every session whose cwd has no
  /// registry bucket (desktop-tree "未分组" partition parity; user ruling
  /// 2026-11-21). Fixed key so lens.workGroupExpand fold memory sticks.
  static const String ungroupedGroupKey = 'ungrouped';

  /// Pure grouping for the session list (unit-testable; the UI renders this
  /// verbatim). Contract A1 semantics:
  /// · registry rows seed buckets FIRST — a session whose normPath(cwd)
  ///   equals normPath(registry.path) folds into that bucket, so a 0-member
  ///   registry row still renders (empty-group hardening, V1 P6);
  /// · every UNMATCHED session (any cwd, or no cwd at all) folds into the
  ///   single trailing [ungroupedGroupKey] pseudo-group — the old
  ///   per-basename buckets and the literal-'其他' catch-all are gone
  ///   (user ruling: one "未分组" group, pinned last, no "+" since there is
  ///   no single cwd to create a session in; members show their cwd basename
  ///   via the tile subtitle);
  /// · display name = registry title first → cwd basename; representative
  ///   path ("+" target) = registry path first → first member's cwd —
  ///   createSession(repPath) closes the loop through the host's
  ///   resolveWorkspaceId, which maps that cwd back onto the registry row;
  /// · sort: the ungrouped pseudo-group is always LAST; the rest — member
  ///   buckets by newest member updatedAt desc, 0-member buckets trail by
  ///   display name;
  /// · [query] (already lower-cased by the caller) filters 0-member
  ///   registry buckets by title/path — an empty group only shows while it
  ///   matches the search, member buckets always show (their members
  ///   matched).
  static List<WorkSessionGroup> buildSessionGroups(
    List<WorkSessionRow> rows,
    List<WorkWorkspaceRow> workspaces, {
    String query = '',
  }) {
    final q = query.toLowerCase();
    final drafts = <String, _SessionGroupDraft>{};
    final byWorkspaceId = <String, String>{};
    for (final ws in workspaces) {
      final key = normPath(ws.path);
      if (key.isEmpty) continue;
      final title = workspaceDisplayTitle(ws);
      drafts[key] = _SessionGroupDraft(
        key: key,
        title: title,
        repPath: ws.path,
        registry: true,
      );
      if (ws.workspaceId.isNotEmpty) byWorkspaceId[ws.workspaceId] = key;
    }
    for (final r in rows) {
      // 桌面 tree.ts sessionVisible() parity:blank 会话(create 后从未
      // turn/start 的暂存会话)只在桌面「当前选中」时可见;列表页没有选中
      // 态 → 一律不渲染。dsh 要到首个 turn/start 才把会话落盘,退出未发言
      // 的空白会话后,它就成了电脑端看不到、readSession 也读不到的「伪会话」
      // ——列出来只会让用户点进一个加载失败的壳。
      // 注意:只在这里(渲染分组)过滤,不剪 sessions.value —— 聊天页标题/
      // cwd 查询与缓存 markComplete 仍需要这一行。
      if (r.blank) continue;
      // 0.4.0+ 优先按宿主下发的 workspaceId（多目录 workspace 的 cwd 可能
      // 不等于主目录）；没有或对不上时回退按 cwd 匹配（旧 host 口径不变）。
      String? matchedKey;
      final wid = r.workspaceId;
      if (wid != null && wid.isNotEmpty) {
        final k = byWorkspaceId[wid];
        if (k != null && drafts.containsKey(k)) matchedKey = k;
      }
      if (matchedKey == null) {
        final cwd = r.cwd;
        final key = (cwd != null && cwd.isNotEmpty) ? normPath(cwd) : '';
        if (key.isNotEmpty && drafts.containsKey(key)) matchedKey = key;
      }
      final d = matchedKey != null ? drafts[matchedKey] : null;
      if (d != null) {
        d.members.add(r);
      } else {
        // bare-cwd session (no registry bucket) → the single trailing
        // ungrouped pseudo-group (created on demand)
        (drafts[ungroupedGroupKey] ??= _SessionGroupDraft(
          key: ungroupedGroupKey,
          title: '未分组',
        )).members.add(r);
      }
    }
    final out = <WorkSessionGroup>[];
    for (final d in drafts.values) {
      if (d.members.isEmpty &&
          (!d.registry ||
              (q.isNotEmpty &&
                  !(d.title.toLowerCase().contains(q) ||
                      (d.repPath ?? '').toLowerCase().contains(q))))) {
        continue;
      }
      out.add(
        WorkSessionGroup(
          key: d.key,
          title: d.title,
          repPath: d.repPath,
          members: List<WorkSessionRow>.of(d.members),
        ),
      );
    }
    out.sort((a, b) {
      if (a.key == ungroupedGroupKey) return 1;
      if (b.key == ungroupedGroupKey) return -1;
      final aHas = a.members.isNotEmpty;
      final bHas = b.members.isNotEmpty;
      if (aHas != bHas) return aHas ? -1 : 1;
      if (!aHas) return a.title.toLowerCase().compareTo(b.title.toLowerCase());
      var aNew = 0;
      for (final m in a.members) {
        if (m.updatedAt > aNew) aNew = m.updatedAt;
      }
      var bNew = 0;
      for (final m in b.members) {
        if (m.updatedAt > bNew) bNew = m.updatedAt;
      }
      return bNew.compareTo(aNew);
    });
    return out;
  }

  /// cwd of the session being viewed (from the sessions list; same lookup as
  /// _Title). null = unknown / not subscribed.
  String? currentSessionCwd() {
    final sid = subscribedId.value;
    if (sid == null) return null;
    for (final r in sessions.value) {
      if (r.sessionId == sid) {
        final cwd = r.cwd;
        return (cwd == null || cwd.isEmpty) ? null : cwd;
      }
    }
    return null;
  }

  /// Per-viewer three-tier emphasis for the devices sheet (lane-08 §5):
  /// 0 = watching THIS session, 1 = same project (cwd basename) another
  /// session, 2 = other session / list page, 3 = offline. A null cwd on
  /// either side never counts as "same project".
  int deviceTier(WorkDeviceRow row) {
    if (!row.online) return 3;
    final mySid = subscribedId.value;
    final theirSid = row.sessionId;
    if (theirSid != null && theirSid == mySid) return 0;
    final myCwd = currentSessionCwd();
    final theirCwd = row.cwd;
    if (theirSid != null && myCwd != null && theirCwd != null) {
      final mine = cwdBaseName(myCwd);
      final theirs = cwdBaseName(theirCwd);
      if (mine != null && mine == theirs) return 1;
    }
    return 2;
  }

  /// 完整下载工作区中的某个文件到手机沙盒,并记录到已下载历史。
  ///
  /// The remotePath's directory structure rides into the local layout
  /// (`work_downloads/<ws>/src/README.md`), so two same-named files in
  /// different subfolders no longer overwrite each other (recheck-5: the old
  /// flat layout shared one localPath, silently swapping contents and making
  /// one delete kill both records). Escape segments ('', '.', '..') are
  /// dropped; every segment gets the same illegal-char replacement as the
  /// workspace/file names. Old records (flat localPath) keep working — they
  /// store absolute paths, no migration.
  /// [onProgress] 每读完一块回调一次（累计字节 + 远端总大小；总大小来自
  /// host `file_read` ack 的 `totalSize`，首块前为 null）。1.2.2 的进度圈、
  /// 全局下载管理器都靠它。回调只读，不应在回调里 await。
  ///
  /// [remoteMtimeMs] 由调用方从 file_list/file_search 带入，写进下载记录；
  /// 不传时用 ack 里的 mtimeMs 兜底（旧 host 无此字段则记录为 null）。
  Future<String?> downloadFile(
    String remotePath, {
    required String workspaceName,
    required LensStore store,
    void Function(int receivedBytes, int? totalBytes)? onProgress,
    int? remoteMtimeMs,
  }) async {
    final sid = subscribedId.value;
    if (sid == null) return null;
    IOSink? sink;
    File? targetFile;
    File? partFile;
    try {
      final docsDir =
          await (documentsDirForTest?.call() ??
              getApplicationDocumentsDirectory());
      final safeWorkspace = workspaceName.replaceAll(
        RegExp(r'[\\/:*?"<>|]'),
        '_',
      );
      final segments = remotePath
          .replaceAll('\\', '/')
          .split('/')
          .where((s) => s.isNotEmpty && s != '.' && s != '..')
          .toList();
      final safeFileName = _sanitizeDownloadSegment(
        segments.isEmpty ? 'file' : segments.last,
      );
      Directory dir = Directory(
        '${docsDir.path}/work_downloads/$safeWorkspace',
      );
      for (final seg
          in (segments.length > 1
              ? segments.sublist(0, segments.length - 1)
              : const <String>[])) {
        dir = Directory('${dir.path}/${_sanitizeDownloadSegment(seg)}');
      }
      if (!dir.existsSync()) {
        await dir.create(recursive: true);
      }
      targetFile = File('${dir.path}/$safeFileName');
      // 1.2.2: write to `<target>.part`, swap in only after the stream ends.
      // The old code deleted the existing copy up front, so a failed refresh
      // left the user with nothing. The .part name also makes a crash/close
      // distinguishable from a complete download.
      partFile = File('${targetFile.path}.part');
      if (partFile.existsSync()) {
        try {
          partFile.deleteSync();
        } catch (_) {}
      }

      sink = partFile.openWrite();
      int offset = 0;
      int totalBytes = 0;
      int? totalSize;
      int? mtimeMs = remoteMtimeMs;
      bool done = false;

      while (!done) {
        final res = await _request({
          'type': 'file_read',
          'sessionId': sid,
          'path': remotePath,
          'offsetBytes': offset,
          'lengthBytes': 256 * 1024,
        }, timeout: const Duration(seconds: 30));

        if (res == null || res['dataBase64'] == null) {
          throw Exception('读取中断');
        }

        final b64 = res['dataBase64']?.toString() ?? '';
        final bytes = base64Decode(b64);
        if (bytes.isNotEmpty) {
          sink.add(bytes);
          totalBytes += bytes.length;
        }
        final bytesRead = (res['bytesRead'] as num?)?.toInt() ?? bytes.length;
        offset += bytesRead;
        final ts = (res['totalSize'] as num?)?.toInt();
        if (ts != null && ts >= 0) totalSize = ts;
        final mt = (res['mtimeMs'] as num?)?.toInt();
        if (mt != null) mtimeMs = mt;
        onProgress?.call(totalBytes, totalSize);

        if (res['eof'] == true || bytes.isEmpty || bytesRead == 0) {
          done = true;
        }
      }
      await sink.flush();
      await sink.close();
      sink = null;

      // swap the finished .part in. Deleting the stale copy first keeps this
      // portable (Windows rename refuses an existing target); the window is one
      // syscall wide and the new bytes are already fully on disk.
      if (targetFile.existsSync()) {
        try {
          targetFile.deleteSync();
        } catch (_) {}
      }
      await partFile.rename(targetFile.path);
      partFile = null;

      final item = WorkDownloadItem(
        id: const Uuid().v4(),
        workspace: workspaceName,
        remotePath: remotePath,
        localPath: targetFile.path,
        fileName: safeFileName,
        size: totalBytes,
        downloadedAt: DateTime.now().millisecondsSinceEpoch,
        remoteMtimeMs: mtimeMs,
      );
      await store.addWorkDownload(item);
      return targetFile.path;
    } catch (_) {
      return null;
    } finally {
      // close an interrupted sink BEFORE deleting, or Windows may hold the
      // file open. Only the .part is ours to clean: if the swap already
      // happened the target is a complete file even when recording failed,
      // and deleting it would re-create the "refresh lost the old copy" bug
      // this layout removed.
      try {
        await sink?.flush();
        await sink?.close();
      } catch (_) {}
      if (partFile != null && partFile.existsSync()) {
        try {
          partFile.deleteSync();
        } catch (_) {}
      }
    }
  }

  /// One path segment of a download target: illegal chars replaced, and a
  /// hard length cap with a short hash tail so a pathological 300-char name
  /// can't blow past Android's 255-byte NAME_MAX.
  static String _sanitizeDownloadSegment(String raw) {
    var s = raw.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
    if (s.isEmpty) s = '_';
    const maxLen = 96;
    if (s.length <= maxLen) return s;
    final hash = s.hashCode.toUnsigned(32).toRadixString(16).padLeft(8, '0');
    return '${s.substring(0, maxLen)}~$hash';
  }
}
