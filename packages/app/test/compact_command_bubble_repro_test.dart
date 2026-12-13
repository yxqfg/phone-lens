// compact_command_bubble_repro_test.dart
//
// 回归：手机发送 `/compact`（压缩上下文）后，时间线上必须保留**恰好一条**
// 黄框命令气泡（_CommandBubble），并且看得见。
//
// 事件序列取自本机真实 dsh 会话日志(~/.dsh/sessions/.../session-902f15ec-.../
// session.v4.jsonl.zstd，2026-12-12 00:11 那次 /compact，seq 694–723)，长文本/
// 长数组已截断、结构原样：
//   command/run(695) → compaction/start|summary|end(696–699)
//   + 压缩摘要 user/message(698, source.kind=compact-checkpoint)
//   → command/done(700) → (34s 后) 用户新消息开启 turn 15(701–722)
//
// host 侧语义(packages/phone-lens/src/work/bridge.ts)在 _FakeHost 里按源码复刻：
// - command/run|command/done 是 durable journal 事件，**不走 live 转发**
//   (TAPPED_EVENTS 只有 agent 层事件)：手机靠 ① work_send 的 ack(携带
//   command 结果) settle 乐观行，② tail refresh(history_page → 不带 reqId 的
//   session_snapshot 帧)或订阅快照拿到它们；
// - filterEvents：source.kind != 'user' 的 user/message 一律过滤
//   (压缩摘要 698 因此到不了手机)；
// - dsh 侧(dsh-agent-loop agent.ts runMaintenance)：/compact 维护期间 agent
//   status 对外恒为 idle，**不发 agent/status** → 压缩期间手机不会被
//   session_state 触发 tail refresh；只有回前台(kick)/重连才会重订。
//
// pump 基建沿用 work_command_bubble_test(本地回环 ws 握手 + sendSinkForTest
// + feedFrameForTest)与 work_glass_global_test(不用 pumpAndSettle)。
//
// 现状(2026-12-12)：A/B 两组是「/compact 后命令气泡恰好一条且可见」的回归；
// C1 在修复前稳定失败(别名 /压缩 出现两条)，work_store 的 command/run 分支
// 加了「唯一一条仍在发送中的乐观命令行」兜底后转绿。
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart' show LensStore;
import 'package:lens_mate/core/global_link.dart';
import 'package:lens_mate/core/work_cache.dart';
import 'package:lens_mate/features/work/work_screen.dart';
import 'package:lens_mate/features/work/work_store.dart';

/// 真实 journal 片段(seq 694–723)。压缩前的历史用 [kHistory] 代替。
const List<Map<String, dynamic>> kRealTail = [
<String, dynamic>{
    "type": "turn/end",
    "seq": 694,
    "time": 1797005480567,
    "data": <String, dynamic>{
      "turn": 14,
      "reason": <String, dynamic>{
        "kind": "completed",
      },
    },
  },
<String, dynamic>{
    "type": "command/run",
    "seq": 695,
    "time": 1797005489785,
    "data": <String, dynamic>{
      "commandId": "cmd-3b7f646f-1",
      "name": "compact",
      "args": "",
      "source": <String, dynamic>{
        "kind": "user",
      },
    },
  },
<String, dynamic>{
    "type": "compaction/start",
    "seq": 696,
    "time": 1797005489788,
    "data": <String, dynamic>{
      "compactionId": "a16fb7b8-4467-4672-9ac6-123edcac965d",
      "sourceCommandId": "cmd-3b7f646f-1",
      "turn": null,
    },
  },
<String, dynamic>{
    "type": "compaction/summary",
    "seq": 697,
    "time": 1797005515983,
    "data": <String, dynamic>{
      "compactionId": "a16fb7b8-4467-4672-9ac6-123edcac965d",
      "sourceCommandId": "cmd-3b7f646f-1",
      "summary": <dynamic>[
        <String, dynamic>{
          "type": "text",
          "text": "## Primary Request and Intent\n- 学生要准备考研政治选择题的答题存档；起始指令是「肖八第 3 套准备」，随后给了 7 张图片（第 1 张是答案，其余 6 张是题页，Q1–33），要求用 obsidian 的读写工具、把题分派给七八个到十几个子智能体。\n- 更正错误清单（用户原话）：「我只错了第 3 题，第 5 题，第 6 题，第 7 题，第 8 题，第 9 题，第 1…(截断)",
        },
      ],
      "rawOutput": <dynamic>[
        <String, dynamic>{
          "type": "text",
          "text": "## Primary Request and Intent\n- 学生要准备考研政治选择题的答题存档；起始指令是「肖八第 3 套准备」，随后给了 7 张图片（第 1 张是答案，其余 6 张是题页，Q1–33），要求用 obsidian 的读写工具、把题分派给七八个到十几个子智能体。\n- 更正错误清单（用户原话）：「我只错了第 3 题，第 5 题，第 6 题，第 7 题，第 8 题，第 9 题，第 1…(截断)",
        },
      ],
      "llmStreamCall": true,
      "shadowedRange": <String, dynamic>{
        "start": 363,
        "end": 689,
      },
      "shadowedSeqs": <dynamic>[
        363,
        356,
        369,
        370,
      ],
      "shadowedTokenCount": 51163,
      "provider": "magpie",
      "model": "commandcode/deepseek/deepseek-v4.1-flash",
      "maxTokens": 65536,
      "usage": <String, dynamic>{
        "inputTokens": 97781,
        "outputTokens": 2130,
        "totalTokens": 99911,
      },
    },
  },
<String, dynamic>{
    "type": "user/message",
    "seq": 698,
    "time": 1797005515984,
    "data": <String, dynamic>{
      "content": <dynamic>[
        <String, dynamic>{
          "type": "text",
          "text": "This is an automatically generated checkpoint condensing an earlier span of the conversation to free up context. Treat the captured context as established background and build on it without restating …(截断)",
        },
        <String, dynamic>{
          "type": "text",
          "text": "## Primary Request and Intent\n- 学生要准备考研政治选择题的答题存档；起始指令是「肖八第 3 套准备」，随后给了 7 张图片（第 1 张是答案，其余 6 张是题页，Q1–33），要求用 obsidian 的读写工具、把题分派给七八个到十几个子智能体。\n- 更正错误清单（用户原话）：「我只错了第 3 题，第 5 题，第 6 题，第 7 题，第 8 题，第 9 题，第 1…(截断)",
        },
        <String, dynamic>{
          "type": "text",
          "text": "</compacted-summary>",
        },
      ],
      "source": <String, dynamic>{
        "kind": "compact-checkpoint",
        "compactionId": "a16fb7b8-4467-4672-9ac6-123edcac965d",
        "sourceCommandId": "cmd-3b7f646f-1",
      },
      "role": "user",
      "id": "abfd796f-d296-4c5d-8e22-93226e6085e2",
    },
  },
<String, dynamic>{
    "type": "compaction/end",
    "seq": 699,
    "time": 1797005515984,
    "data": <String, dynamic>{
      "compactionId": "a16fb7b8-4467-4672-9ac6-123edcac965d",
      "sourceCommandId": "cmd-3b7f646f-1",
      "turn": null,
    },
  },
<String, dynamic>{
    "type": "command/done",
    "seq": 700,
    "time": 1797005515987,
    "data": <String, dynamic>{
      "commandId": "cmd-3b7f646f-1",
      "kind": "success",
      "text": "Compacted 105 history items (~51163 tokens).",
      "sourceEventSeq": 697,
    },
  },
<String, dynamic>{
    "type": "agent/inbox/spliced",
    "seq": 701,
    "time": 1797005550734,
    "data": <String, dynamic>{
      "target": "next-turn",
      "start": 0,
      "inserted": <dynamic>[
        <String, dynamic>{
          "content": <dynamic>[
            <String, dynamic>{
              "type": "text",
              "text": "你来讲一下第 3 题怎么错了。注意，你不用改已经归档好的内容，你就跟我讲一下，我不想翻已经归档的笔记了，电脑不在，在我，我在床上，电脑在另一边，你直接跟我把归档的内容讲一遍就行",
            },
          ],
          "source": <String, dynamic>{
            "kind": "user",
            "rpcId": "bf72aee6-ceef-455c-85a1-9185155d5ef0",
            "clientTimeZone": "Asia/Shanghai",
          },
          "role": "user",
          "id": "353e80e3-0de7-4170-82ca-791a45c976ab",
        },
      ],
    },
  },
<String, dynamic>{
    "type": "turn/start",
    "seq": 702,
    "time": 1797005550735,
    "data": <String, dynamic>{
      "turn": 15,
    },
  },
<String, dynamic>{
    "type": "agent/inbox/spliced",
    "seq": 703,
    "time": 1797005550735,
    "data": <String, dynamic>{
      "target": "next-turn",
      "start": 0,
      "removedCount": 1,
      "inserted": <dynamic>[],
    },
  },
<String, dynamic>{
    "type": "step/start",
    "seq": 704,
    "time": 1797005550804,
    "data": <String, dynamic>{
      "turn": 15,
      "step": 1,
    },
  },
<String, dynamic>{
    "type": "user/message",
    "seq": 705,
    "time": 1797005550806,
    "data": <String, dynamic>{
      "content": <dynamic>[
        <String, dynamic>{
          "type": "text",
          "text": "你来讲一下第 3 题怎么错了。注意，你不用改已经归档好的内容，你就跟我讲一下，我不想翻已经归档的笔记了，电脑不在，在我，我在床上，电脑在另一边，你直接跟我把归档的内容讲一遍就行",
        },
      ],
      "source": <String, dynamic>{
        "kind": "user",
        "rpcId": "bf72aee6-ceef-455c-85a1-9185155d5ef0",
        "clientTimeZone": "Asia/Shanghai",
      },
      "role": "user",
      "id": "353e80e3-0de7-4170-82ca-791a45c976ab",
    },
  },
<String, dynamic>{
    "type": "user/message",
    "seq": 706,
    "time": 1797005550807,
    "data": <String, dynamic>{
      "content": <dynamic>[
        <String, dynamic>{
          "type": "text",
          "text": "<system-reminder>\nThe following workspace instructions may be relevant to your work. Use them as guidance when applicable. More specific instructions take precedence over broader ones. They do not ove…(截断)",
        },
      ],
      "source": <String, dynamic>{
        "kind": "agent-instructions",
        "form": "instructions",
        "baseline": true,
        "baselineIdentity": "{\"projectRoot\":\"\",\"projectRootMarkers\":[\".git\"],\"maxBytes\":65536,\"maxSourceBytes\":1048576,\"instructionFileCandidates\":[\"AGENTS.md\",\"CLAUDE.md\"],\"localInstructionFileCandidates\":[\"AGENTS.local.md\",\"CLAUDE.local.md\"]}",
        "changes": <dynamic>[
          <String, dynamic>{
            "action": "set",
            "scope": ".\u0000AGENTS.md",
            "path": "AGENTS.md",
            "digest": "72993f11f0a4ecb7252bb00a150c068343b07e1e",
          },
        ],
      },
      "role": "user",
      "id": "a3767af3-6c60-4334-8e3d-71e74eff42a6",
    },
  },
<String, dynamic>{
    "type": "user/message",
    "seq": 707,
    "time": 1797005550807,
    "data": <String, dynamic>{
      "content": <dynamic>[
        <String, dynamic>{
          "type": "text",
          "text": "<system-reminder>\nThe following information describes your current session. It replaces earlier versions of this context, including any retained in conversation summaries.\n\nCurrent working directory: …(截断)",
        },
      ],
      "source": <String, dynamic>{
        "kind": "runtime-context",
        "form": "snapshot",
        "sections": <dynamic>[
          <String, dynamic>{
            "name": "working-directory:current",
            "text": "Current working directory: \"C:\\\\Users\\\\Lenovo\\\\Desktop\\\\obsidian仓库\\\\政治笔记本\\\\.dsh-workspace\".",
          },
          <String, dynamic>{
            "name": "sandbox:policy",
            "text": "Current DSH file policy: danger-full-access. The DSH file sandbox does not restrict file modifications by available operations.",
          },
          <String, dynamic>{
            "name": "approval:policy",
            "text": "Approval prompts are disabled in this session: actions that require approval are rejected automatically — do not request sandbox escalation (do not set `sandbox_permissions`).",
          },
          <String, dynamic>{
            "name": "subagent:identity",
            "text": "You are the root agent. Your name is \"lead\".\n\nTo message other agents, use send_message({ agent: \"<agent-name>\", message: \"...\" }).\nUse list_agents({}) to find your collaborator agents and their names.",
          },
          <String, dynamic>{
            "name": "harness:source",
            "text": "Current DeepSeek Harness implementation checkout: \"C:\\\\Users\\\\Lenovo\\\\AppData\\\\Local\\\\Programs\\\\DeepSeek Harness\\\\resources\\\\app.asar\\\\dsh\\\\\".",
          },
          <String, dynamic>{
            "name": "app:web-surface",
            "text": "Current DeepSeek Harness Web GUI URL: \"http://127.0.0.1:60192\".",
          },
        ],
      },
      "role": "user",
      "id": "e11d8b54-fca1-462c-8aef-a0376c0dd064",
    },
  },
<String, dynamic>{
    "type": "user/message",
    "seq": 708,
    "time": 1797005550807,
    "data": <String, dynamic>{
      "content": <dynamic>[
        <String, dynamic>{
          "type": "text",
          "text": "<system-reminder>\nThe available skill catalog changed. This complete catalog replaces every earlier available-skills list in this session:\n\n<available_skills>\n- `1password`: Set up and use 1Password C…(截断)",
        },
      ],
      "source": <String, dynamic>{
        "kind": "skill-catalog",
        "form": "catalog",
        "update": true,
        "entries": <dynamic>[
          <String, dynamic>{
            "name": "1password",
            "description": "Set up and use 1Password CLI (op). Use when installing the CLI, enabling desktop app integration, signing in (single or multi-account), or reading/injecting/running secrets via op.",
          },
          <String, dynamic>{
            "name": "aminer-data-search",
            "description": "使用 AMiner 开放平台 API 进行学术数据查询与分析。当用户需要查询学者信息、论文详情、机构数据、期刊内容或专利信息时使用此 skill。 触发场景：提到 AMiner、学术数据查询、查论文/学者/机构/期刊/专利、学术问答搜索、引用分析、科研机构分析、学者画像、论文引用链、期刊投稿分析等。 支持 6 大组合工作流（学者全景分析、论文深度挖掘、机构研究力分析、期刊论文监控、学术智能问答、专…(截断)",
          },
          <String, dynamic>{
            "name": "architecture-designer",
            "description": "Use when designing new system architecture, reviewing existing designs, or making architectural decisions. Invoke for system design, architecture review, design patterns, ADRs, scalability planning.",
          },
          <String, dynamic>{
            "name": "autoglm-browser-agent",
            "description": "智能浏览器自动化代理,可执行任何需要浏览器的任务。 包括但不限于:打开网页、搜索信息(百度/谷歌/必应)、浏览社交媒体(微博/小红书/知乎/抖音/B站)、 点赞/评论/转发/收藏、发帖/发消息、登录网站、填写表单、截图、采集网页内容、 在线购物比价、查看新闻资讯、操作在线文档(飞书文档/腾讯文档等)。 当用户提到任何网站名称、网址URL、或需要在网页上执行操作时,使用此技能。",
          },
        ],
      },
      "role": "user",
      "id": "9f1c9fdf-1a29-462d-8e8f-5cecbf95381e",
    },
  },
<String, dynamic>{
    "type": "request/header",
    "seq": 709,
    "time": 1797005550809,
    "data": <String, dynamic>{
      "header": <String, dynamic>{
        "config": <String, dynamic>{
          "provider": "magpie",
          "model": "commandcode/deepseek/deepseek-v4.1-flash",
          "reasoningEffort": "high",
        },
        "tools": <dynamic>[
          <String, dynamic>{
            "name": "advance_fetch",
            "description": "[Experimental · free] Fetch one http(s) URL as clean GitHub-Flavored Markdown - no API key, no billing. Pass selector or fields when you need only part of a page; both match the raw server HTML, not a JS-rendered DOM.",
            "parameters": <String, dynamic>{
              "type": "object",
              "properties": <String, dynamic>{
                "url": <String, dynamic>{
                  "type": "string",
                  "description": "The http(s) URL to fetch.",
                },
                "selector": <String, dynamic>{
                  "type": "string",
                  "description": "Optional CSS selector to narrow the converted scope (e.g. 'article', '#main .post'). Multiple matches are joined.",
                },
                "fields": <String, dynamic>{
                  "type": "string",
                  "description": "Semicolon-separated structured extractions: label=cssSelector, optionally label=cssSelector|attribute (e.g. 'title=h1;price=.price|data-price'). When set, returns [{label,value}] instead of markdown (values capped at 500 chars).",
                },
                "mode": <String, dynamic>{
                  "type": "string",
                  "description": "'markdown' (default) or 'text' (plain text, no markdown syntax).",
                },
                "maxChars": <String, dynamic>{
                  "type": "number",
                  "description": "Optional output cap (default 20000, max 60000 chars).",
                },
              },
            },
          },
          <String, dynamic>{
            "name": "advanced_search",
            "description": "Web search with optional time filtering, falling back across engines like web_search.",
            "parameters": <String, dynamic>{
              "type": "object",
              "properties": <String, dynamic>{
                "query": <String, dynamic>{
                  "type": "string",
                  "description": "The search query.",
                },
                "maxResults": <String, dynamic>{
                  "type": "number",
                  "description": "Optional result count (default 5, max 10).",
                },
                "timeRange": <String, dynamic>{
                  "type": "string",
                  "description": "Time filter: day | week | month | year, a relative span (12h, 3d, 2mo, 1y), or an absolute date (published after it). Coarse engines map to the nearest tier.",
                },
                "engine": <String, dynamic>{
                  "type": "string",
                  "description": "Optional engine id (see manual topic 'engines'). STRICT: a named engine's failure is reported, not silently substituted.",
                },
                "allowFallback": <String, dynamic>{
                  "type": "boolean",
                  "description": "With an explicit engine, allow the fallback chain to substitute another engine on failure (default: report instead).",
                },
              },
            },
          },
          <String, dynamic>{
            "name": "ask_user_question",
            "description": "Ask the user a concise question when you need confirmation, a choice, or missing information before proceeding. An answer item with empty selected and no custom means the user skipped that question: c…(截断)",
            "parameters": <String, dynamic>{
              "type": "object",
              "properties": <String, dynamic>{
                "questions": <String, dynamic>{
                  "type": "array",
                  "description": "Questions to ask the user before continuing.",
                  "items": <String, dynamic>{
                    "type": "object",
                    "additionalProperties": true,
                    "properties": <String, dynamic>{
                      "id": <String, dynamic>{
                        "type": "string",
                        "description": "Stable id for this question; echoed in the answer.",
                      },
                      "question": <String, dynamic>{
                        "type": "string",
                        "description": "The specific question to ask the user.",
                      },
                      "header": <String, dynamic>{
                        "type": "string",
                        "description": "Optional short heading for the question, such as \"Confirm\" or \"Choose Mode\".",
                      },
                      "options": <String, dynamic>{
                        "type": "array",
                        "description": "Optional choices to show the user. If you recommend one, put it first and append \"(Recommended)\" to that label.",
                        "items": <String, dynamic>{
                          "type": "object",
                          "additionalProperties": true,
                          "properties": <String, dynamic>{
                            "label": <String, dynamic>{
                              "type": "string",
                              "description": "Short user-facing option label.",
                            },
                            "description": <String, dynamic>{
                              "type": "string",
                              "description": "One sentence explaining the tradeoff or impact.",
                            },
                          },
                          "required": <dynamic>[
                            "label",
                          ],
                        },
                      },
                      "multi_select": <String, dynamic>{
                        "type": "boolean",
                        "description": "Whether the user may select more than one option. Defaults to false.",
                      },
                    },
                    "required": <dynamic>[
                      "id",
                      "question",
                    ],
                  },
                },
              },
              "required": <dynamic>[
                "questions",
              ],
            },
          },
          <String, dynamic>{
            "name": "create_goal",
            "description": "Create a persisted goal that keeps this session working across automatic continuation rounds. Use it when the direct human request is a long-running objective, even if the user did not say \"goal\"; not for single-turn work.",
            "parameters": <String, dynamic>{
              "type": "object",
              "properties": <String, dynamic>{
                "objective": <String, dynamic>{
                  "type": "string",
                  "description": "The concrete completion objective inferred from the direct human request.",
                },
                "max_goal_rounds": <String, dynamic>{
                  "type": "number",
                  "description": "Optional positive safe-integer limit on automatic continuation rounds.",
                },
              },
              "required": <dynamic>[
                "objective",
              ],
            },
          },
        ],
      },
      "reason": "series",
    },
  },
<String, dynamic>{
    "type": "assistant/message",
    "seq": 710,
    "time": 1797005557672,
    "data": <String, dynamic>{
      "turn": 15,
      "step": 1,
      "message": <String, dynamic>{
        "role": "assistant",
        "content": <dynamic>[
          <String, dynamic>{
            "type": "reasoning",
            "text": "User wants me to explain question 3 again verbally, no editing. I should read the archived note 03.md from the vault? Actually the user said they don't want to flip through notes; just tell them the c…(截断)",
          },
          <String, dynamic>{
            "type": "tool-call",
            "id": "call_8d4e71aaf8f74a6a9c838dde",
            "name": "obsidian_read",
            "arguments": "{\"path\":\"题目解析/肖八 第三套/03.md\"}",
          },
        ],
        "source": <String, dynamic>{
          "kind": "model",
          "provider": "magpie",
          "model": "commandcode/deepseek/deepseek-v4.1-flash",
          "replayState": <String, dynamic>{
            "response": <String, dynamic>{
              "kind": "pi-ai",
              "version": 2,
              "api": "openai-completions",
              "provider": "magpie",
              "model": "commandcode/deepseek/deepseek-v4.1-flash",
              "responseId": "chatcmpl-80fabb01c6e7230e5528937dae011c5a",
              "stopReason": "toolUse",
            },
            "blocks": <dynamic>[
              <String, dynamic>{
                "type": "reasoning",
                "thinkingSignature": "reasoning_content",
              },
              <String, dynamic>{
                "type": "tool-call",
              },
            ],
          },
        },
        "id": "ae739940-f5d1-48c8-9b66-881ab290bc21",
      },
      "usage": <String, dynamic>{
        "inputTokens": 32825,
        "outputTokens": 235,
        "totalTokens": 33060,
      },
      "stream": <dynamic>[
        <String, dynamic>{
          "type": "chunk",
          "time": 1797005554331,
          "chunk": <String, dynamic>{
            "type": "block-start",
            "index": 0,
            "blockType": "reasoning",
          },
        },
        <String, dynamic>{
          "type": "reasoning-chunks",
          "time0": 1797005554331,
          "index": 0,
          "dt": <dynamic>[
            114,
            124,
            184,
            94,
          ],
          "texts": <dynamic>[
            "User",
            " wants me to explain question 3 again verbally, no editing. I should read the archived",
            " note 03.md from the vault? Actually the user said they don't want to flip through",
            " notes; just tell them the content. I have the archived content mostly",
          ],
        },
        <String, dynamic>{
          "type": "chunk",
          "time": 1797005556234,
          "chunk": <String, dynamic>{
            "type": "block-start",
            "index": 1,
            "blockType": "tool-call",
          },
        },
        <String, dynamic>{
          "type": "tool-call-chunks",
          "time0": 1797005556234,
          "index": 1,
          "dt": <dynamic>[
            1407,
            1,
            1,
          ],
          "id": "call_8d4e71aaf8f74a6a9c838dde",
          "name": "obsidian_read",
          "args": <dynamic>[
            "",
            "{\"path\": \"题目解析/肖八",
            " 第三套/03.md\"",
            "}",
          ],
        },
      ],
    },
  },
<String, dynamic>{
    "type": "tool/call",
    "seq": 711,
    "time": 1797005557673,
    "data": <String, dynamic>{
      "turn": 15,
      "step": 1,
      "callId": "call_8d4e71aaf8f74a6a9c838dde",
      "name": "obsidian_read",
      "arguments": "{\"path\":\"题目解析/肖八 第三套/03.md\"}",
    },
  },
<String, dynamic>{
    "type": "tool/result",
    "seq": 712,
    "time": 1797005557684,
    "data": <String, dynamic>{
      "turn": 15,
      "step": 1,
      "message": <String, dynamic>{
        "role": "tool",
        "source": <String, dynamic>{
          "kind": "tool",
          "callId": "call_8d4e71aaf8f74a6a9c838dde",
        },
        "toolCallId": "call_8d4e71aaf8f74a6a9c838dde",
        "content": <dynamic>[
          <String, dynamic>{
            "type": "text",
            "text": "---\n卷子: 肖八 第三套\n题号: 第 3 题\n题型: 单选\n科目: 马原\n考点:\n  - 不变资本与可变资本\n---\n\n# 第 3 题\n\n> **题干**：根据资本在剩余价值生产中所起的不同作用，可以将资本划分为不变资本与可变资本。可变资本的价值\n> A. 在多次生产过程中逐渐转移到新产品中\n> B. 是雇佣工人剩余劳动的凝结\n> C. 由工人的劳动再生产出来\n> D. 全部被资本家以利润的形…(截断)",
          },
        ],
        "isError": false,
        "id": "b7ddd897-8005-4f8d-b8d1-bc301fb78b6b",
      },
    },
  },
<String, dynamic>{
    "type": "step/end",
    "seq": 713,
    "time": 1797005557684,
    "data": <String, dynamic>{
      "turn": 15,
      "step": 1,
    },
  },
<String, dynamic>{
    "type": "step/start",
    "seq": 714,
    "time": 1797005557743,
    "data": <String, dynamic>{
      "turn": 15,
      "step": 2,
    },
  },
<String, dynamic>{
    "type": "assistant/message",
    "seq": 715,
    "time": 1797005566440,
    "data": <String, dynamic>{
      "turn": 15,
      "step": 2,
      "message": <String, dynamic>{
        "role": "assistant",
        "content": <dynamic>[
          <String, dynamic>{
            "type": "reasoning",
            "text": "Now explain it orally, expanded a bit since it's just talk. Earlier user asked \"再讲讲，顺便提及一下相关的知识去搜一下\" — now they want me to just talk through it. So I should give a fuller verbal explanation, but based…(截断)",
          },
          <String, dynamic>{
            "type": "tool-call",
            "id": "call_3725c845641f4ea4bb9844cc",
            "name": "obsidian_read",
            "arguments": "{\"path\":\"背诵手册/01 马原/专题21 剩余价值理论/06 不变资本和可变资本.md\"}",
          },
        ],
        "source": <String, dynamic>{
          "kind": "model",
          "provider": "magpie",
          "model": "commandcode/deepseek/deepseek-v4.1-flash",
          "replayState": <String, dynamic>{
            "response": <String, dynamic>{
              "kind": "pi-ai",
              "version": 2,
              "api": "openai-completions",
              "provider": "magpie",
              "model": "commandcode/deepseek/deepseek-v4.1-flash",
              "responseId": "chatcmpl-0e1a4bfa27d17afed87219a7bb691624",
              "stopReason": "toolUse",
            },
            "blocks": <dynamic>[
              <String, dynamic>{
                "type": "reasoning",
                "thinkingSignature": "reasoning_content",
              },
              <String, dynamic>{
                "type": "tool-call",
              },
            ],
          },
        },
        "id": "c7313ed1-a425-46ba-987a-c712fec8c97d",
      },
      "usage": <String, dynamic>{
        "inputTokens": 897,
        "outputTokens": 165,
        "totalTokens": 33830,
        "cacheReadTokens": 32768,
      },
      "stream": <dynamic>[
        <String, dynamic>{
          "type": "chunk",
          "time": 1797005560620,
          "chunk": <String, dynamic>{
            "type": "block-start",
            "index": 0,
            "blockType": "reasoning",
          },
        },
        <String, dynamic>{
          "type": "reasoning-chunks",
          "time0": 1797005560620,
          "index": 0,
          "dt": <dynamic>[
            326,
            256,
            250,
            252,
          ],
          "texts": <dynamic>[
            "Now",
            " explain it orally, expanded",
            " a bit since",
            " it's just talk. Earlier user",
          ],
        },
        <String, dynamic>{
          "type": "chunk",
          "time": 1797005565604,
          "chunk": <String, dynamic>{
            "type": "block-start",
            "index": 1,
            "blockType": "tool-call",
          },
        },
        <String, dynamic>{
          "type": "tool-call-chunks",
          "time0": 1797005565604,
          "index": 1,
          "dt": <dynamic>[
            231,
            93,
            223,
            186,
          ],
          "id": "call_3725c845641f4ea4bb9844cc",
          "name": "obsidian_read",
          "args": <dynamic>[
            "",
            "{\"path\": \"背诵手册/01 马",
            "原/专题21 剩余价值",
            "理论/06 不变资本和可变资本.md",
            "\"}",
          ],
        },
      ],
    },
  },
<String, dynamic>{
    "type": "tool/call",
    "seq": 716,
    "time": 1797005566441,
    "data": <String, dynamic>{
      "turn": 15,
      "step": 2,
      "callId": "call_3725c845641f4ea4bb9844cc",
      "name": "obsidian_read",
      "arguments": "{\"path\":\"背诵手册/01 马原/专题21 剩余价值理论/06 不变资本和可变资本.md\"}",
    },
  },
<String, dynamic>{
    "type": "tool/result",
    "seq": 717,
    "time": 1797005566451,
    "data": <String, dynamic>{
      "turn": 15,
      "step": 2,
      "message": <String, dynamic>{
        "role": "tool",
        "source": <String, dynamic>{
          "kind": "tool",
          "callId": "call_3725c845641f4ea4bb9844cc",
        },
        "toolCallId": "call_3725c845641f4ea4bb9844cc",
        "content": <dynamic>[
          <String, dynamic>{
            "type": "text",
            "text": "---\n科目: 马原\n专题: 专题21 剩余价值理论\n出处: 上册 P45\n标签:\n  - 马原/政经\n---\n\n# 不变资本和可变资本\n\n- （3）不变资本和可变资本\n- ① 根据资本在剩余价值生产中所起的不同作用，可以将资本划分为不变资本与可变资本\n- ② 不变资本（c）：以生产资料形态存在的资本，生产资料的价值通过工人的具体劳动被转移到新产品中，其转移的价值量不会大于它原有的价值量。不变资本…(截断)",
          },
        ],
        "isError": false,
        "id": "c9fd1e7b-390a-4828-9f69-87dc84b14ad0",
      },
    },
  },
<String, dynamic>{
    "type": "step/end",
    "seq": 718,
    "time": 1797005566452,
    "data": <String, dynamic>{
      "turn": 15,
      "step": 2,
    },
  },
<String, dynamic>{
    "type": "step/start",
    "seq": 719,
    "time": 1797005566509,
    "data": <String, dynamic>{
      "turn": 15,
      "step": 3,
    },
  },
<String, dynamic>{
    "type": "assistant/message",
    "seq": 720,
    "time": 1797005582161,
    "data": <String, dynamic>{
      "turn": 15,
      "step": 3,
      "message": <String, dynamic>{
        "role": "assistant",
        "content": <dynamic>[
          <String, dynamic>{
            "type": "reasoning",
            "text": "Now write the explanation. Verbal, clear, follows the 5-段 spirit but spoken. Don't edit anything. Keep concise but explanatory since he wants it spoken through.\n\nKey: 可变资本 = 购买劳动力的钱（工资）；它的价值不转移，而是由工人劳…(截断)",
          },
          <String, dynamic>{
            "type": "text",
            "text": "第 3 题，答案 C。下面用口语从头说一遍。\n\n**题干在问什么**\n\n题干先给了一个划分标准：按资本在**剩余价值生产中所起的作用**不同，资本分为不变资本和可变资本。然后问：可变资本的价值，是怎么回事？\n\n关键是把“划分标准”和“价值补偿方式”连起来：可变资本是用来**购买劳动力**的那部分资本，所以它对应的是活劳动。\n\n**C 为什么对**\n\n可变资本的价值**不是被转移**到新产品里去的，…(截断)",
          },
        ],
        "source": <String, dynamic>{
          "kind": "model",
          "provider": "magpie",
          "model": "commandcode/deepseek/deepseek-v4.1-flash",
          "replayState": <String, dynamic>{
            "response": <String, dynamic>{
              "kind": "pi-ai",
              "version": 2,
              "api": "openai-completions",
              "provider": "magpie",
              "model": "commandcode/deepseek/deepseek-v4.1-flash",
              "responseId": "chatcmpl-4b3ca9a86452f6408acbef6f0e0c9271",
              "stopReason": "stop",
            },
            "blocks": <dynamic>[
              <String, dynamic>{
                "type": "reasoning",
                "thinkingSignature": "reasoning_content",
              },
              <String, dynamic>{
                "type": "text",
              },
            ],
          },
        },
        "id": "12073f76-3c38-454e-a82a-6b1494a71c75",
      },
      "usage": <String, dynamic>{
        "inputTokens": 582,
        "outputTokens": 1165,
        "totalTokens": 35411,
        "cacheReadTokens": 33664,
      },
      "stream": <dynamic>[
        <String, dynamic>{
          "type": "chunk",
          "time": 1797005568603,
          "chunk": <String, dynamic>{
            "type": "block-start",
            "index": 0,
            "blockType": "reasoning",
          },
        },
        <String, dynamic>{
          "type": "reasoning-chunks",
          "time0": 1797005568603,
          "index": 0,
          "dt": <dynamic>[
            308,
            1106,
            1,
            590,
          ],
          "texts": <dynamic>[
            "Now",
            " write the explanation. Verbal",
            ", clear, follows the",
            " 5-段 spirit",
          ],
        },
        <String, dynamic>{
          "type": "chunk",
          "time": 1797005574034,
          "chunk": <String, dynamic>{
            "type": "block-start",
            "index": 1,
            "blockType": "text",
          },
        },
        <String, dynamic>{
          "type": "text-chunks",
          "time0": 1797005574034,
          "index": 1,
          "dt": <dynamic>[
            138,
            102,
            194,
            74,
          ],
          "texts": <dynamic>[
            "第 3 题，答案 C。下面",
            "用口语从头说一遍。\n\n**题干在问什么**\n\n题干先",
            "给了一个划分标准：按资本在**剩余价值生产中所",
            "起的作用**不同，资本分为不变资本和可变资本。然后",
          ],
        },
      ],
    },
  },
<String, dynamic>{
    "type": "step/end",
    "seq": 721,
    "time": 1797005582162,
    "data": <String, dynamic>{
      "turn": 15,
      "step": 3,
    },
  },
<String, dynamic>{
    "type": "turn/end",
    "seq": 722,
    "time": 1797005582163,
    "data": <String, dynamic>{
      "turn": 15,
      "reason": <String, dynamic>{
        "kind": "completed",
      },
    },
  },
<String, dynamic>{
    "type": "agent/inbox/spliced",
    "seq": 723,
    "time": 1797006463243,
    "data": <String, dynamic>{
      "target": "next-turn",
      "start": 0,
      "inserted": <dynamic>[
        <String, dynamic>{
          "content": <dynamic>[
            <String, dynamic>{
              "type": "text",
              "text": "好，第 5 题。",
            },
          ],
          "source": <String, dynamic>{
            "kind": "user",
            "rpcId": "df1f85ff-f16c-4df6-a064-2c604314bf15",
            "clientTimeZone": "Asia/Shanghai",
          },
          "role": "user",
          "id": "7444af86-1aa6-49c7-8c3c-250bcec2b94d",
        },
      ],
    },
  },
];

/// 压缩前的历史(自造，seq 0–6)：一轮完整 + 一轮只有开头(其 turn/end 就是
/// 真实片段的 seq 694)。
const List<Map<String, dynamic>> kHistory = [
  {
    'type': 'user/message',
    'seq': 0,
    'time': 1797005400000,
    'data': {
      'content': [
        {'type': 'text', 'text': '第一轮提问'},
      ],
      'source': {'kind': 'user', 'rpcId': 'rpc-0'},
      'role': 'user',
      'id': 'rpc-0',
    },
  },
  {
    'type': 'turn/start',
    'seq': 1,
    'time': 1797005400001,
    'data': {'turn': 1},
  },
  {
    'type': 'assistant/message',
    'seq': 2,
    'time': 1797005400002,
    'data': {
      'turn': 1,
      'step': 1,
      'message': {
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': '第一轮回答正文'},
        ],
      },
    },
  },
  {
    'type': 'turn/end',
    'seq': 3,
    'time': 1797005400003,
    'data': {
      'turn': 1,
      'reason': {'kind': 'completed'},
    },
  },
  {
    'type': 'user/message',
    'seq': 4,
    'time': 1797005470000,
    'data': {
      'content': [
        {'type': 'text', 'text': '第二轮提问'},
      ],
      'source': {'kind': 'user', 'rpcId': 'rpc-4'},
      'role': 'user',
      'id': 'rpc-4',
    },
  },
  {
    'type': 'turn/start',
    'seq': 5,
    'time': 1797005470001,
    'data': {'turn': 14},
  },
  {
    'type': 'assistant/message',
    'seq': 6,
    'time': 1797005470002,
    'data': {
      'turn': 14,
      'step': 1,
      'message': {
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': '第二轮回答正文'},
        ],
      },
    },
  },
];

/// host 对 /compact 那次 work_send 的 ack 结果(dsh-command-compact 的原文)。
const Map<String, dynamic> kCompactAckCommand = {
  'commandId': 'cmd-3b7f646f-1',
  'kind': 'success',
  'text': 'Compacted 105 history items (~51163 tokens).',
};

/// 真实 journal 里下一条用户消息(seq 705)的 rpcId —— 手机发送时的 requestId。
const String kNextPromptRid = 'bf72aee6-ceef-455c-85a1-9185155d5ef0';

/// bridge.ts work_hello 的能力声明(与当前 host 一致)。
const Map<String, dynamic> kHostCapabilities = {
  'commandInputModes': true,
  'coldCommandResume': true,
  'commandIdempotency': true,
  'sessionSearch': false,
  'subagents': true,
  'queue': true,
};

/// 模拟 phone-lens host(bridge.ts)：durable journal + 快照/tail 下发 +
/// work_send 的 ack。只复刻与本问题相关的路径。
class _FakeHost {
  _FakeHost(this.work);

  final WorkStore work;
  final List<Map<String, dynamic>> journal = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> sentFrames = <Map<String, dynamic>>[];

  int _queueRevision = 0;

  void append(Iterable<Map<String, dynamic>> events) => journal.addAll(events);

  static int _seq(Map<String, dynamic> e) => (e['seq'] as num).toInt();

  int get headSeq => journal.isEmpty ? 0 : _seq(journal.last);

  Map<String, dynamic> bySeq(int seq) =>
      journal.firstWhere((e) => _seq(e) == seq);

  /// 深拷贝：host 发到线上的是 JSON，store 不应与 journal 共享可变对象。
  static Map<String, dynamic> _thru(Map<String, dynamic> e) =>
      jsonDecode(jsonEncode(e)) as Map<String, dynamic>;

  /// bridge.ts filterEvents / isContextInjectionEvent。
  static bool _isContextInjection(Map<String, dynamic> ev) {
    final type = ev['type'];
    if (type == 'system/message' || type == 'developer/message') return true;
    if (type == 'user/message') {
      final data = ev['data'] ?? ev['message'] ?? ev;
      if (data is Map) {
        final msg = data['message'] ?? data;
        final source = (msg is Map ? msg['source'] : null) ?? data['source'];
        if (source is Map) {
          final kind = source['kind'];
          if (kind != null && kind != 'user') return true;
        }
      }
    }
    return false;
  }

  /// host 实际会下发给手机的事件(过滤后；给了 since 只留 seq > since)。
  List<Map<String, dynamic>> delivered({int? since}) => [
    for (final e in journal)
      if (!_isContextInjection(e) && (since == null || _seq(e) > since)) _thru(e),
  ];

  void feed(Map<String, dynamic> frame) => work.feedFrameForTest(frame);

  void ok(Map<String, dynamic> req, [Map<String, dynamic>? data]) => feed({
    'type': 'work_ack',
    'reqId': req['reqId'],
    'ok': true,
    if (data != null) 'data': data,
  });

  /// handleSendCommand 的 ack：data.requestId + data.command。
  void ackCommand(
    Map<String, dynamic> sendFrame,
    Map<String, dynamic> command, {
    bool okResult = true,
  }) => feed({
    'type': 'work_ack',
    'reqId': sendFrame['reqId'],
    'ok': okResult,
    if (!okResult) 'reason': '命令执行失败',
    'data': {'requestId': sendFrame['requestId'], 'command': command},
  });

  /// CommandRuntime：命令一开始执行就写 command/run(journal 记 canonical
  /// 名)，完成时写 command/done。
  void journalCommandRun(String name, {required String cid}) => append([
    {
      'type': 'command/run',
      'seq': headSeq + 1,
      'time': 1797005600000 + headSeq,
      'data': {
        'commandId': cid,
        'name': name,
        'args': '',
        'source': {'kind': 'user'},
      },
    },
  ]);

  void journalCommandDone(
    String cid, {
    required String kind,
    required String text,
  }) => append([
    {
      'type': 'command/done',
      'seq': headSeq + 1,
      'time': 1797005600000 + headSeq,
      'data': {'commandId': cid, 'kind': kind, 'text': text},
    },
  ]);

  /// handleHistoryPage：复用快照帧做分页，**不带 reqId/kind/headSeq**
  /// (bridge.ts:3575)，随后单独 ack。
  void _tailPage(Map<String, dynamic> req, List<Map<String, dynamic>> events) {
    feed({
      'type': 'session_snapshot',
      'sessionId': req['sessionId'],
      'events': events,
      'lastSeq': headSeq,
      'hasMore': false,
    });
    ok(req);
  }

  void _snapshot(
    Map<String, dynamic> req, {
    required List<Map<String, dynamic>> events,
    required String kind,
    Map<String, dynamic>? extra,
  }) => feed({
    'type': 'session_snapshot',
    'sessionId': req['sessionId'],
    'events': events,
    'lastSeq': headSeq,
    'hasMore': false,
    'reqId': req['reqId'],
    'kind': kind,
    'headSeq': headSeq,
    'chunkIndex': 1,
    'chunkTotal': 1,
    'done': true,
    'eventTotal': events.length,
    if (extra != null) ...extra,
  });

  /// 所有 phone→host 帧(等价于 sendSinkForTest 的接收端)。
  void handle(Map<String, dynamic> frame) {
    switch (frame['type']) {
      case 'work_send':
        sentFrames.add(Map<String, dynamic>.from(frame));
        // handleSendPrompt：普通消息立即 ack(命令由用例手工 ack)。
        ok(frame, {'requestId': frame['requestId']});
        break;
      case 'history_page':
        final since = (frame['sinceSeq'] as num?)?.toInt();
        _tailPage(frame, delivered(since: since));
        break;
      case 'session_subscribe':
        // pushSnapshot + snapshotPlan。
        final since = (frame['sinceSeq'] as num?)?.toInt();
        if (since == null || since <= 0) {
          _snapshot(frame, events: delivered(), kind: 'full');
        } else if (since > headSeq || journal.every((e) => _seq(e) != since)) {
          _snapshot(frame, events: delivered(), kind: 'full', extra: {
            'reset': true,
            'sinceRequested': since,
          });
        } else if (since == headSeq) {
          _snapshot(frame, events: const [], kind: 'delta', extra: {
            'sinceRequested': since,
          });
        } else {
          final anchor = bySeq(since);
          _snapshot(frame, events: delivered(since: since), kind: 'delta', extra: {
            'sinceRequested': since,
            'anchor': {
              'seq': since,
              'type': anchor['type'],
              'time': anchor['time'],
            },
          });
        }
        break;
      case 'session_list_req':
        feed({
          'type': 'session_list',
          'sessions': [
            {
              'sessionId': 'S',
              'title': '测试会话',
              'updatedAt': 1797005800000,
              'running': false,
              'blank': false,
              'cwd': '',
            },
          ],
          'workspaces': <dynamic>[],
        });
        ok(frame);
        break;
      default:
        if (frame['reqId'] != null) ok(frame);
        break;
    }
  }

  // ── host → phone 的 live 帧 ─────────────────────────────────────────────

  void hello() => feed({
    'type': 'work_hello',
    'enabled': true,
    'version': 'test',
    'capabilities': kHostCapabilities,
  });

  /// agent/status → session_state。
  void sessionState({required bool running, String status = 'idle'}) => feed({
    'type': 'session_state',
    'sessionId': 'S',
    'running': running,
    'status': status,
  });

  /// turn/end 的 durable 落盘通知(session/event tap → session_tail_done)。
  void tailDone(int endSeq, {int? turn}) => feed({
    'type': 'session_tail_done',
    'sessionId': 'S',
    if (turn != null) 'turn': turn,
    'endSeq': endSeq,
  });

  /// scheduleQueuePush → queue_state。
  void queueState({bool running = false}) => feed({
    'type': 'queue_state',
    'sessionId': 'S',
    'revision': ++_queueRevision,
    'items': <dynamic>[],
    'paused': false,
    'running': running,
  });

  /// agent/inbox/inserted 的 live 回声(user/message, seq=-1)。
  void inboxEcho(Map<String, dynamic> userMessageEvent) => feed({
    'type': 'session_event',
    'sessionId': 'S',
    'event': {
      'type': 'user/message',
      'seq': -1,
      'time': 1797005600000,
      'data': {'message': userMessageEvent['data'], 'inbox': 'inserted'},
    },
  });

  /// agent/assistant-stream 的 live 帧(enqueueStreamFrame 原样转发)。
  void streamFrame(Map<String, dynamic> frame) => feed({
    'type': 'stream_frame',
    'sessionId': 'S',
    'frame': frame,
  });

  /// 一个 step 的 live 流：start → 一段正文 → end(committed 到 [seq])。
  void streamStep({
    required int turn,
    required int step,
    required String text,
    required int seq,
  }) {
    final base = <String, dynamic>{
      'attemptId': 'a-$turn-$step',
      'revision': 1,
    };
    streamFrame({...base, 'type': 'start', 'turn': turn, 'step': step});
    streamFrame({
      ...base,
      'type': 'chunk',
      'index': 1,
      'time': 1797005600000,
      'chunk': {'type': 'text-delta', 'text': text},
    });
    streamFrame({
      ...base,
      'type': 'end',
      'index': 2,
      'outcome': {'kind': 'committed', 'eventType': 'assistant/message', 'seq': seq},
    });
  }
}

void main() {
  final work = WorkStore.instance;
  HttpServer? wsServer;

  /// A5 注入的真实缓存及其临时目录。WorkCache 的防抖定时器一旦触发就
  /// `unawaited` 地做真实异步文件 IO，而 `work.detach()` 并不碰缓存 ——
  /// 所以收尾必须是「先 dispose(强制落盘 + 取消全部定时器)，再删目录」。
  /// 早先版本用 addTearDown 直接删目录(先于本 tearDown 执行)，在途写盘
  /// 随后落到已删除的目录上抛 PathNotFoundException，被框架记成
  /// 「测试结束后抛出的异常」→ A5 时过时不过。
  WorkCache? liveCache;
  Directory? cacheRoot;

  setUpAll(() async {
    // 只做握手升级的本地回环 ws：send() 的 isConnected 守卫需要真实握手。
    wsServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    wsServer!.listen((req) async {
      try {
        if (WebSocketTransformer.isUpgradeRequest(req)) {
          final ws = await WebSocketTransformer.upgrade(req);
          ws.listen((_) {});
        } else {
          req.response.statusCode = 404;
          await req.response.close();
        }
      } catch (_) {}
    });
  });

  tearDownAll(() async => wsServer?.close(force: true));

  tearDown(() async {
    work.sendSinkForTest = null;
    work.streamingText.value = '';
    work.streamingReasoning.value = '';
    work.processTail.value = '';
    work.agentRunning.value = false;
    work.detach();
    final cache = liveCache;
    final root = cacheRoot;
    liveCache = null;
    cacheRoot = null;
    if (cache != null) {
      // 让测试体(FakeAsync)期间挂起的真实 IO 先跑完 —— 此时目录还在。
      await Future<void>.delayed(Duration.zero);
      // flushAll 等待写链上所有在途写入完成并再落盘一次，然后取消定时器：
      // 此后这个实例不会再产生任何写入。
      await cache.dispose();
      // 把 store 上的缓存引用换成未初始化的干净实例(serverKey 失配，后续
      // 用例 attach 时照常重新 init)，避免复用已 dispose 的实例。
      work.debugUseCacheForTest(WorkCache());
    }
    if (root != null) {
      try {
        root.deleteSync(recursive: true);
      } catch (_) {}
    }
    globalWallpaperPath.value = null;
    globalWallpaperDim.value = LensStore.wallpaperDimDefault;
  });

  Finder commandBubbles() => find.byWidgetPredicate(
    (w) => w.runtimeType.toString() == '_CommandBubble',
  );

  List<WorkItem> commandItems() =>
      work.items.value.where((it) => it.kind == 'command').toList();

  /// 列表 items 的 key 必须全唯一 —— 重复 key 会让 ListView 在 debug 抛
  /// "Duplicate keys found"、在 release 丢行。
  void expectUniqueKeys() {
    final keys = work.items.value.map((it) => it.key).toList();
    expect(keys.length, keys.toSet().length, reason: 'items 的 key 必须唯一：$keys');
  }

  /// 让 tail refresh 的重试链(400ms + 900ms + 1800ms + 1500ms)全部走完。
  Future<void> settle(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 4));
    await tester.pump(const Duration(seconds: 2));
  }

  Future<({_FakeHost host, LensStore store, WorkCache? cache})> boot(
    WidgetTester tester, {
    Map<String, Object> prefs = const {},
    bool withCache = false,
  }) async {
    final host = _FakeHost(work);
    host.append(kHistory);
    host.append(kRealTail.take(1)); // seq 694 turn/end(turn 14)
    final booted = await tester.runAsync(() async {
      WorkCache? cache;
      if (withCache) {
        // 先按 attach 将要使用的同一个 serverKey 把缓存目录初始化好：
        // attach 里的 init 就变成幂等 no-op，首个全量快照可以正常封口。
        final root = Directory.systemTemp.createTempSync('compact_cache_');
        cache = WorkCache(rootOverride: root);
        await cache.init(
          WorkCache.serverKeyFor(
            host: '127.0.0.1',
            port: wsServer!.port,
            deviceId: 'dev1',
          ),
        );
        work.debugUseCacheForTest(cache);
        // 目录的清理由全局 tearDown 负责：必须等缓存 dispose 之后再删。
        liveCache = cache;
        cacheRoot = root;
      }
      SharedPreferences.setMockInitialValues(<String, Object>{
        'lens.workBeta': true,
        'lens.activeServer': 'dev1',
        ...prefs,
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
      work.sendSinkForTest = host.handle;
      work.attach(store);
      work.subscribe('S');
      for (var i = 0; i < 200; i++) {
        final r = await work.send('/__probe__');
        if (r == null) {
          final row = work.items.value.firstWhere(
            (it) => it.kind == 'command' && it.text == '/__probe__',
          );
          work.abandonSend(row);
          return (host: host, store: store, cache: cache);
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      fail('本地回环 work websocket 未能在 4s 内握手（send 守卫未通过）');
    });
    return booted!;
  }

  /// 真机尺寸(Meizu 20：1080×2340 @2.75 ≈ 393×852 逻辑像素)。
  void usePhoneSize(WidgetTester tester) {
    tester.view.devicePixelRatio = 2.75;
    tester.view.physicalSize = const Size(1080, 2340);
    tester.view.padding = const FakeViewPadding(top: 36, bottom: 20);
    addTearDown(tester.view.reset);
  }

  Future<void> pumpChat(
    WidgetTester tester,
    LensStore store, {
    ThemeData? theme,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: Builder(
          builder: (c) => MediaQuery(
            data: MediaQuery.of(c).copyWith(disableAnimations: true),
            child: WorkScreen(store: store),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  /// 接管 work_send：只记录、不 ack(用例自己决定何时 ack)；其余帧照常。
  void holdSends(_FakeHost host) {
    work.sendSinkForTest = (frame) {
      if (frame['type'] == 'work_send') {
        host.sentFrames.add(Map<String, dynamic>.from(frame));
      } else {
        host.handle(frame);
      }
    };
  }

  ScrollableState listScrollable(WidgetTester tester) => tester
      .state<ScrollableState>(
        find
            .descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            )
            .first,
      );

  /// 反复跳到当前最大值直到稳定(首次 jump 用的是上一帧的估计值)，让最旧的
  /// 内容进入视口 —— 命令行若被后续回合顶出视口，这样能把它滚回来。
  Future<void> scrollToEnd(WidgetTester tester) async {
    for (var k = 0; k < 4; k++) {
      final position = listScrollable(tester).position;
      position.jumpTo(position.maxScrollExtent);
      await tester.pump();
    }
  }

  /// 发一条命令并在 ack 前返回(用例自己决定何时 ack)。
  Future<({Future<String?> future, Map<String, dynamic> frame})> sendCommand(
    _FakeHost host,
    String line,
  ) async {
    holdSends(host);
    final future = work.send(line);
    final frame = host.sentFrames.last;
    return (future: future, frame: frame);
  }

  /// 发 /compact 并在 ack 前返回。
  Future<({Future<String?> future, Map<String, dynamic> frame})> sendCompact(
    _FakeHost host,
  ) => sendCommand(host, '/compact');

  // ── A. 真实序列回放 ─────────────────────────────────────────────────────

  testWidgets(
    'A1 真实序列：/compact 命令气泡全程恰好一条，发送后立刻可见(不被输入区盖住)',
    (tester) async {
      usePhoneSize(tester);
      final (:host, :store, cache: _) = await boot(tester);
      host.hello();
      await pumpChat(tester, store);

      // turn 14 结束(真实：/compact 前约 9 秒)——tail refresh 链先走完。
      host.tailDone(694, turn: 14);
      host.sessionState(running: false, status: 'completed');
      await settle(tester);
      expect(commandItems(), isEmpty);
      expect(tester.takeException(), isNull);

      // 手机发 /compact；CommandRuntime 立刻落 command/run。
      final pending = await sendCompact(host);
      host.journalCommandRun('compact', cid: 'cmd-3b7f646f-1');
      await tester.pump();
      expect(commandItems(), hasLength(1));
      expect(commandItems().single.sendState, 'sending');
      expect(commandBubbles(), findsOneWidget, reason: '乐观命令行必须当帧上屏');
      expect(find.text('compact'), findsOneWidget);
      expect(find.text('执行中…'), findsOneWidget);
      // 最新行必须完整露在输入卡之上。列表 bottomPad = 浮层高 - 2(有意的
      // 2dp 重叠，见 _listBottomPad 注释)，而输入卡上方有 4dp 透明 margin ——
      // 所以气泡底边落在 (浮层顶 + 2)，离玻璃卡本体(浮层顶 + 4)还有 2dp。
      final bubble = tester.getRect(commandBubbles());
      final glassTop = tester.getRect(
        find.byKey(const ValueKey('work-composer-dock')),
      ).top + 4;
      expect(
        bubble.bottom,
        lessThanOrEqualTo(glassTop),
        reason: '命令气泡(最新行)不得被输入卡玻璃盖住：$bubble vs 玻璃卡顶=$glassTop',
      );

      // 真实：/compact 在 host 上跑约 26 秒，期间手机收不到任何相关帧
      // (runMaintenance 不发 agent/status)。乐观行原地等待。
      await tester.pump(const Duration(seconds: 26));
      expect(commandItems(), hasLength(1));
      expect(commandBubbles(), findsOneWidget);
      expect(find.text('执行中…'), findsOneWidget);

      // 压缩完成：compaction/* + 摘要消息 + command/done 落 journal，host 回 ack。
      host.append(kRealTail.skip(696 - 694).take(700 - 695)); // seq 696–700
      work.sendSinkForTest = host.handle;
      host.ackCommand(pending.frame, kCompactAckCommand);
      await tester.pump();
      expect(await pending.future, isNull);
      await tester.pump();

      final settled = commandItems();
      expect(settled, hasLength(1), reason: 'ack 即终态，不得复制命令行');
      expect(settled.single.sendState, 'delivered');
      expect(settled.single.commandKind, 'success');
      expect(settled.single.commandId, 'cmd-3b7f646f-1');
      expect(commandBubbles(), findsOneWidget);
      expect(find.text('compact'), findsOneWidget);
      expect(
        find.text('Compacted 105 history items (~51163 tokens).'),
        findsOneWidget,
        reason: '压缩结果文字必须显示在命令气泡里',
      );
      expectUniqueKeys();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'A2 真实序列：后续回合、tail refresh、重连、重进会话都不得弄丢命令气泡',
    (tester) async {
      usePhoneSize(tester);
      final (:host, :store, cache: _) = await boot(tester);
      host.hello();
      await pumpChat(tester, store);
      host.tailDone(694, turn: 14);
      host.sessionState(running: false, status: 'completed');
      await settle(tester);

      // ── /compact：纯 ack 路径 ───────────────────────────────────────────
      final pending = await sendCompact(host);
      await tester.pump();
      final optimisticKey = commandItems().single.key;
      host.journalCommandRun('compact', cid: 'cmd-3b7f646f-1');
      host.append(kRealTail.skip(696 - 694).take(5)); // seq 696–700
      work.sendSinkForTest = host.handle;
      host.ackCommand(pending.frame, kCompactAckCommand);
      await tester.pump();
      await pending.future;
      await tester.pump();
      host.queueState(); // agent/inbox/spliced → scheduleQueuePush
      await tester.pump();
      expect(commandItems(), hasLength(1));

      // ── 34 秒后用户发下一条消息(真实 seq 701/705 的文本与 rpcId) ───────
      final userEvent = kRealTail[705 - 694];
      final data = userEvent['data'] as Map<String, dynamic>;
      final content = data['content'] as List<dynamic>;
      final userText = (content.first as Map<String, dynamic>)['text'] as String;
      final promptFuture = work.send(userText, requestId: kNextPromptRid);
      await tester.pump();
      await promptFuture;
      await tester.pump();
      host.append(kRealTail.skip(701 - 694).take(1)); // agent/inbox/spliced
      host.inboxEcho(userEvent);
      host.sessionState(running: true, status: 'running');
      await tester.pump();

      // turn 15 的三个 step：live 流式 + durable 落盘。
      for (final (step, seq) in const [(1, 710), (2, 715), (3, 720)]) {
        host.streamStep(
          turn: 15,
          step: step,
          text: '第 $step 步的流式正文',
          seq: seq,
        );
        await tester.pump(const Duration(milliseconds: 120));
      }
      host.append(kRealTail.skip(702 - 694).take(722 - 701)); // seq 702–722
      host.tailDone(722, turn: 15);
      host.sessionState(running: false, status: 'completed');
      await settle(tester);

      // tail refresh 把 command/run|command/done 等全部 durable 拉了回来。
      final afterTurn = commandItems();
      expect(afterTurn, hasLength(1), reason: '回合结束后命令行必须还在');
      expect(afterTurn.single.key, optimisticKey, reason: '被 command/run 收养：行身份(key)不变');
      expect(afterTurn.single.seq, 695);
      expect(afterTurn.single.commandName, 'compact');
      expect(afterTurn.single.commandText, contains('已压缩对话'));
      expectUniqueKeys();
      expect(tester.takeException(), isNull);
      // 回答把它顶出视口属正常滚动；滚回去必须能渲染出来。
      await scrollToEnd(tester);
      expect(commandBubbles(), findsOneWidget, reason: '滚到命令行所在位置必须渲染');
      expect(find.text('compact'), findsOneWidget);
      listScrollable(tester).position.jumpTo(0);
      await tester.pump();

      // ── 回前台 / 重连：work_hello → 增量重订 ───────────────────────────
      host.hello();
      await settle(tester);
      expect(commandItems(), hasLength(1));
      expect(commandItems().single.key, optimisticKey);
      expectUniqueKeys();

      // ── 再发一条消息(seq 723)并退出重进(全量重建) ───────────────────────
      host.append(kRealTail.skip(723 - 694)); // agent/inbox/spliced
      host.queueState();
      work.leaveSession();
      await tester.pump();
      work.subscribe('S');
      await settle(tester);
      final rebuilt = commandItems();
      expect(rebuilt, hasLength(1), reason: '全量快照里有 command/run，重进后仍是恰好一条');
      expect(rebuilt.single.key, 'cmd-cmd-3b7f646f-1');
      expect(rebuilt.single.commandName, 'compact');
      expect(rebuilt.single.commandKind, 'success');
      expect(rebuilt.single.sendState, 'delivered');
      expectUniqueKeys();
      expect(commandBubbles(), findsOneWidget);
      expect(find.text('compact'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'A3 压缩期间回前台(增量订阅先于 ack 到达)：仍是一条，ack 后显示压缩结果',
    (tester) async {
      final (:host, :store, cache: _) = await boot(tester);
      host.hello();
      await pumpChat(tester, store);

      final pending = await sendCompact(host);
      await tester.pump();
      final key = commandItems().single.key;
      host.journalCommandRun('compact', cid: 'cmd-3b7f646f-1');
      host.append(kRealTail.skip(696 - 694).take(4)); // seq 696–699

      // 回前台：kick() → 带 sinceSeq 的订阅 → 增量快照(含 command/run)。
      work.kick();
      await tester.pump();
      expect(commandItems(), hasLength(1), reason: 'command/run 必须收养乐观行，不得复制');
      expect(commandItems().single.key, key);
      expectUniqueKeys();

      host.append(kRealTail.skip(700 - 694).take(1)); // seq 700
      work.sendSinkForTest = host.handle;
      host.ackCommand(pending.frame, kCompactAckCommand);
      await tester.pump();
      await pending.future;
      await tester.pump();
      expect(commandItems(), hasLength(1));
      expect(commandItems().single.commandText, kCompactAckCommand['text']);
      expectUniqueKeys();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'A4 对照：发送后 /compact 变成普通文本或普通命令，行为口径一致(各一条)',
    (tester) async {
      final (:host, :store, cache: _) = await boot(tester);
      await pumpChat(tester, store);

      // 普通命令 /export(不触发压缩)：同样的 ack settle 路径。
      final pending = await sendCommand(host, '/export');
      host.journalCommandRun('export', cid: 'cmd-e1');
      work.sendSinkForTest = host.handle;
      host.ackCommand(pending.frame, {
        'commandId': 'cmd-e1',
        'kind': 'success',
        'text': '已导出',
      });
      await tester.pump();
      await pending.future;
      await tester.pump();
      expect(commandItems(), hasLength(1));
      expect(commandItems().single.commandName, 'export');
      expect(commandItems().single.commandText, '已导出');
      expect(commandBubbles(), findsOneWidget);

      // 普通文本：绝不产生命令气泡。
      final text = await work.send('普通文本消息', requestId: 'rpc-plain');
      expect(text, isNull);
      await tester.pump();
      expect(commandItems(), hasLength(1));
      expect(find.text('普通文本消息'), findsOneWidget);
      expectUniqueKeys();
    },
  );

  testWidgets(
    'A5 真机缓存路径：重进会话(subscribe 清空乐观行 → 本地缓存 hydrate → 增量)后命令气泡仍恰好一条',
    (tester) async {
      usePhoneSize(tester);
      final boot0 = await boot(tester, withCache: true);
      final host = boot0.host;
      final cache = boot0.cache!;
      await pumpChat(tester, boot0.store);
      await settle(tester);
      expect(
        cache.metaFor('S')?.complete,
        isTrue,
        reason: '前置：首个全量快照必须已封口，重进才会走 hydrate',
      );

      // ── 场景 1：只有 ack，手机还没拉过 command/run|done ──────────────────
      final pending = await sendCompact(host);
      await tester.pump();
      host.journalCommandRun('compact', cid: 'cmd-3b7f646f-1');
      host.append(kRealTail.skip(696 - 694).take(5)); // seq 696–700
      work.sendSinkForTest = host.handle;
      host.ackCommand(pending.frame, kCompactAckCommand);
      await tester.pump();
      await pending.future;
      await tester.pump();
      expect(commandItems(), hasLength(1));

      work.leaveSession();
      await tester.pump();
      work.subscribe('S'); // subscribe() 清空 _pendingRows → hydrate → 增量
      await settle(tester);
      expect(
        commandItems(),
        hasLength(1),
        reason: 'hydrate + 增量之后命令行必须回来，实际：'
            '${[for (final r in commandItems()) r.key]}',
      );
      expect(commandItems().single.key, 'cmd-cmd-3b7f646f-1');
      expect(commandItems().single.commandKind, 'success');
      expect(commandBubbles(), findsOneWidget);
      expect(find.text('compact'), findsOneWidget);
      expectUniqueKeys();
      expect(tester.takeException(), isNull);

      // ── 场景 2：durable 事件已被 tail refresh 拉过并进了缓存 ─────────────
      host.sessionState(running: false, status: 'idle');
      await settle(tester);
      expect(commandItems(), hasLength(1));
      work.leaveSession();
      await tester.pump();
      work.subscribe('S'); // hydrate(缓存已含 run/done) + 空增量
      await settle(tester);
      expect(commandItems(), hasLength(1));
      expect(commandItems().single.key, 'cmd-cmd-3b7f646f-1');
      expect(commandItems().single.commandText, contains('已压缩对话'));
      expect(commandBubbles(), findsOneWidget);
      expectUniqueKeys();
      expect(tester.takeException(), isNull);
    },
  );

  // ── B. 外观：毛玻璃/壁纸不得让命令气泡不可见或被浮层盖住 ───────────────

  Future<void> expectVisibleAfterCompact(
    WidgetTester tester, {
    ThemeData? theme,
  }) async {
    final (:host, :store, cache: _) = await boot(tester);
    await pumpChat(tester, store, theme: theme);
    final pending = await sendCompact(host);
    host.journalCommandRun('compact', cid: 'cmd-3b7f646f-1');
    host.journalCommandDone(
      'cmd-3b7f646f-1',
      kind: 'success',
      text: 'Compacted 105 history items (~51163 tokens).',
    );
    work.sendSinkForTest = host.handle;
    host.ackCommand(pending.frame, kCompactAckCommand);
    await tester.pump();
    await pending.future;
    await tester.pump();
    await settle(tester);

    expect(commandItems(), hasLength(1));
    final bubbleFinder = commandBubbles();
    expect(bubbleFinder, findsOneWidget, reason: '命令气泡必须在 widget 树上');
    final size = tester.getSize(bubbleFinder);
    expect(size.height, greaterThan(24), reason: '命令气泡不得塌成 0 高');
    expect(size.width, greaterThan(80));
    // 玻璃卡本体顶边 = 浮层顶 + margin.top(4)；列表 bottomPad 比浮层高少 2，
    // 最新行与透明 margin 重叠 2dp 是有意设计，但不得进入玻璃卡本体。
    final bubble = tester.getRect(bubbleFinder);
    final glassTop = tester.getRect(
      find.byKey(const ValueKey('work-composer-dock')),
    ).top + 4;
    expect(
      bubble.bottom,
      lessThanOrEqualTo(glassTop),
      reason: '最新行不得被底部输入卡玻璃盖住：$bubble vs 玻璃卡顶=$glassTop',
    );
    // 文字不得被玻璃化压成透明：标题是不透明金色，结果文字是次级色
    // (深色档 textTertiary = white54，上个版本即如此)，下限取 0.5。
    final texts = find.descendant(of: bubbleFinder, matching: find.byType(Text));
    expect(texts, findsNWidgets(2));
    for (final element in texts.evaluate()) {
      final style = (element.widget as Text).style;
      expect(
        style?.color?.a ?? 1.0,
        greaterThanOrEqualTo(0.5),
        reason: '命令气泡文字不得半透明到看不清',
      );
    }
    expect(find.text('compact'), findsOneWidget);
    expect(find.text(kCompactAckCommand['text'] as String), findsOneWidget);
    expectUniqueKeys();
    expect(tester.takeException(), isNull);
  }

  testWidgets('B1 浅色主题·毛玻璃开：命令气泡可见', (tester) async {
    usePhoneSize(tester);
    await expectVisibleAfterCompact(tester);
  });

  testWidgets('B2 深色主题·毛玻璃开：命令气泡可见', (tester) async {
    usePhoneSize(tester);
    await expectVisibleAfterCompact(
      tester,
      theme: ThemeData(brightness: Brightness.dark, useMaterial3: true),
    );
  });

  testWidgets('B3 壁纸态(会话页强制深色)·毛玻璃开：命令气泡可见', (tester) async {
    usePhoneSize(tester);
    // 会话页只看路径是否非空来切深色主题；图片文件不存在时 AppBackdrop
    // 回退纯色层，不影响本用例要验证的"强制深色 + 玻璃壳"组合。
    globalWallpaperPath.value = '${Directory.systemTemp.path}/compact_no_wallpaper.jpg';
    globalWallpaperDim.value = LensStore.wallpaperDimDefault;
    await expectVisibleAfterCompact(tester);
  });

  testWidgets('B4 毛玻璃关(实色回退)：命令气泡可见', (tester) async {
    usePhoneSize(tester);
    // boot 里写入 prefs
    final (:host, :store, cache: _) = await boot(
      tester,
      prefs: {'lens.workGlassDock': false},
    );
    await pumpChat(tester, store);
    final pending = await sendCompact(host);
    work.sendSinkForTest = host.handle;
    host.ackCommand(pending.frame, kCompactAckCommand);
    await tester.pump();
    await pending.future;
    await settle(tester);
    expect(commandItems(), hasLength(1));
    expect(commandBubbles(), findsOneWidget);
    expect(find.text('compact'), findsOneWidget);
    expect(tester.getSize(commandBubbles()).height, greaterThan(24));
    expect(tester.takeException(), isNull);
  });

  // ── C. 别名收养(2026-12-12 别名修复的回归；修复前此用例稳定失败) ────────

  testWidgets(
    'C1 别名 /压缩：ack 前到达的 command/run 收养乐观行，不得出现两条命令气泡',
    (tester) async {
      // compact 的中文别名是「压缩」(phone-lens command-mode.ts
      // BUILTIN_COMMAND_TOKENS)。手输 /压缩 时乐观行 commandName='压缩'，
      // 而 journal 的 command/run 记的是 canonical 名 'compact' ——
      // work_store _refold 的 command/run 分支靠「同名 pending 行」兜底
      // 收养，同名判断在这里必然失败，于是新建 durable 行 + 乐观行并存。
      final (:host, :store, cache: _) = await boot(tester);
      host.hello();
      await pumpChat(tester, store);

      holdSends(host);
      final future = work.send('/压缩');
      await tester.pump();
      final frame = host.sentFrames.last;
      expect(commandItems(), hasLength(1));
      expect(commandItems().single.commandName, '压缩');

      host.journalCommandRun('compact', cid: 'cmd-3b7f646f-1');
      // 压缩期间回前台 → kick() → 增量订阅把 command/run 带回来(ack 未到)。
      work.kick();
      await tester.pump();
      expect(
        commandItems(),
        hasLength(1),
        reason: '同一次发送只能有一条命令气泡，实际：'
            '${[for (final r in commandItems()) '${r.key}/${r.commandName}/${r.sendState}']}',
      );
      expectUniqueKeys();
      expect(commandBubbles(), findsOneWidget);

      // ack 到达后按 commandId 合并回一条。
      work.sendSinkForTest = host.handle;
      host.ackCommand(frame, kCompactAckCommand);
      await tester.pump();
      await future;
      await tester.pump();
      expect(commandItems(), hasLength(1));
      expectUniqueKeys();
      expect(tester.takeException(), isNull);
    },
  );
}
