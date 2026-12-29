# Changelog

版本号三处联动：host `package.json` ↔ App `pubspec.yaml`（三段 = tag，build number 只增不减）↓ Release tag。App 版本号必须与 Gitee release tag 同步 bump，否则手机端会反复弹"发现新版本"。

## 1.4.0（2026-12-29）

host 与 App 均升至 1.4.0（自 1.2.6 之后的首个发布，一并包含 1.3.7 与其后未单独发布迭代的全部 host 改动）。

### 新增：工作页对话内容搜索（DSH 0.4.0）

- `session_search` 接入 dsh 0.4.0 `sessionController.searchStream`（内置 `ctx.sessionSearch` SQLite FTS 索引：标题、提问、回复、思考、工具调用），`work_hello.capabilities.sessionSearch: true`；旧 dsh 0.3.x 自动回退旧 `search`。请求可选 `fields` / `limit` / 翻页 `continuation`，返回 `field` / 多段 `highlights` / `available` / `complete` / `indexState`。
- **会话内检索（1.4.0）**：`session_search` 新增可选 `sessionId`（走 `ctx.sessionSearch.searchSession`，命中带真实事件 `seq` / `time`，排除标题，按 `(seq 升序, prompt→thinking→response→tool-call→tool-result)` 排序，按 `capabilities().maxLimit` 取 limit）；结果带 `sessionId` 与 `within: true`；`work_hello.capabilities.sessionSearchWithin: true`（客户端据此启用「点击命中定位轮次 + 会话内搜索导航」）。
- 快照/历史分页下发前裁剪手机不读的回放字段（`assistant/message` 与 `assistant/attempt` 的 `data.stream`、`message.source.replayState`），减小 0.4.0 会话下发体积。

### 修复 / 适配

- **dsh 0.4.0 工作区记录适配**：工作区目录改从 `workspaceRegistry.environments.mainDirectory(defaultEnvironmentId)` 取（`workspaceRowsFromList` / `workspaceRowDirectory`），修 0.4.0 下手机工作页会话全部掉「未分组」。
- **Web 面板 / 悬浮窗选中项对比度修复**：分段控件选中项文字改用 `--dsw-alias-label-primary-foreground`（深色主题主按钮底色为浅色时不再白底白字）。
- 协议文档 `docs/protocol.md` 同步 `sessionSearchWithin`、`session_search.sessionId` 与 `session_search_result` 的 `sessionId/within`。
- 1.3.7 段的远程接入面、IPv6 公网直连、虚拟网配对码、仅 P2P 直连守卫、视频上传、dsh 0.4.0 兼容、会话改名等改动一并包含在本版。

## 1.3.7（2026-12-27）

host 与 App 均升至 1.3.7（跨过未单独发布的 1.2.7，1.2.1→1.2.7 的 host 改动一并包含在本版）。

### 兼容性：适配 dsh 0.4.0-rc.1

- `peerDependencies` 的 `@deepseek-ai/dsh-llm`、`@deepseek-ai/dsh-tools` 追加 `>=0.4.0-0 <0.5.0-0`（原串不动）；`cordis` / `schemastery` 现有范围已覆盖 4.3.0 / 3.21.0。
- devDependencies 同步到 cordis 4.3.0、dsh-llm 0.4.0-rc.1、dsh-tools 0.4.0-rc.1、schemastery 3.21.0，`tsc --noEmit` 通过。
- 0.4.0 移除了 `sessionController.search()`（`session_search` 原本就有 `typeof` 守卫且能力位默认关闭，无影响）、`fork` 未使用被删的 `origin` 字段；其余所用服务/事件逐项核对无破坏性变化——**host 源码无需改动**。

### 新增：远程接入面（实验，默认关闭）

- `remote` 配置项：`enabled`(默认 false) / `host`(默认 127.0.0.1) / `port`(默认 8792) / `publicHost` / `publicPort` / `scheme`(默认 https) / `hostAllowlist` / `trustProxy`。
- 独立远程监听面：**不享有 loopback 特权**（即使请求来自本机隧道，也不会命中 `/qr.json`、`/upload` 免鉴权、`/devices/remove`、`/capture` 等本机路由），Host 白名单按配置域名放行；启动失败只告警不影响主服务。现有 8791 路径逐字节不变。
- 配对二维码 v2：`lensmate://pair?v=2&scheme=https&host=<域名>&port=443&code=<码>`（仅 `remote.enabled && publicHost` 时生成；`/qr.json` 追加 `remotePayload` / `remotePngDataUrl` 可选字段；旧 v1 格式不变）。
- 支持反向代理/隧道（cloudflared、frp、nginx 等）或虚拟局域网（如 EasyTier）接入。
- **IPv6 公网直连**：`globalIpv6Addresses()` 自动发现本机全局 IPv6；`remote.enabled` 且 `publicHost` 为空时自动生成 v2 远程码（`scheme=http`、端口默认 `remote.port`）；`remote.host: '::'` 可双栈监听；boot 日志提示防火墙放行。
- **虚拟网配对码**：`pickVirtualAddresses()` 识别 EasyTier 等虚拟网卡（接口名匹配 easy/tier/tun/tap/utun/wg/wireguard/`et_\d+`（Windows EasyTier 的 `et_1`），或 `pairing.extraHosts`），额外生成 v2 虚拟网配对码并带 `lan=1`（App 按局域网语义处理：无需远程开关、可推流预览）在终端、Web 面板与 dsh 悬浮窗展示（`/qr.json` 追加 `virtualPayload/virtualPngDataUrl/virtualHost`）。Web 面板与悬浮窗只占一块二维码位，多个码时用顶部紧凑切换按钮（局域网 / 虚拟网 / 远程）切换；`GET /status` 追加 `viaVirtual`（请求是否经虚拟网卡进来），App 据此给手动/历史虚拟网记录回填「远程(虚拟网)」标志。
- **仅 P2P 直连守卫 `p2pGuard`**（默认 enabled，只对携带 `X-LM-P2P-Only: 1` / `p2pOnly=1` 的新版 App 生效）：轮询 `easytier-cli -p <rpcPortal> -o json peer` 的 `cost` 字段（`p2p`/`Local` 放行，`relay(N)`/`ring` 判定中继），中继时 HTTP 503 `P2P_RELAY_BLOCKED` / WS close 4009 `relay-blocked`；每轮巡检主动断开在途 p2pOnly 连接；`/status` 追加 `p2pGuard` 状态；未安装 easytier-cli 时降级为 unknown（放行）并在设置页提示。

### 新增：视频上传路由 `POST /upload-video`

- 与 `/upload` 完全隔离：仅接受 `video/mp4`（校验 `ftyp` magic）、独立大小上限 `limits.maxVideoUploadBytes`（默认 100MB，随 `/pair` 的 `serverInfo.limits` 下发）、幂等 `uploadId`、**只保存到电脑端保存目录**（不注入对话、不经过 attachments/composer 逻辑）、成功广播 `upload_saved`。
- `/upload` 及其注入/暂存/文件夹分发逻辑一行未动。

### 1.2.1 → 1.2.7 累积改动（随本版一并发布）

- 四 Agent 模式（标准/PTC/极简/创造）建会话；首段过程折叠；流式末段 `session_tail_done` 兜底。
- 待发送队列与发送/暂停按钮三态、子代理卡、思考深度条、过程输出预览、后台活动与完成通知。
- CUA 嵌套子调用过滤与概览（1.2.6）。
- 工作页长按会话改名 `work_rename_session`（走 dsh 原生 `sessionController.rename`，1.2.7）。
- 双勾选投递、工作区改名、工作文件下载、目录选择、模型回复图片回源等 1.2.2 能力。

**验证**：`npm test` 全绿、`tsc --noEmit` 0 错误、tsdown 构建产物已更新。

## 1.2.0（2026-11-28）

host 与 App 均升至 1.2.0。本版累积了 1.1.6 以来全部用户可见改动，并**适配 dsh 0.2.2-rc.5**（当前桌面端正式通道）。

### 兼容性：扩展到 dsh 0.2.x 全部分支

原 peer 声明对 `dsh-llm` / `dsh-tools` 的 prerelease 白名单只写到 `0.2.0-rc.1`。semver 的 prerelease 规则要求范围里存在**同 `主.次.补丁` 位**的比较符，因此 `0.2.1-rc.4`、`0.2.2-rc.5`、`0.2.3-alpha.2` 全被判为不满足——即上一版实际已经装不进当前的桌面端。现按 patch 位展开到 `0.2.9`，`cordis` 补 `4.1.0` / `4.2.0` 分支，`schemastery` 补 `3.20.0` 分支。devDependencies 同步升到 `dsh-llm`/`dsh-tools` 0.2.2-rc.5、`cordis` 4.1.0、`schemastery` 3.19.0，并在该版本类型定义下通过 `tsc --noEmit` 严格检查——**宿主源码无需任何改动**。

### 新增：历史图片不再变灰（图片像素缓存）

用户真机反馈：手机发出的图片本轮可见，答完一轮后变成灰色占位符。根因不是加载失败，而是**协议上少了一跳**——dsh 的 journal 里 image block 只带 `attachment:{attachmentId,mediaType,bytes,width,height,name}` 元数据、没有像素；桌面端靠 `session.readAttachment` 把 ref 换成 data URL，而 bridge 从未暴露这条通道，App 也没有任何取图路径。原来仅存的内存副本（`_sentImageBytes`）在乐观行被 durable 事件接管后的**下一次 refold** 就被消费掉，所以表现为「回合内可见、回合推进即灰」。

- **host**：新增 `attachment_read` 请求（`types.ts` + `bridge.ts`）——App 把 journal 里已有的 ref 原样送回，host 转发宿主的 `sessionController.attachment`（宿主会重新校验 id/格式/字节数/尺寸）并回 base64。ref 里的字段全部透传，不经手任何路径；session 是否存活不作为前提（冷会话、归档会话也能读自己的历史图）。mock 模式回一张 1×1 PNG，让 dev 接收端也能验完整链路。
- **App**：`WorkImage` 从「只要 name + 可选 bytes」扩成携带完整 durable ref（`attachmentId`/`mediaType`/`size`/`width`/`height`），`_messageParts` 解析 image block 时把这些字段全留下；新增 `resolveImageBytes()`，解析顺序固定为「内存 → 会话资产目录 → `attachment_read` 回源」，回源成功后落盘。`_BubbleImage` 改成异步加载（先在本地找，再回源），只有在**确实取不到**时才显示灰卡——此时它代表的是「这台设备拿不到」（别的设备的图、host 已无原件），而不是所有历史的默认终态。
- **发送即落盘**：adopt 分支是唯一「bytes 与 attachmentId 同时在场」的时刻，据此把本机发出的像素按 attachmentId 写进资产目录，行随后的每一次 refold / 重启 / 缓存恢复都能命中。

### 新增：缓存层附件资产目录（与文本同一套增量与回收）

- 目录布局新增 `<sid>.assets/`，一个 `attachmentId` 一个文件（内容寻址、幂等写入，重复写直接跳过）；既有的 `<sid>.ndjson.gz` / `.meta.json` / `index.json` 不变。
- **字节计入总账**：`WorkCacheMeta.assetBytes` 与既有 `bytes` 一起构成 LRU 与存储统计的口径。不加这一项，一个会话几百张图会成为 LRU 看不见的隐形膨胀。
- **生命周期跟会话走**：`delete(sid)` 连带删 `<sid>.assets/`；`_clearOrphans` 把「只有资产目录、日志已没」的目录整片收走；`purgeAll` 照旧删整棵 `work_cache`。init 时按磁盘实况重算资产字节，防止外部清理后 LRU 拿虚高的账多删会话。
- 会话已不在 index 时 `writeAsset` 直接丢弃（在途回源结果晚到于 LRU 淘汰的窗口），避免制造运行期孤儿。

### 新增：添加文件（任意文件进会话）

- **入口**：composer 左下角常驻「+」，第一层「添加图片 / 添加文件」，图片再进第二层（相册 / 取景拍一张），原有两条图片来源不变。文件条数上限 4、单文件 32MB。
- **host**：`work_send` 新增 `files[]`。文件**不能**像图片那样内联准入——`PromptContentPart` 的 file 分支只接受 `{type:'file', receiptId}`，宿主的 `resolvePromptFileReceipts` 会把 receipt 换成 durable `FileAttachmentRef`，直接塞 ref 会被拒为 `FILE_NOT_STAGED`。因此 host 逐文件走自身的 `fileUploads.uploadStream`（它自己按 sessionId 解析 agent，冷会话会给出可读失败原因），拿到 receipt 后再 prompt。日志行与 ack 都带上 `+Nfile`。
- **App**：新增 `WorkSendFile` 与 `WorkFileAttachment`，`send()`/`retry()` 都能带 `files[]`（超时信封从 20s 提到 120s）；`_messageParts` 新增 `type=='file'` 分支；用户气泡渲染文件卡片（按扩展名给图标 + 文件名 + 大小）；`FileAttachmentRef` 没有 mediaType，类型只能按扩展名推断。命令消息与附件仍然互斥。
- **选文件**：走 App 自带的 `lensmate/filepicker` MethodChannel（Android SAF `ACTION_OPEN_DOCUMENT`），**不引入 file_picker**——本工程是 AGP 9 + `android.builtInKotlin=false`，在这个组合下任何版本的 file_picker 都编不出自己的 Kotlin 源码：11.0.3 在 AGP 9 时跳过 apply Kotlin 插件，12/13 靠读 `android.builtInKotlin` 判断但插件工程看不到主工程的 gradle.properties；而把该开关改成 `true` 又会撞上 mobile_scanner 5.x 等老插件（它们无条件 apply `kotlin-android`，AGP 9 下直接报错）。SAF 是 Android 自带能力，不需要插件也不需要权限。

### 修复（首轮验收后）

- **修复：命令面板偶发缺 `/compact`（以及任何 agent 作用域命令）**。根因是两层叠加：① host 的 `commands.list(agent)` 在会话未激活（冷会话 / 刚 fork 出来的会话）或命令注册表尚未完成挂载时只返回部分命令，而手机端订阅**有意不激活**会话；② App 的 `_loadCommandList` 一旦拿到结果就按会话永久缓存（`if (_commandList != null) return`），一次残缺结果会钉死到离开会话为止——所以表现为「偶发、fork 出来的会话概率高、大部分时候正常」。修法三处叠加：host 侧把 `list()` 结果与六个内置命令表（goal/plan/feedback/compact/permission/export）合并（host 描述优先，缺的补上）；host 订阅 `commands/change`（300ms 去抖）并向手机广播 `commands_changed`，命令注册表一变化就让 App 缓存失效；App 每次打开面板都重新要目录，并在客户端再合并一次内置命令兜底旧 host。
- **修复：`@` 引用面板空白（冷 / fork 会话）**。`fileReferences.list(agent)` 需要 live agent，会话未激活时旧实现直接 `ack ok:false` → App 显示「无匹配」，看起来就是文件列表空了。现在 host 在无 agent 时用会话 cwd **直读文件系统**给出候选（只读、无副作用，路径 containment + realpath 双重校验，目录在前、名称 zh 排序、上限 12，支持 `dir/name` 下钻），响应带 `degraded:"no-agent"`；agent 路径也加了一层「返回空时回落到 cwd 直读」。App 用该标记显示「电脑端尚未激活该会话，以下来自工作目录」，ack 失败时显示「候选读取失败」而不是伪装成「无匹配」。
- **修复：同一个 `@` 查询失败后重新打开不重试**。`_showSuggest` 的相同 query 短路会让上次的空/失败结果一直被复用；现在 mention 结果为空时重新打开会重发查询。

### 新增：上下文卡 / 命令 chip / 工作区列表分组等

- **新增：会话设置「上下文」卡（双端）**。会话设置弹层从两张卡变三张，第三张直接显示「上下文占比 · 缓存命中 · 输出速度」（如 `22% · 98% · 202 tok/s`），样式与模型/权限卡一致；点进去的二级弹层有上下文占用进度条、已用/容量 token、缓存读/缓存写/未缓存输入/输出四个桶、输出速度、首字延迟、模型/工具耗时与回合/步数。数字全部来自 dsh 原生会话投影（`contextPressure` / `tokenUsage` / `sessionStats`，host 经 `sessionController.projections` 读取，不自行估算）：占比口径 `projectedTokens ?? pressureTokens` / `contextWindow`（压缩感知），命中率口径 `cacheRead / (uncached + cacheRead + cacheWrite)`（partial hit 不夸成 100），速度口径 `decodeTokens / decodeMs`（全会话平均）——与桌面端 StatsPills / ContextMeter 逐条对齐。旧 host / 冷会话 / 模型未上报 usage 时逐组显示「—」或「未获取」，绝不假 0。host 新增只读 `session_stats_req`；旧 host 静默不 ack 时 App 6 秒超时静默，入口层打开不受阻塞。
- **改进：composer 命令与引用原子 chip（App 端）**。从 `/` 命令目录与 `@` 引用弹层选中的项不再作为普通字符插进正文，而是变成独立的一条 chip 栏——位于附件缩略图之下、输入框之上，chip 多到溢出时整条横向滑动；正文独占输入框整行（早先 chip 排在输入框内同一行，选中一个命令后正文只剩右侧窄窄一列，真机排版不可用，已按用户反馈移出）。chip 光标/选区进不去、不能逐字删，只能点 X 整块删除；命令永远排在第 0 位（先选引用再选命令也会排到最前），正文作为命令参数/普通消息。发送时按「命令 → 引用 → 正文」拼回原文（`/compact @lib/main.dart 说明`），与桌面 Lexical 原子节点的提交语义一致。目录候选仍保持正文文本（补全中间态要继续输入），文件/会话引用选中即 chip 化。
- **修复：命令/引用面板的 ListTile debug 断言（App 端，顺带）**。面板容器由带底色的 `Container(decoration)` 改为 `Material`，修掉 debug 构建下打开面板即触发的「ListTile background color or ink splashes may be invisible」断言（真机 debug 红屏）。

### 1.1.6 之后累积的其余改动

- **新增：权限卡（双端）**。工作会话入口新增权限档位卡，档位清单由 host 的 `permission_catalog_req` 从宿主动态读取（底层为 SandboxMode + ApprovalPolicy 两旋钮，常规三档 + 实验插件挂载的「自动审查」，绝不硬编码）；切换走与桌面同款 `/permission <档位名>` 命令（命令日志留痕），成功/桌面侧变更均经 `permission_changed` 广播回推；会话冷（未激活）时只读并提示先发一条消息。
- **新增：审批/提问卡的后进入可见性**。电脑端已发出、手机后才进入会话的审批与提问不再只剩「请在电脑上处理」：活卡（5 分钟应答窗内）在订阅尾部按「快照 → 原帧重发 → approval_state → 立即 poll」补发；超过应答窗但桌面尚未裁决的过期卡保留 30 分钟原样重发（`answerable:false`），App 渲染为只读卡并提示到电脑端处理。
- **新增：会话缓存 + 增量同步**。进入会话先 hydrate 本地缓存并带 `sinceSeq` 订阅，只拉增量；`session_snapshot` 新增 `kind/headSeq/anchor/reset/chunkIndex/done` 等对账元数据，接缝按 anchor 校验、缓存比宿主新或日志截断时 `reset` 全量重放；`session_snapshot_begin` 让加载文案在读取阶段即切到「电脑端正在读取会话」。
- **新增：思考流折叠**。回合折叠头显示「思考 N 段 / 工具调用 N 次」，展开可见完整思考与工具过程；移除与折叠组零数据关系的重复白块，纯思考阶段只在折叠头提示。
- **改进：多功能入口**。「模型 / 权限」双卡入口，模型长名不再溢出、支持搜索；权限卡可切档。
- **修复：命令紫气泡即时显示**。发送 `/compact` 等斜杠命令后紫气泡立即出现，不再等下一次 refold 顺带刷新。
- **新增：定位条**。工作对话页贴边定位条（总开关 / 左右吸附 / 压缩前历史是否占刻度，收拢在「定位条设置」子页）；关闭总开关时连手势命中层一并摘除，纵向拖动全部交还列表滚动。
- **修复：空白会话「伪对话流」**。加号新建后未发言即退出，会话列表不再残留电脑端看不到的空白条目；再进空白会话直接显示空聊天，不再卡加载超时（host 对 blank 会话跳过 `readSession` 直接回空快照）。
- **修复：执行中回合折叠跳顶**。正在执行的回合折叠块展开后再折叠，不再有概率瞬移到会话最上头；锚定补偿改为只由实测缓存驱动收起向，估算仅服务展开向。
- **改进：工作默认开启**。设置里的工作开关默认打开（从未手动关过即启用），去掉实验期警告横幅与开启前的 3 秒确认弹窗，拨动即生效；设置入口移到「显示」之后；文字大小说明改为「更改工作页及工作对话文字大小，其他标签页不受此控制。」
- **修复：缓存完整性与多分片快照（防止「手机端少一段、电脑端还在」）**。多分片快照改为只有首片执行重置清空，封口必须同时满足「末片 + 分片到齐 + 事件数对齐 + 非 hasMore 降级窗口」；本地自检发现缓存与主机分叉（anchor 不符 / headSeq 倒退）且当前是 delta 帧时，不再拿增量当全量重建，改为丢弃本帧并重发一次全量订阅；缓存层修复损坏后复用旧 complete 标记、并发首写覆盖、删除与在途写竞态（删除挂写链尾 + 代际作废）、index 写并发、同 seq 重复落盘（按 seq 去重取最后）；事件未变化时 markComplete 只写 meta，不再整份重写大会话缓存。
- **新增：关于和帮助页搜索与定位 + 工作章节（App 端）**。帮助内容改为数据驱动，顶部搜索框实时过滤（空格分隔多关键词全部命中，忽略大小写，命中词高亮，无结果显示提示），分组快捷 chip 一键滚动定位到「快速上手 / 常用设置 / 工作 (Beta) / 连接与异常处理」；同时补齐「工作 (Beta)」章节 13 条（打开页签 / 会话列表 / 手机参与对话 / 新建空白会话 / 审批与提问 / 权限档位 / 模型切换 / 折叠与执行过程 / 定位条 / 文字大小 / 分叉归档产物 / 缓存与增量 / 异常处理），并修正旧条目里已改名的设置路径（「设置 → 画面」「设置 → 裁剪」统一为「设置 → 拍摄与上传」）。
- **新增：存储管理（App 端，设置 → 工作 (Beta) → 存储管理）**。分类显示本机数据占用——工作会话缓存（按电脑计份数）、工作下载（文件数）、历史留档图片（张数）、上传队列（真正待传的文件数）、其他应用文件（Flutter 资源副本/调试遗留），给出合计；每类可单独清理（二次确认）。实测定位到「用户数据」偏大的主因是 `app_flutter/flutter_assets` 这份 128MB 历史资源副本（release 版从安装包读取资源，不使用它），「其他应用文件」可一键释放；上传队列统计已修正：常驻的 `queue.json` 元数据不再被误算成一个待传文件。

### 新增：会话列表按工作区分组（双端）

host 在会话列表推送中新增可选工作区清单（目录路径与标题；工作区服务探测失败或旧版 host 不带该字段）；App 端会话列表按目录分组渲染——组头显示工作区目录、成员会话数与展开箭头，点击组头展开/收起并持久记忆（重启后保持），搜索过滤时自动展开全部命中组（穿透期点击仍记忆展开状态，清空搜索后生效）；零成员工作区同样显示组头并带「＋」按钮，一键在该目录新建会话；host 未下发工作区数据时自动退化为原有平铺列表，行为与旧版完全一致。

- **新增：工作区组头「删除工作区」按钮（App + 协议 + host 三层）**。会话列表每个工作区组头新增「删除工作区」入口，App 端发起、协议层承载、host 端执行，三层同步落地。
- **改进：未登记目录的会话统一归入「未分组」伪工作区（置尾）**。此前未在电脑端登记为工作区的目录按目录名拆成多个散组（外观与工作区组一致、仅缺删除按钮，易误读为"消失的工作区"）；现全部合并进列表末尾的单个「未分组」组，与电脑端工作区树的"未分组"分区对齐；成员条目带目录名副标题便于区分来源；组头提供「归档全部会话」按钮（确认弹窗二次确认、运行中的会话自动跳过、会话进归档记录不丢失，归档后该组自动消失）。

### 改进与修复（第二批）

- **改进：工作文件同步反馈（App 端）**。会话文件抽屉打开期间每 10 秒静默轮询电脑端文件状态（只读接口、无写入副作用）；电脑端文件与本地已下载副本大小不一致时，该行以琥珀色标注「已过期」并出现刷新按钮，点刷新重新下载最新版本（双侧大小均已知才判定，避免误标）；点击行本身仍打开本地副本，保持既有行为。
- **修复：对话折叠与回合状态（App 端）**。回合折叠/展开状态改按会话隔离（此前所有会话共用一套键，互相串扰），切换或断开会话时清理对应状态避免残留；折叠规则收口为统一行为——已结束回合默认折叠、手动展开的状态逐回合记忆，未结束回合保持展开，答案行始终平铺可见；执行中的回合显示中性色「执行中」旋转图标，修复进行中回合被旧判定误标绿色完成对勾；实时回合与历史回合使用同一套键衔接，实时回合结束后由历史数据平滑接管；无法归组的消息降级为平铺展示，内容不丢失。
- **修复：宿主加载 profile 安装副本导致修复不生效（部署侧，非代码 bug）**。症状是开发目录的修复在真机上看不到。根因是宿主实际加载的是 profile 安装副本 `phone-lens@1.1.6`，而修复位于开发目录 `packages/phone-lens/lib/index.js`，从未到达加载路径；叠加宿主进程自早前启动后未重启，`require` 缓存旧 lib。结论：改 host 代码后必须重新 build 并重启 dsh；profile 依赖为版本号形态时需先重装形态再重启，仅重启无效。

### 大屏适配与审计加固

- **App 端 — 大屏适配**：宽屏（宽>高 或 ≥600dp）自动切换侧边导航栏（NavigationRail）三栏布局，窄屏竖屏布局与行为一字未动；AndroidManifest 显式方向锁定与受限窗口兼容属性（`PROPERTY_COMPAT_ALLOW_RESTRICTED_RESIZABILITY`，方向覆盖属性有意不设）；`build.gradle` 显式固定 targetSdk 36，防 Flutter 升级静默翻转大屏行为；更新检查失败（网络异常等）不再误清"发现新版本"角标。
- **App 端 — 取景器与生命周期**：取景器横宽屏模式画面不变形（控件侧向排布，竖屏行为零变化）；相机控制 `socket.states` 订阅泄漏修复（重订与 dispose 均取消旧订阅）；相机初始化异步间隙补 mounted 守卫。
- **App 端 — 稳定性批量修复**：配对服务器去重改按 host:port（同址重配对不再卡片抖动）；状态帧失败 ack 不再误写缓存；变更确认去重键带会话隔离（`<sessionId>:<seq>`）；工作历史补传携带 `sinceSeq` 增量参数（配合 host 侧 seq 隔离）；配对记录解析逐条容错（坏条目跳过，其余保留）；预览编码器启动失败可安全重试（isolate 泄漏防护）；Gitee 更新检查忽略 beta/预发布版本（不再误判为"最新"）；工作 WS 帧、拍照回调等处类型容错（坏帧丢弃不崩溃）；HTTP 非 JSON 响应错误归一；裁剪判空、媒体类型嗅探对齐、flash/codec 资源泄漏、取消顺序等十余处守卫；更新 feed `per_page` 10→100（防列表截断漏检）。
- **host 端 — 安全加固**：全部 HTTP/WS 端点校验 Origin 仅放行本机（loopback）来源；`/info` 不再向局域网暴露插件版本；文件读写路径 realpath 复验（防符号链接逃逸，fail-closed）；Windows 保留设备名（CON/NUL/COM1…）与尾部点文件名清洗；设备 id/name 长度与字符校验；上传重放防重键按设备隔离；移除无任何调用方的 `debug_call` 特权调试方法。
- **host 端 — 会话与资源**：工作会话快照重置并发竞态修复（seq 隔离语义保持）；审批超时双向对账（App 卡片与 host 状态一致收敛）；服务停机时 work WebSocket 显式 terminate 加速收敛；`tools/*` 空 catch 改 warn 日志；工作页面定时器泄漏修复、DOM 注入安全化（textContent）。
- **Web UI**：悬浮球配对二维码首拉失败后自动退避重试（15s/30s/60s 三档封顶），不再永久卡"加载中…"；重试仅调用本机只读接口，绝无自动写操作或对话注入。

## 1.1.6（2026-11-14）

- **新增：「工作」功能（Beta，双端）**。手机直接参与电脑上的 AI 会话——实时对话、发图、审批确认、斜杠命令与 @ 引用；会话产物可下载、可用其他应用打开。双端均需更新至 1.1.6，并在各自设置页打开「工作」开关后生效。
- **新增：多设备 presence 卡片**。多台手机可同时在线互不干扰，右上角设备卡片一眼看清谁在哪个会话。
- **改进：快照 delta 与 seq 隔离**。工作会话状态改快照 + 增量下发，订阅按会话 seq 隔离，修复多会话消息串台。
- **修复：文件堆积**。历史照片与会话产物自动回收，不再无限堆积。
- **改进：端口 fallback 8791-8800**。默认接收端口 8791 被占用时自动依次尝试 8791-8800，Web 端端口发现窗口同步适配。
- 其他：连接与传输效率优化（Gitee v1.1.6 发布说明）。

## 1.1.5（2026-11-07）

- **新增：裁剪页精细编辑（App 端）**。画笔/马赛克模式下双指捏合缩放 + 拖动平移整幅画面（1x~6x，以双指中心为锚点），放大后可做精细标注；右上角出现「回原比例」小按钮一键复位。缩放只是视图变换，笔画/裁剪框数据全部保持在图像空间，导出结果与屏幕所见严格一致，与裁剪、画笔、马赛克、旋转互不干扰（旋转/翻页自动复位缩放）。
- **修复：双指缩放残留误触笔画点**。双指落下时自动清扫 600ms 内未延伸的单点笔画（缩放前每根手指的落点都会留下一个小点），有意画的单指点不受影响。
- **改进：次级工具栏可收起**。画笔/马赛克激活后再次点击主工具栏按钮收起参数面板（工具保持激活），不再遮挡画面编辑区域；切换到其他工具时自动重新展开。
- **改进：笔画大小改滑条连续调节 + 六色画笔**。三档圆点按钮换成滑条（画笔宽度约图像宽度 0.4%~8%、马赛克块 1%~12% 拖动即见），新增红/蓝/黄/绿/黑/白色板，颜色贯通预览与最终导出（原固定红色）。
- **改进：上传画质四档 → 五档**：原图（原始尺寸）/ 高（2048px 超精细细节）/ 中（1280px，**默认改为中档**）/ 低（960px，约 130KB）/ 极低（320px 细节不可辨认）；已保存的旧档位选择自动按新参数生效，无需重新设置。
- **修复：有标注内容时旋转直接清空无提示**——现在先弹「清除标注并旋转?」确认框，空画面旋转不弹窗。
- **修复：Gitee `releases/latest` 端点"最近编辑"陷阱**（双端三处：App `update_check`、host `apk-link`、host `update-check` 改用 releases 列表端点 + 客户端版本比较取最高 tag）。此前在 Gitee 网页上编辑/改名任何老发行版都会让 App 误判"已是最新版本"、二维码指向旧 APK，三处全部中招；现摆脱对该端点语义的依赖。

## 1.1.4（2026-11-03）

- **新增：推流画质四档可调（App 端）**。设置 → 拍摄与上传 → 推流画质：极低（320P 8fps）/ 低（480P 10fps）/ 中（默认，640P 10fps，与升级前取景画质一致，跟随电脑端下发参数）/ 高（720P 10fps）。仅影响电脑端实时取景，不影响拍摄照片画质（照片仍由"上传画质"决定）；切换下一帧即生效，无需重启预览或重连；帧协议不变（裸 JPEG 二进制），host 与 Web UI 零改动，新老版本双向兼容，无需版本门槛。推流画质存独立档位键，不被电脑端下发的预览参数在重连时覆盖（"中"档则严格采用下发值）。
- **修复：会话追踪数据面与宿主真实状态脱节（热重载补漏）**。`agent/created` 只在 agent 创建瞬间派发一次（无回放，cordis 事件无 retain），插件（重）加载晚于会话创建时内部存活表/活跃目标为空。现在声明 `agents` 服务依赖，服务就绪后枚举 `ctx.agents.list()` 回填：运行中的会话立即成为投递目标（与 `agent/status`→running 同语义），空闲会话进入存活表（pinned 目标模式可解析）；无 agents 服务的环境（standalone/dev）自动跳过，任何回填异常都不影响接收服务。
- devDependencies 对齐宿主实际运行版本并钉死精确版本（cordis 4.0.5、dsh-llm 0.2.1-rc.4、dsh-tools 0.2.1-rc.4、schemastery 3.18.5），类型参考与 0.2.1 一致；peerDependencies 范围不变。
- 文档勘误（docs/dsh-caps.md、docs/architecture.md）：移除对 0.1.7 已删除 `agent/session-start` 事件的引用；补记 live ctx 事件（`dsh-agent-loop` 派发）与持久会话日志事件（`agent/inbox/spliced`）的两层模型，防止按单包检索误判事件死活。

## 1.1.3（2026-10-16）

- **新增：前后置镜头切换（双端）**。手机端取景器右上角新增镜头切换按钮（单摄设备自动隐藏，切换中转圈）；电脑端新增模型工具 `phone_camera_lens`——`lens` 传 "front"/"back" 切换镜头，不带参数查询当前镜头与设备可用镜头（工具对相机关闭的手机同样可用：仅记录偏好，下次开启生效）。需手机端 ≥ 1.1.3，沿用三档失败判定。
- **精简：`phone_camera_zoom_info` 并入 `phone_camera_zoom`**——不带参数调用 zoom 即查询当前倍数与支持范围（手机端早已支持，纯工具层冗余）；工具总数 7→6。`phone_camera_pause`/`resume` 审查后保留独立（反义动作直命名对模型更清晰）。
- **修复：悬浮面板弹出方向左右反了**——球靠左时面板向左弹出被屏幕裁掉（水平侧判定与锚点类语义相反），现已按"空间大的一侧展开"正确选择。

- **悬浮球可拖拽、可调大小**：按住悬浮球可拖到屏幕任意位置（自动限制在视口内，窗口缩放后自动收回）；设置页新增"悬浮球"分组——三档大小、四角停靠（左上/右上/左下/右下）、锁定位置防误拖、一键恢复默认。取景面板/重命名/下载码弹层会根据悬浮球位置与面板实际高度智能选择弹出方向（上下左右四向），弹出动效随之适配。
- **保存文件夹改为浏览选择**：拍照模式选"注入并保存/仅保存"后，目录输入旁新增"浏览…"按钮，弹出资源管理器式文件夹选择框（上级/主目录/盘符切换、逐级进入、选完即存）。手输/粘贴路径仍然可用。浏览器网页拿不到系统目录选择对话框的绝对路径，故由接收端（loopback 专属接口）遍历目录树提供。
- **设置页重构**：官方设置页（设置 → PhoneLens）整理为三张卡片——"模型相机工具"（启用/免确认开关 + 工具清单说明）、"悬浮球"、"连接"。接收端口从悬浮窗 ⚙ 面板移入设置页（保存即时生效，无需刷新）；悬浮窗 ⚙ 只保留高频的拍照模式与保存目录。
- **修复：变焦/暂停工具间歇误报"手机 App 版本过旧"**。手机 WS 重连后 host 端把相机元数据重置，而 App 版本只随预览流启动的 hello 上报——预览关闭或重连后的秒级窗口内，版本门槛读到空值，把正当版本的手机误判为过旧。现在失败原因分三档（没有已连接的手机 / 刚重连握手尚未完成 / 真版本不足），门槛检查前短暂等待（≤1 秒），App 端连接建立即上报版本（新 `app_info` 消息，不再绑定预览流启动）。
- **安全：HTTP 与 WebSocket 全面校验 Host 头（DNS rebinding 防护）**。合法客户端一律以 IP 字面量或 localhost 访问，域名形式或缺失的 Host 头一律 403 拒绝。
- 补齐 CHANGELOG（0.3.6 起此前全部缺失）。

## 1.1.2（2026-10-12）

- 模型变焦双工具：`phone_camera_zoom`（设定/步进）与 `phone_camera_zoom_info`（查询倍率与范围），直接驱动手机原生变焦。
- 修复：扫码配对成功后 socket 未即时重建（ValueKey 恒定导致不重连），现随 host/port/deviceId/token 变化自动 rebind。
- 三路并行审查后约 31 项修复，含上传队列体积膨胀三路径（孤儿文件、切模式清存量、failed 队列上限 20）。

## 1.1.1（2026-10-08）

- 幽灵回调守卫：被替换连接的迟到消息不再污染新连接的心跳、指令与状态。
- wifi 掉线渲染为"连接丢失"（offline）而非"预览关闭"：帧停 + 应用层保活同停才判离线，双条件防误判。
- Gitee APK 附件双后缀（`.apk.apk`）宽容匹配。

## 1.1.0（2026-10-05）

- 模型相机工具：`phone_take_photo`（拍照直达模型上下文，不落用户所选拍摄模式）、`phone_camera_pause` / `phone_camera_resume`（收起/唤醒手机相机）。
- 取景器双指缩放与闪光灯开关；裁剪笔画与马赛克涂鸦。
- 上传队列与画质档位（低/中/高）；远程拍照手机端震动提醒。

## 1.0.3（2026-10-04）

- 互唤醒心跳治半开 TCP（wifi 切换/宿主休眠后连接假死）：应用层 ping/pong 自举协商，兼容不带心跳的老版本宿主。
- 设置页返回卡顿修复（tab 感知的相机重开时机）。
- APK 精简为 arm64-only（约 25MB）；默认画质改为"中"；移除颜色校正。

## 1.0.2（2026-09-30）

- APK 下载链接改由 Gitee latest-release API 动态解析，宿主端不再需要逐版本改常量。

## 1.0.1（2026-09-30）

- 修复：二维码中的 APK 链接仍指向 Gitee v0.3.11 资产。

## 1.0.0（2026-09-30）

- APK 从 70MB 瘦身至 44MB；设置收纳为统一设置页；空闲自动关闭相机；启动时检查更新角标；历史照片自动清理。

## 0.3.11（2026-09-30）

- 手机端上传队列（断网排队、恢复后串行补传）；画质档位；`/upload` 幂等（uploadId 重试不重复入库）。
- 重连稳定性修复；应用内更新检查（Gitee latest + 24h 节流）。

## 0.3.10（2026-09-30）

- 适配 dsh 0.2.0 官方桌面端：peer 依赖版本范围放宽，`dsh-app://` 来源加入 CORS 白名单。

## 0.3.9（2026-09-29）

- APK 下载二维码指向 Gitee v0.3.8 资产。

## 0.3.8（2026-09-29，仅 App）

- 手机端全面审计修复：上传链路、状态机与提示文案。

## 0.3.7（2026-09-29）

- 拍摄模式（composer / folder / both）；预览关闭状态识别；手动触发二维码轮换修复。

## 0.3.6（2026-09-28）

- 取景画面旋转跟随手机物理握持方向，照片按所见即所得烘焙旋转。
- 适配 dsh 0.1.7-rc.2：`agent/created` 事件与基于 paste 事件的 composer 注入。

## 0.3.5（2026-09-20）

- 回退 0.3.3/0.3.4 的实验性投递模式，自 0.3.2 稳定线继续。
