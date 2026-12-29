# PhoneLens 传输协议规范 v1

电脑端接收服务(默认 `0.0.0.0:8791`)。所有响应均为 JSON(除二进制端点),错误统一为:
`{ "error": { "code": "<CODE>", "message": "<人类可读>" } }`

## 0. 鉴权总则

| 判定 | 结果 |
|---|---|
| 来源 IP 为回环(127.0.0.1 / ::1) | 全部端点放行(本机降级页 / Web UI 小窗 / 冒烟脚本) |
| 非回环 + `POST /pair` + 有效配对码 | 放行,签发设备 token |
| 非回环 + 其余请求 + 有效 `X-LM-Device` + `X-LM-Token` | 放行 |
| 非回环访问 `/ws/view` `/view.html` `/qr*` | **403**(预览与二维码不外泄) |
| 其余 | 401 `AUTH_REQUIRED` |

Header:`X-LM-Device: <deviceId>`、`X-LM-Token: <deviceToken>`

1.3.7 起新增**独立远程接入面**(`config.remote`,默认关闭):单独监听一个端口,请求**永不享有回环特权**,不会暴露 `/qr.json` 等本机路由,详见 §6。

## 1. HTTP 端点

### GET /info —— 无鉴权(非回环可达,供探测)
```json
{ "name": "PhoneLens 直连取景", "version": "0.2.0", "requiresPairing": true }
```

### POST /pair —— 配对(非回环)
请求:`{ "code": "12345678", "device": { "id": "<uuid>", "name": "Pixel 8", "model": "<model>" } }`
成功:`{ "token": "<64hex>", "serverInfo": { "preview": { "maxWidth": 854, "maxHeight": 480, "fps": 6, "jpegQuality": 60 }, "limits": { "maxUploadBytes": 10485760, "allowedTypes": ["image/jpeg","image/png"] } } }`
1.3.7 起 `serverInfo.limits` 另带 `maxVideoUploadBytes`(默认 `104857600` = 100MB,视频上传独立上限,详见 `POST /upload-video`)。
错误:`PAIR_CODE_INVALID` / `PAIR_CODE_EXPIRED` / `RATE_LIMITED`
配对码一次性,使用即焚;同 deviceId 重复配对=换发 token(旧的失效)。

### POST /upload —— 上传图片(回环或已配对设备)
- Header:`Content-Type: image/jpeg|image/png`,body = 原始字节
- Query:`?name=shot_20260214_153001.jpg&captureId=<可选,关联快门指令>&note=<可选,URL-encoded 备注>&target=<可选,sessionId>`
- 成功:`{ "ok": true, "attachmentId": "<dsh attachmentId>", "width": 4000, "height": 3000, "bytes": 2330112, "delivered": { "sessionId": "...", "mode": "followup" } }`
- `delivered: null` 表示已入库但未注入(无活动 agent)
- 错误:`AUTH_REQUIRED` / `TYPE_NOT_ALLOWED` / `TOO_LARGE` / `BAD_MAGIC` / `RATE_LIMITED` / `STORE_FAILED` / `NO_TARGET`

校验顺序:鉴权 → 限流 → Content-Type 白名单 → Content-Length ≤ max → 读入(流式,超限即断)→ magic bytes → `ctx.attachments.saveImages`(深度校验+持久化)→ 注入。

### POST /upload-video —— 上传视频(1.3.7 起,仅存到文件夹、不注入对话)
与 `POST /upload` 完全隔离的独立路由:鉴权同 `/upload`(回环或已配对设备 token),成功只把视频写入电脑端保存目录(`appSettings.effectiveSaveDir()`),**不走附件库、不进 composer、不触达 `captureId`/暂存/`app_settings`**。
- Header:`Content-Type: video/mp4`(允许带参数;其他类型 415 `TYPE_NOT_ALLOWED`)
- Query:`?name=<可选文件名>&uploadId=<可选幂等 id,^[\w-]{8,64}$>`
- 大小上限:配置项 `limits.maxVideoUploadBytes`(默认 `104857600` = 100MB),与图片的 `maxUploadBytes` 相互独立;`Content-Length > 上限` 或流式读入超限 → 413 `TOO_LARGE`
- MP4 magic 校验:缓冲区 ≥ 12 字节且第 4~8 字节为 `ftyp`(前 4 字节为 box size),不匹配 → 415 `BAD_MAGIC`
- 文件名:`name` 默认 `video_<ISO时间>.mp4`,截断 120 字符、清洗非法字符,并保证以 `.mp4` 结尾;重名自动追加 ` (2)` 等序号不覆盖
- 幂等:与 `/upload` 共用 replay 机制(key `<deviceId|@loopback>:<uploadId>`,10 分钟内命中直接回放原 200 body,不重复写盘)
- 成功:`{ "ok": true, "bytes": 1234567, "width": 0, "height": 0, "storage": "file", "deliverReason": "saved-to-folder", "name": "video_....mp4", "dir": "<保存目录>" }`;同时向 view 广播 `{ "type": "upload_saved", "name": "<文件名>", "dir": "<保存目录>" }`
- 错误:`AUTH_REQUIRED` / `TYPE_NOT_ALLOWED` / `TOO_LARGE` / `BAD_MAGIC` / `STORE_FAILED`(写盘失败 500)

### GET /status —— 运行状态(鉴权同上)
```json
{ "version": "1.0.4", "devices": [ { "id": "...", "name": "Pixel 8", "online": true, "streaming": true, "lastSeenAt": 0 } ],
  "camera": { "connected": true, "fps": 5.8, "latencyMs": 310 },
  "target": { "mode": "latest", "sessionId": "...", "sessionTitle": "..." },
  "lastInjection": { "at": 0, "sessionId": "...", "attachmentId": "..." } }
```

### GET /targets —— 可注入会话列表(鉴权同上)
`{ "targets": [ { "sessionId": "...", "title": "...", "active": true, "running": false } ], "default": "<sessionId|null>" }`

### GET /qr.png / GET /qr.json —— 配对二维码(仅回环)
`qr.json`:`{ "code": "12345678", "expiresAt": 0, "payload": "lensmate://pair?v=1&host=192.168.1.20&port=8791&code=12345678", "urls": [ "http://192.168.1.20:8791" ], "pngDataUrl": "data:image/png;base64,..." }`

二维码 payload 字段:`v`(协议版本)、`host`(单选主 IP;多网卡时取最优,其余在 /qr.json urls)、`port`、`code`。

1.3.7 起 `/qr.json` 追加可选字段 `remotePayload` / `remotePngDataUrl`(未启用远程面或无法生成远程码时为 `null`;旧字段逐字节不变)与 `virtualPayload` / `virtualPngDataUrl` / `virtualHost`(无虚拟网地址时均为 `null`),并新增远程 / 虚拟网 **v2** 配对 payload,详见 §6.1 / §6.2 / §6.4。

## 2. WebSocket

### 2.1 /ws/camera —— 手机 uplink(非回环 + 设备 token;每设备仅 1 连接,新顶旧)
- 连接 query:`?deviceId=...&token=...`
- **二进制消息** = 单帧 JPEG(无头;尺寸/质量以 hello 协商为准),单帧 ≤ previewFrameMaxBytes
- **文本消息**(JSON):
  - 手机→服:`{"type":"hello","width":854,"height":480,"fps":6,"appVersion":"1.0.4"(可选,App 版本,供双端一致性提醒;老 App 不带)}`
  - 手机→服:`{"type":"bye"}`(主动停流)
  - 服→手机:`{"type":"set_preview","maxWidth":854,"maxHeight":480,"fps":6,"jpegQuality":60}`(服务端可动态调)
  - 服→手机:`{"type":"capture","captureId":"<uuid>","note":"可选备注","direct":<可选>true}`
    (`direct:true` = 模型主动拍照(phone_take_photo 工具):host 侧照片直入模型上下文,不走用户拍照注入模式)
  - 手机→服:`{"type":"capture_result","captureId":"<uuid>","status":"taken"|"declined"|"failed"}`
    (随后照片走 `POST /upload?captureId=...`;captureId 关联回执)
  - 服→手机:`{"type":"camera_idle","reqId":"<uuid>"}` / `{"type":"camera_resume","reqId":"<uuid>"}`
    (模型工具:让手机摄像头提前进入空闲/立即恢复拍摄;手机处理后必须回执)
  - 手机→服:`{"type":"camera_state","reqId":"<uuid>","state":"idle"|"live"|"failed"}`
    (camera_idle/camera_resume 的执行回执;reqId 原样带回)
- 心心:双方 20s ping/pong(ws 协议层);90s 无帧且无 pong 判离线

### 2.2 /ws/view —— 浏览器 downlink(仅回环;Web UI 小窗与降级页共用)
- 连接即收:`{"type":"meta","camera":{"connected":true},"preview":{"width":854,"height":480}}` + 缓存的最近 1 帧
- 后续:二进制 JPEG 帧(与 camera uplink 同节拍扇出)
- 事件:`{"type":"device","online":true,"name":"Pixel 8"}` / `{"type":"capture_pending","captureId":"..."}` / `{"type":"injected","captureId":"...","sessionId":"...","attachmentId":"...","ok":true}` / `{"type":"error","code":"NO_CAMERA"}`
- 控制:客户端发 `{"type":"capture","note":"可选"}`(服务端生成 captureId 转发手机,并回 `capture_pending`)

## 3. 注入消息形态(dsh 会话内)

`createUserMessage` 的 content:
```json
[ { "type": "text", "text": "[手机拍照] <note 或缺省>" },
  { "type": "image", "attachment": { "attachmentId": "...", "mediaType": "image/jpeg", "bytes": 2330112, "width": 4000, "height": 3000, "name": "shot_....jpg" } } ]
```
`source: { "kind": "plugin", "plugin": "phone-lens" }`;手动发送 `followup`,`lens_capture` 触发 `steer`。

## 4. 错误码汇总

`AUTH_REQUIRED` `PAIR_CODE_INVALID` `PAIR_CODE_EXPIRED` `RATE_LIMITED` `TYPE_NOT_ALLOWED` `TOO_LARGE` `BAD_MAGIC` `STORE_FAILED` `NO_TARGET` `NO_CAMERA` `CAPTURE_TIMEOUT` `LOOPBACK_ONLY` `BAD_HOST` `BAD_REQUEST` `P2P_RELAY_BLOCKED`(1.3.7 起,见 §6.5) `INTERNAL`

## 5. 工作通道 /ws/work (Beta, v1.1.6 起)

独立于相机链路的会话通道(非回环 + 设备 token;多连接并存,订阅为 per-connection)。帧为 JSON 文本,上行 16MB 上限。要点先列:

- **事件 seq 是 per-session、从 0 连续递增**(宿主会话日志长度),跨会话区间重叠,客户端必须按 sessionId 命名空间隔离去重。
- **互不干扰**:host 只向「订阅该会话的连接」路由会话帧;App 端再按 sessionId 过滤兜底。
- **在线判定**:host 以 PRESENCE_FRESH_MS=25s 无心跳判设备离线(与相机链路 90s 半开驱逐、App 30s 半开判定分工不同,勿混用)。

上行主要类型:
- `hello {deviceId, token}` → `work_hello`
  - 1.2.3 起 `work_hello` 可带 `capabilities`:`{commandInputModes?, coldCommandResume?, commandIdempotency?}`。这些是**当前实际加载代码**的能力位,不能拿包版本推断(desktop profile 可能残留同版本号的旧构建)。旧 host 整字段缺席,App 必须走兼容路径。1.3.8 起新增 `sessionSearch:true`(host 服务 `session_search`;dsh 0.4.0+ 索引),1.4.0 起新增 `sessionSearchWithin:true`(`session_search` 支持 `sessionId` 会话内检索、命中带 `seq/time`),其余能力位见下文。
  - App 侧兼容:命令目录/能力位任一缺失时,只对已知无参命令(`compact`、`export`)启用本地 standalone 拆分;手输命令同样先查目录 `inputMode`,再回退内置表;未知第三方命令仍整条交给宿主,收到 `commandPlan` 才拆分。
- `session_list` / `session_subscribe {sessionId, sinceSeq?}`(缺省/0=全量快照;`sessionId:""` = 退订)。目标是 **blank 会话**(`session_create` 后从未 turn/start、dsh 尚未落盘)时,宿主跳过 `readSession` 直接回空快照(`kind:"full"`, `headSeq:0`, `done`),否则读取会挂到 60s 超时;`session_list.sessions[].blank` 同语义——App 按桌面 `sessionVisible` 规则,列表页一律隐藏 blank 行(桌面只在它是「当前选中」时可见),聊天页标题显示「新会话」
- `prompt(work_send) {sessionId, text, images[], files[], asPrompt?, clientGroupId?}`(images: base64 mediaType+data+name,≤4 张;files: base64 data+name,≤4 个,单文件 32MB —— 1.2.0 起;clientGroupId 1.2.3 起)
  - `asPrompt:true`(可选,新 App 在选中**技能**时发送):即使 `text` 以 `/` 开头也按普通 prompt 发送,不走 `commands.execute`。技能是 prompt 文本(`/name` 由 `dsh-tool-skill` 在下一回合 `agent/pre-step` 注入),不是命令;缺省/false 保持原有命令语义。
  - **文件不能内联准入**:宿主的 `PromptContentPart` file 分支只接受 `{type:'file', receiptId}`,由 `resolvePromptFileReceipts` 换成 durable `FileAttachmentRef`;直接传 ref 会被拒为 `FILE_NOT_STAGED`。所以 host 对每个文件先调自身的 `fileUploads.uploadStream({sessionId, data, name})` 拿 receipt(该接口自己按 sessionId 解析 agent,冷会话给出可读失败原因),再拼进 prompt。
  - 落进 journal 的形态:`{type:'file', attachment:{attachmentId, name, bytes}}`。**`FileAttachmentRef` 没有 mediaType**,客户端只能按扩展名推断类型。
  - `clientGroupId`(1.2.3,可选):一次「命令 + 正文」拆分发送的客户端关联 id。App 把裸命令与随后作为普通 prompt 发送的正文都带上同一个值,用于把两行乐观消息归组;宿主只把它当不透明字符串原样回显在 ack `data.clientGroupId` 里,**不参与去重/路由**(work_send 幂等键仍是 `requestId`)。
  - **冷会话命令恢复**(1.2.3):`text` 以 `/` 开头且 `asPrompt:false` 时,宿主先调 `sessionController.resolveAgent(sessionId)` 把冷会话恢复成 live agent,再 `commands.list`/`commands.execute`;不直接调 `agents.resume`,也不改变 `session_subscribe`/快照/`commands_list` 的只读语义(只浏览不激活)。恢复失败按 dsh 稳定错误码回可读 ack:`session/not-found`「会话不存在(可能已被删除)」、`session/agent-busy`/`session/writer-held`「正被其他窗口占用/写入」、`gateway/internal`「会话恢复失败: <原因>」;归档会话仍在进入命令分支前被拒。
  - **命令执行去重**(1.2.3):宿主对**已真正调用 `commands.execute`** 的尝试按 `sessionId + requestId + 规范化命令行` 做短期内存去重(成功结果保留 15 分钟、上限 128 条,满时先逐出已完成的成功项,绝不逐出 in-flight)。同一键的并发重试共享同一个 in-flight Promise(超时重发不会双执行);**已完成的成功结果**在此期间直接重放原 ack(同一 commandId),**已完成的失败结果在 settle 后立即移出缓存(ack 写出前)**——瞬时/网络类失败后用户显式重发会重新执行,不会被 15 分钟前的同一错误困住。**参数校验失败与 split 拒绝不入缓存**——App 收到 `commandPlan` 后可以用同一个 `requestId` 重发裸命令,不会被旧拒绝挡住。
  - **standalone 命令的正文拆分**(1.2.3):命令 `inputMode === 'standalone'`(见 `commands_list`)且命令名后有非空正文时,宿主**不执行**该命令,回 `ack {ok:false, reason, data:{requestId, clientGroupId?, commandPlan:{action:'split', command:'/<canonicalName>', prompt:'<trimmed 正文>'}}}`。App 应照计划先发裸命令(`/<canonicalName>`),再把 `prompt` 作为普通 prompt 发送(两者可用同一 `clientGroupId` 归组)。宿主绝不静默丢弃正文,也绝不把正文塞进不接受参数的命令执行。`parameter`/`commandText`/`commandWithPrompt`/`clientAction` 保持既有行为(整行原样交给 `commands.execute`,不猜参数语法)。
- `attachment_read {sessionId, attachment}`(1.2.0 起,必选):读一条 durable 图片的像素。`attachment` 就是 journal 里那个 `image.attachment` ref 原样回传,host 转宿主的 `sessionController.attachment`(宿主重新校验 id/格式/字节数/尺寸),ack 回 `{attachment, dataBase64}`。不要求会话存活(冷/归档会话也能读自己历史)。这是「历史图片不再变灰」的那一跳 —— dsh 桌面端用同一个方法把 ref 换成 data URL,bridge 此前从未暴露它。
- `commands_list` / `mention_query {q}` / `interaction_answer {interactionId, ...}` / `session_fork {sessionId, atSeq, title?}` / `session_archive` / `download_request` / `ping`
  - `commands_list` 的结果**恒含六个内置命令**(goal/plan/feedback/compact/permission/export):宿主把 `commands.list(agent)` 的结果与内置表合并(host 描述优先,缺的补上,按名字排序)。会话未激活时 `list(undefined)` 可能只拿到部分命令,合并是兜底;命令注册表变化时宿主广播 `commands_changed`(300ms 去抖),App 收到后丢弃命令目录缓存并重新拉取。每行可带 `inputMode`(1.2.3):`'standalone' | 'parameter' | 'commandText' | 'commandWithPrompt' | 'clientAction'`,表示命令名后正文的归属;宿主按 `definitionId`(优先)或内建名分类,第三方未知命令默认 `'parameter'`。六个内置映射:goal=`commandText`、plan=`commandWithPrompt`、feedback=`commandText`、compact=`standalone`、permission=`parameter`、export=`standalone`。语义:standalone=不带参数(正文须拆成普通 prompt);commandText=命令自己消费自由文本;commandWithPrompt=正文同时被命令作为 prompt 送入会话;parameter=参数来自固定选项/选择器(手机端不应把自由正文当参数);clientAction=动作在客户端完成。字段缺席(旧 host)= App 按自身 fallback 分类,不得假定 `standalone`。
  - `commands_list` 的 ack 另带 `skills`(用户可调用的技能目录,与桌面 `/` 菜单的第二个 source 同源):宿主调 `sessionSkillCatalog.list({sessionId})`(session 寻址、**冷会话可读**、不激活 agent),映射为 `{kind:'skill', name, description, modelInvocable, whenToUse?}`。`skills` **缺席** = 旧 host 不支持;`skills:[]` = 权威空;`skillsError` = 暂时失败(blank/未投影会话、旧 dsh 无该服务),App 不得把暂时失败缓存成权威空目录。`skills/change`、`agent-preset/selected` 也会触发 `commands_changed` 让 App 一起失效。
- `file_list {sessionId, path}` / `file_read {sessionId, path, offsetBytes?, lengthBytes?}` / `file_search {sessionId, query, path?, limit?}`(1.2.2 起;旧 host 对 `file_search` 静默丢弃,App 20s 超时后提示「host 版本不支持」):
  - `file_list` 单层列目录,文件行带 `size` 与 `mtimeMs`(1.2.2 起;旧 host 无 mtimeMs)——`mtimeMs` 供同大小改写的过期判定;
  - `file_read` 是下载链路:每次 ≤512KiB(单帧上限),ack 回 `{bytesRead, totalSize, mtimeMs, eof, dataBase64}`,App 以 `offsetBytes` 循环到 `eof`;`totalSize` 用于逐文件进度圈;
  - `file_search` 递归搜索:忽略 `.git/node_modules/dist/build/out/target/.venv/...` 等工具树、不跟符号链接、深度 ≤12、访问节点 ≤20000、结果 ≤`limit`(默认 200,上限 2000);`query` 非空时同时匹配**文件名与文件夹名**(目录行 `type:"directory"`,无 size/mtime,App 点击进入该目录);`query` 为空 = 全量文件清单(一键下载/更新的扫描),**只回文件**(目录绝不进下载队列),ack 回 `{entries:[{path,name,type,size?,mtimeMs?}], truncated, scanned}`,`path` 为相对 cwd 的正斜杠路径;
  - 三者共用 containment:resolve → 字面前缀 → realpath → 前缀复核,越界一律 `ack ok:false`。
- `work_rename_workspace {reqId, workspaceId, title}`(新,可选,旧 host 静默丢弃):改 workspace registry 行的 `title`(与桌面右键「重命名工作区」同源,走 dsh `workspaceController.rename`)——只改注册表,不动会话与磁盘。校验与 dsh 一致:trim、非空、跨工作区精确不重名;冲突回 `ack ok:false` 带可读原因,成功回 `{workspaceId, title}`。
- `work_rename_session {reqId, sessionId, title}`(1.2.7 起,可选,旧 host 静默丢弃):改会话标题(与桌面右键「重命名」同源,走 dsh `sessionController.rename`)——宿主先 `resolveAgent`(冷会话自动恢复)再写 durable `session/title`,顺带钉住标题、不再被自动命名覆盖。校验与 dsh 一致:trim、非空;**会话没有重名规则**;空标题回 `session/title-invalid` 的可读文案(`ack ok:false`);成功回 `{sessionId, title}`(dsh 实际接受的标题)。
  - `mention_query`(1.2.0 起响应可带 `degraded`;可选):文件候选优先 `fileReferences.list(agent)`;会话**未激活**(冷会话 / 刚 fork 的会话,手机订阅有意不激活会话)没有 live agent 时,宿主用会话 cwd **直读文件系统**给出同形状候选(只读、路径 containment + realpath 双重校验、目录在前、名称 zh 排序、上限 12、支持 `dir/name` 下钻),响应 `ack {data:{files, sessions, degraded:"no-agent"}}`。`degraded` 缺席 = 走的是 agent 路径;旧 App 忽略该字段。
- `pending_interactions_req {reqId, sessionId}`(需求4,host ≥ v1.2.0;可选,旧 App 不发送):显式拉取该会话当前可看的审批/提问卡。仅当本连接已订阅该会话时生效(未订阅回 `ack ok:false`「未订阅该会话」);宿主先重发 `approval_request` 帧序列(过期卡带 `answerable:false`)与一帧 `approval_state`,再回 `ack {reqId, ok:true, data:{count}}`(count = 该会话活卡 + 过期卡总数)
- `model_catalog_req {reqId, sessionId?}`(sessionId 可选):回 `ack {data:{<模型目录>, current?}}`——带 sessionId 时 data.current 合并该会话当前模型 `{provider, model, reasoningEffort?}`(modelSelection projection 的 next,含未生效的 pending 选择)
- `permission_catalog_req {reqId, sessionId}`(需求2,host ≥ v1.2.0;可选,旧 App 不发送):拉取权限卡。回 `ack {data:{options:[{value,name,description?}], current, defaultPreset?, writable}}`,current 为 preset key 或 `custom`;`writable:false`(宿主无 presets 服务或会话冷)时 App 渲染只读卡,宿主拒绝任何写入
- `work_select_permission {reqId, sessionId, permission}`(需求2,host ≥ v1.2.0;可选,旧 App 不发送):切换权限档位。`permission` 必须是 `permission_catalog_req` 返回的 options 里的精确 `value`(宿主白名单校验,禁止透传任意字符串);成功 = 通过桌面同款 `/permission <档位名>` 命令写入(命令日志留痕),回 `ack {data:{...快照, selected}}`;失败场景:未知档位、宿主命令服务不可用、`result.kind:"error"`(桌面文案截 160 字透传)、**会话冷**(未激活)——回 `ack ok:false`「会话尚未激活，请先发送一条消息后再切换权限」,宿主不做自动 resume
- `session_stats_req {reqId, sessionId}`(1.2.0,host ≥ v1.2.0;可选,旧 App 不发送):拉取会话统计卡。宿主用 `sessionController.projections({sessionId})` 读 dsh 原生会话投影(不激活会话,冷会话走投影缓存),回 `ack {data: WorkSessionStats}`——字段全部可选:`contextPressure{contextWindow, pressureTokens, projectedTokens}` / `tokenUsage{uncachedInputTokens, outputTokens, cacheReadTokens, cacheWriteTokens}` / `sessionStats{turns, steps, llmMs, toolMs, ttftMs, ttftSteps, decodeMs, decodeTokens}`。**派生口径由 App 计算且必须与桌面一致**:占比 = `(projectedTokens ?? pressureTokens) / contextWindow` 取 `min(100, round)`,命中 = `cacheRead / (uncached + cacheRead + cacheWrite)`(partial hit 不四舍五入成 100),速度 = `decodeTokens / (decodeMs/1000)`。投影缺失(旧 dsh / 未启用 token-meter / 模型未上报 usage)时字段缺席,App 逐组显示「—」,绝不假 0;旧 host 对未知类型静默丢弃,App 6s 超时静默
- `session_create {reqId, cwd?, workspaceId?, preset?}`(1.2.3 起带 `preset`;旧 host 忽略):`preset` 是 dsh Agent 预设 id(`standard`/`ptc`/`minimal`/`cordis` 或自定义 id),宿主映射到 `sessionController.create({agentPreset})`。预设只在创建时确定(dsh 首轮开始后 `agentPresets/select` 锁定),宿主对 `agent-preset/not-found|invalid` 去掉 preset 重试一次(桌面同款回退);ack 回 `{sessionId, preset?}`——**preset 仅在宿主确认生效时回显**,旧 host 不回显,App 不得把用户选择当作已生效。
- `session_preset_req {reqId, sessionId}`(1.2.3,可选):读会话当前模式,回 `ack {data:{preset}}`。宿主用 `sessionController.projections({sessionId}).values.agentPreset`(dsh 原生投影,不激活会话)。订阅会话时宿主也会主动推 `session_preset {sessionId, preset}`;两者都缺席(旧 host)时 App 的会话设置标题保持「会话设置」无后缀
- `session_search {reqId, query, expanded?, seen?, continuation?, sessionId?}`(1.2.5 起协议,1.3.8 起正式启用;1.4.0 起支持 `sessionId` 会话内检索;host 需 dsh 0.4.0+):`sessionId` 缺席 = 按对话内容搜索跨会话命中。宿主优先调 `sessionController.searchStream(request, signal)`(dsh 0.4.0 内置 `ctx.sessionSearch` SQLite FTS 索引,覆盖 title/prompt/response/thinking/tool-call;只读、不激活冷会话、默认排除归档;旧 dsh 0.3.x 回退 `search(request, signal)`)。`expanded:true` 取大窗口(上限 100),`seen:[sessionId]` 跳过已下发会话,`continuation:true` 标记同 query 翻页/重试。回 `session_search_result {reqId, query, items:[{sessionId, title?, cwd?, snippet, field?, highlights?:[{start,end}]}], hasMore, available?, complete?, indexState?, unavailable?, error?}`:`field` 为 `title/prompt/response/thinking/tool-call/tool-result`;`highlights` 是 `snippet` 内的 UTF-16 半开区间(旧 host 无 field/highlights,App 按 query 回退子串高亮);`available:false`(未挂索引)由 host 归为 `unavailable:true`;`complete:false` 表示索引仍在构建(结果可能不完整,`indexState: indexing/settled/failed`);空 query 走 `work_ack ok:false`。同一设备的新搜索会中止在途搜索,10s 超时回 `error:"搜索超时"`
  - **会话内检索(1.4.0)**:带 `sessionId` 时宿主调 dsh 0.4.0 `ctx.sessionSearch.searchSession({sessionId, query, fields, limit}, {signal})`,只搜正文类字段(`prompt/response/thinking/tool-call/tool-result`,不含 title);命中带真实事件 `seq` 与 `time`,按 `(seq 升序, 字段序 prompt→thinking→response→tool-call→tool-result)` 排序下发,并回 `sessionId` 与 `within:true`、`available/complete/hasMore`。App 用 `seq+field` 精确跳到对应轮次并驱动搜索导航条(上一处/下一处/退出);旧 host 无 `sessionSearchWithin` 能力位、或返回 `unavailable`/`error` 时,App 降级为扫描本地已加载事件

下行主要类型:
- `session_snapshot`(含 sessionId;事件 seq>sinceSeq)/ `session_event` / `stream_frame` / `tool` 行 + `changes_summary`
- `approval_request` / `approval_resolved`(先答先生效,后答撤卡;resolved 按 sessionId 定向)/ `question` / `approval_state {pending[], interactionIds[]}`(对账清理用)
- `interaction_alert {sessionId, id, kind, toolName?, questionCount?, createdAt, expiresAt}` / `interaction_alert_resolved {sessionId, id, outcome?}`(1.3.8,全局广播给**未订阅该会话**的在线连接,轻量摘要不含问题正文;用于系统提醒。订阅者仍收完整 `approval_request` / `approval_resolved`)
- `session_list` 刷新 / `session_archived` / `session_unarchived {sessionId}` / `session_renamed`
- `work_devices {devices:[{deviceId, name|deviceName, sessionId|null, cwd|null, online, lastSeenAt}]}`(设备在线列表,subscribe/退订/连接建立/断开/周期广播)
- `model_changed` / `permission_changed {sessionId, permission}`(需求2,host ≥ v1.2.0;本会话档位变更时推给订阅者,手机发起/桌面切换/宿主写入三种来源共用)/ `ack {reqId, ok, data}`(statusFrame 通道)/ `commands_list` 结果 / `mention_query` 结果 / `pong`
- `session_preset {sessionId, preset}`(1.2.3):订阅会话时推送一次当前 Agent 预设;旧 App 的 `default: break` 自然忽略
- `session_tail_done {sessionId, turn?, endSeq?}`(1.2.3):宿主 tap 到 durable `turn/end` 时推给订阅者——stream `end` 的尾部刷新早于 turn/end 落盘,这是第二次(晚到的)刷新触发,保证最终答案不会一直折在「执行中…」里。**不是可折叠事件**:App 不得把 endSeq 写进 seen-seq 集合,真正的记录仍由 history_page/快照写入

权限卡协议真相(需求2):
- **没有四档枚举**。底层是 SandboxMode(read-only/workspace-write/danger-full-access)+ ApprovalPolicy(ask/never)两个旋钮;四档来自 `@deepseek-ai/dsh-permission-presets` 预设表(三档配置预设 + 实验插件动态挂载的 `auto`),档位清单以 `permission_catalog_req` 的 options 为准,App 不得内置枚举
- 写路径唯一:`/permission <档位名>` 命令(桌面同款,接受命令即留痕);宿主收 `work_select_permission` 后不调 presets 服务的 set(),而是把白名单校验后的档位名拼进 slash 命令经 CommandRuntime 执行(30s 超时)
- `permission_changed` 为尽力广播:宿主 tap 会话事件(permission/preset、sandbox/mode、approval/policy)后 120ms 去抖重读快照;漏推时 App 的 `permission_catalog_req` 拉取是兜底路径

审批/提问卡的后进入可见性(需求4,host ≥ v1.2.0;1.3.8 起超时不再锁死作答权):
- **活卡**(`answerable` 缺省或 true):电脑端 waterfall 发出即镜像进宿主 pending 表,5 分钟内可答;手机此时才订阅/重连,subscribe 尾部会按「快照 → 原帧重发 → approval_state → 立即 poll」顺序补发,不再等 5 秒轮询空窗
- **超时宽限期**(1.3.8):5 分钟到达时只把卡标记 `timedOut:true`(App 显示「已超过 5 分钟，仍可在手机上处理」+ 提交前二次确认),不收回作答权;只要桌面腿还没 settle,手机仍可作答,最长到「5 分钟 + 30 分钟」的最终截止。提问卡在宽限期提供「跳过提问，让模型继续」(发 `question_answer`,每个问题 `selected: []` 且无 custom = dsh `skipped` 语义)
- **过期卡**(`approval_request.answerable:false`):最终截止后、桌面尚未裁决的卡,保留 30 分钟;期间订阅/重连/`pending_interactions_req` 都会原样重发该帧(加 `answerable:false`),内容可看,宿主拒绝作答(`approval_answer`/`question_answer` 回「该请求已结束（可能在电脑端已处理）」);App 必须渲染为只读;桌面裁决(或宿主重启)后该卡不再重发
- **`approval_state.pending[]` 富化**:`{id, kind?, toolName?, callId?, reason?, displayReason?, questionCount?, answerable?, timedOut?, expiresAt?}`(除 id 外全部可选,旧 App 忽略多余字段)——活卡 `answerable:true` + `expiresAt`(创建+5 分钟);宽限期卡 `answerable:true` + `timedOut:true` + `expiresAt`(超时点+30 分钟);过期卡 `answerable:false` + `expiresAt`(最终截止后 30 分钟保留期);两表皆空时回退 state().pendingInput 的 kind 镜像行(answerable 缺省);`interactionIds[]` 含仍在可答表(含宽限期)的卡 id(对账清理语义不变)
- **C1 取消语义**(1.3.8):turn 被取消导致桌面腿 rejection 时,`approval` 仍归一为 `unavailable`(fail-closed 词表);`question` 的 rejection 原样透传给 dsh(得到 `ASK_ABORTED`,不再把 `"unavailable"` 当答案喂给 `answers.map` 抛 TypeError)

会话快照缓存对账元数据(需求6,host ≥ v1.2.0;全部可选字段,旧 App 忽略):
- **`session_snapshot_begin {sessionId, reqId?}`**(新下行帧):订阅 ack 之后、快照读取(readSession 可能数秒)之前**立即**下发,App 据此把加载文案切到「电脑端正在读取会话」;`reqId` 回显订阅请求的 reqId;每次订阅恰一帧,后接一帧或多帧 `session_snapshot`
- **`session_snapshot` 新增可选字段**:
  - `kind`:`"full"`(无 sinceSeq 或 reset 重放)/`"delta"`(增量)
  - `headSeq`:host 侧该会话**未过滤**最后 seq(= 全量路径的 `lastSeq`)。App 对账必须用 `>=` 而非等号:下发事件经 filterEvents(上下文注入类)过滤,host 末位可能是被过滤事件,缓存 head 与 headSeq 未必相等
  - `sinceRequested`:回显订阅请求的 sinceSeq(全量时省略)
  - `anchor {seq,type,time}`:host 日志中 seq==sinceSeq 的事件(delta 接缝校验锚点,App 核对缓存尾)
  - `reset:true`:App 必须清空该会话缓存后逐条重放本帧 `events`(anchor 事件已不在日志中,或 App 缓存 head 超过 host headSeq)
  - `chunkIndex`/`chunkTotal`:>8MB 切帧计数,**1-based**(chunkIndex ∈ [1,chunkTotal]);事件边界切分语义不变
  - `done`:最后一帧 `true`(App 停止「读取中」状态);readHistory 降级路径 `hasMore:true` 时不置 done(后续还有页)
  - `eventTotal`/`bytesTotal`:本次基线(seq>sinceSeq 过滤后)总事件数与近似 JSON 长度(降级路径仅当前窗口)
  - `reqId`:回显订阅请求的 reqId
- **kind 判定(host 侧,首个命中生效)**:无 sinceSeq → `full`;`sinceSeq > headSeq` → `reset:true` 重放全量(App 缓存比 host 新,日志被截断/重建);`sinceSeq == headSeq` → `delta` 且 events 空(App 已在 head,仅对账);`sinceSeq < headSeq` → `delta`+anchor,找不到 seq==sinceSeq 的事件 → `reset:true` 转全量
- `lastSeq` 字段语义不变(全量路径 = 未过滤 head),旧 App 兼容
- **`session_list` 新增可选字段 `archivedSessionIds: string[]`**:host 工作区域状态中当前归档的会话 id 集合(`sessions` 数组本身已不含这些会话);字段缺省 = 归档集探测失败或旧 host,App 按无归档信息处理

完整字段定义以 `packages/phone-lens/src/types.ts` 与 `packages/phone-lens/src/work/bridge.ts` 为准;本节为概要,逐字段文档随迭代补全。

## 6. 远程接入面(1.3.7 起)

为「手机不在同一局域网」场景提供的独立监听面,**默认完全关闭**:`remote.enabled` 不为 `true` 时不创建第二个监听端口、不生成远程配对码,现有 8791 逻辑一行不变。

配置(`config.remote`,默认值见 `cordis.patch.yml`):

| 字段 | 默认 | 含义 |
|---|---|---|
| `enabled` | `false` | 总开关;关闭时不起远程监听面、不生成远程配对二维码 |
| `host` | `"127.0.0.1"` | 远程面本机监听地址;默认只绑本机,给隧道/反向代理转发用;IPv6 公网直连可设 `"::"`(双栈监听) |
| `port` | `8792` | 远程面本机监听端口(独立于主端口 8791) |
| `publicHost` | `""` | 公网域名;留空 = 有全局 IPv6 时自动生成 IPv6 直连码,否则不生成远程配对码 |
| `publicPort` | `0` | 公网端口;`0` = 按 `scheme` 取默认端口(https 443 / http 80) |
| `scheme` | `"https"` | 公网协议,只接受 `"https"` / `"http"` |
| `hostAllowlist` | `[]` | 额外允许的 Host 域名(公网域名白名单之外的备用域名;比较时忽略大小写与端口) |
| `trustProxy` | `false` | `true` 时 `POST /pair` 的限流 key 取 `CF-Connecting-IP` / `X-Forwarded-For` 首段(仅在可信隧道/反代后开启) |

隔离语义:

- 远程面是**独立监听端口**(默认 `127.0.0.1:8792`),与主面(默认 `0.0.0.0:8791`)共用同一套路由与心跳,但请求一律标记 `remote=true`。
- **远程面永不享有 loopback 特权**:即使隧道从 127.0.0.1 转发也不按回环处理。所有仅回环路由(`/`、`/view.html`、`/qr.json`、`/qr.png`、`/app-qr.json`、`/update-check`、`/devices/remove`、`/capture`、`/pending/*`、`/ws/view`)在远程面一律 401/403,**不会暴露 `/qr.json` 等本机路由**。
- 域名 Host 白名单:远程面在主面规则(IP/localhost)之外只额外接受 `publicHost` 与 `hostAllowlist` 里的域名(去端口、忽略大小写);未列出的 Host 回 403 `BAD_HOST`。主面(LAN 8791)仍按原规则拒绝域名 Host。
- 远程面可用路由:认证门之后与 LAN 面一致——`/status`、`/app-settings`、`/fs/dirs`、`/upload`、`/upload-video`、`/ws/camera`、`/ws/work`;`POST /pair` 同样可用(远程配对入口);`/info` 仍只在回环时返回 `version`。`/ws/work` 在远程面**必须**有合法设备 token(无回环免 token 调试链接)。
- 远程面监听失败(端口占用、绑定地址非法等)**不影响主服务启动**:只记 warn 日志并放弃远程面(`LensServerHandle.remotePort = null`)。

### 6.1 配对二维码 v2(1.3.7 起)

仅当 `remote.enabled` 为 `true` 时生成,统一格式:

`lensmate://pair?v=2&scheme=<scheme>&host=<URL-encoded host>&port=<port>&code=<8位码>`

- **显式 `publicHost`**(trim、去首尾 `[]` 后非空):
  - `scheme` = `remote.scheme`;`host` = URL-encoded 的 `publicHost`(IPv6 不带方括号)。
  - `publicHost` 是 IP 字面量(IPv4/IPv6,`isIP(host) !== 0`)→ `port` 优先 `publicPort`,为 0 时用 `remote.port`。
  - `publicHost` 是域名 → `port` 优先 `publicPort`,为 0 时 `https → 443` / `http → 80`。
- **`publicHost` 为空 + 本机有全局 IPv6**(Global Unicast `2000::/3`,排除 link-local `fe80::/10`、ULA `fc00::/7`、回环、`::ffff:` 映射):
  - 自动取第一个全局 IPv6 作为 `host`(不带方括号,payload 内 URL-encoded;如 `scheme=http&host=2408%3A8207%3A%3A1`),`scheme` **强制 `"http"`**(IP 字面量无证书,避免生成打不开的 https 码),`port` = `publicPort > 0 ? publicPort : remote.port`。
  - 没有全局 IPv6 → `remotePayload = null`。
- `remote.enabled` 为 `false` → 恒为 `null`。
- 旧版本 App 不识别 `v=2` 时需提示升级。
- 终端启动时除原有 LAN 二维码外,额外打印远程二维码 ASCII 与含 `scheme://host:port` 的提示行;v1 的 `pairingPayload` / QR 输出逐字节不变。
  - `remote.enabled && !remote.publicHost` 且生成了自动 IPv6 码时,额外打印一行:
    `[phone-lens] 远程直连(IPv6, 未加密 http): http://[<v6>]:<port> —— 仅建议实验/可信网络；公网长期使用请配域名+TLS 反代并填写 remote.publicHost；若手机连不上，请在光猫/路由器和 Windows 防火墙放行 <port> 入站`
  - `remote.enabled && !remote.publicHost` 且未生成时,打印 `[phone-lens] 未找到全局 IPv6 地址，跳过远程直连码`。
  - `remote.enabled && remote.host === "127.0.0.1" && !remote.publicHost` 且本机有全局 IPv6 时,额外提示把 `remote.host` 设为 `"::"`(不会自动改绑定)。
- **IPv6 公网直连示例**:`remote: { enabled: true, host: '::', port: 8792, publicHost: '', publicPort: 0, scheme: 'http' }`(自动 IPv6 场景 `scheme` 被忽略,始终 `http`)。`host: '::'` 为双栈监听;需在光猫/路由器与 Windows 防火墙放行 `port` 入站。公网长期使用建议域名 + TLS 反向代理并填写 `publicHost`。

### 6.2 `/qr.json` 新增字段(1.3.7 起)

`GET /qr.json`(仍仅回环可达)在原有字段之外追加:

- `remotePayload: string | null` —— 远程 v2 配对 payload(显式 `publicHost` 或自动 IPv6 直连);未启用远程面或无法生成时为 `null`。
- `remotePngDataUrl: string | null` —— 远程 v2 二维码 PNG data URL(错误纠正级别 M / margin 2 / width 320);同上为 `null`。
- `virtualPayload: string | null` —— 虚拟网 v2 配对 payload(见 §6.4);无虚拟网地址时为 `null`。
- `virtualPngDataUrl: string | null` —— 虚拟网 v2 二维码 PNG data URL(同样 M / margin 2 / width 320);同上为 `null`。
- `virtualHost: string | null` —— 虚拟网配对码所选主机(自动识别的虚拟网卡 IPv4 或 `pairing.extraHosts` 首项);无则为 `null`。

原有 `code` / `expiresAt` / `payload`(v1)/ `urls` / `pngDataUrl` 字段与取值保持不变。

### 6.3 配置项 `limits.maxVideoUploadBytes`(1.3.7 起)

视频上传(`POST /upload-video`)的独立大小上限,默认 `104857600`(100MB),与图片上限 `limits.maxUploadBytes` 互不影响;随 `POST /pair` 的 `serverInfo.limits` 下发给手机端。协议细节见 §1 `POST /upload-video`。

### 6.4 虚拟网配对码(1.3.7 起)

用于手机与电脑通过虚拟网(如 EasyTier)组网的配对场景:

- 虚拟网地址选取(`pickVirtualAddresses`):遍历网卡,接口名匹配 `/easy|tier|tun|tap|utun|wg|wireguard|^et_\d+$/i` 的非内部 IPv4(按网卡枚举顺序),再追加 `pairing.extraHosts`(默认 `[]`,解析时 trim 去空),去重保序。`^et_\d+$` 覆盖 Windows 上 EasyTier 的 wintun 网卡名(`et_1` 等,Node 的 `os.networkInterfaces()` 只暴露友好名);Linux `tun0`、macOS `utun*` 已被原规则覆盖。
- 生成条件:选取结果非空时取首个地址 `virtualHost`,生成 v2 配对 payload:
  `lensmate://pair?v=2&scheme=http&host=<URL-encoded host>&port=<config.server.port>&code=<8位码>&lan=1`
  (固定 `scheme=http`,端口用主服务端口;`lan=1` 标记虚拟网语义,见下);同时生成 PNG data URL / 终端 ASCII QR。无虚拟网地址时 `virtualPayload` / `virtualPngDataUrl` / `virtualAscii` / `virtualHost` 均为 `null`。
- `/qr.json` 追加 `virtualPayload` / `virtualPngDataUrl` / `virtualHost`(§6.2);`/view.html` 面板、dsh 悬浮窗面板与终端 ASCII QR 都会展示虚拟网配对码(字段非空时)。
- 启动时若生成了虚拟网配对码,终端额外输出 ASCII QR 与 `[phone-lens] 虚拟网地址: http://<virtualHost>:<port>` 提示。
- Web 面板(`/view.html`)与 dsh 悬浮窗只占一块二维码位:多个可用码(局域网 / 虚拟网 / 远程)时在顶部显示紧凑切换按钮(局域网 / 虚拟网 / 远程),点选切换同一块二维码与下方地址说明;只有一个码时不显示切换条。
- 手机需接入同一虚拟网;1.3.7 起 App 扫虚拟网码(`lan=1`)按**局域网语义**处理:不要求开启「远程连接(实验)」开关,记录存 `transport=lan`(与普通局域网记录共用设备身份、**允许取景推流预览**,不占远程禁推流策略)。旧版 host 的虚拟网码没有 `lan=1`,旧 App 按 v2 远程码处理(需开关、禁推流)。
- `GET /status` 追加 `viaVirtual: boolean`(1.3.7):请求本端地址(`req.socket.localAddress`)落在虚拟网卡 IPv4(同 `pickVirtualAddresses()`,支持 `::ffff:`/方括号/`%zone` 归一化)时为 `true`。App 据此给手动输入/历史遗留的虚拟网记录回填标志(`virtual=true`),在「连接与配对」页以地球图标 +「· 远程(虚拟网)」标注(取景页顶栏同标);扫虚拟网配对码(`lan=1`)时直接置位。
- `pairing.extraHosts: string[]` 默认 `[]`,支持域名或 IP(仍可用于补抓未被自动识别的虚拟网卡地址)。

### 6.5 仅 P2P 直连守卫(1.3.7 起)

用于在 EasyTier 等虚拟网中拒绝经中转(relay)转发的连接,仅对**主动声明**的客户端生效;未带标记的旧客户端行为逐字节不变。

配置(`config.p2pGuard`,默认值见 `cordis.patch.yml`):

| 字段 | 默认 | 含义 |
|---|---|---|
| `enabled` | `true` | 总开关;关闭时一律放行(`evaluate` 恒为 `allow`) |
| `cliPath` | `"easytier-cli"` | EasyTier CLI 可执行文件;Windows 下 ENOENT 时自动重试 `cliPath + ".exe"` 一次 |
| `rpcPortal` | `"127.0.0.1:15888"` | 传给 `easytier-cli -p <rpcPortal>` |
| `intervalMs` | `3000` | 成功时轮询间隔(下限 500ms);失败时内部退避 15000ms |

判定依据:`easytier-cli -p <rpcPortal> -o json peer` 的输出(单实例为 JSON 数组 `[{ipv4,cost,...}]`,多实例为 `[{instance_id,instance_name,result:[...]}]`;非 JSON 时尽力按表头含 `ipv4` 与 `cost` 的文本表解析)。每个 peer 的 `cost`:`"p2p"` 或 `"Local"` = 直连,其它(`relay(N)` / `ring` / 未知)= 中转。

- 客户端声明方式:HTTP 请求头 `X-LM-P2P-Only: 1`;WebSocket `/ws/camera`、`/ws/work` 的 query 参数 `p2pOnly=1`。
- HTTP:来源 IP 经归一化(trim、去 `[]`、`::ffff:` 前缀、`%zone`)后命中 peer 表且 `cost` 非 p2p/Local → `503` `{ "error": { "code": "P2P_RELAY_BLOCKED", "message": "当前连接经中继转发（非 P2P 直连），已按设置断开" } }`。
- WebSocket:命中中转时仍完成 upgrade,但服务端不 attach,立即 `close(4009, "relay-blocked")`;已建立的 `p2pOnly=1` 连接在后续刷新发现变为中转时同样以 `4009 relay-blocked` 关闭。`/ws/view` 保持仅回环不变。
- 不在 peer 表里的来源(普通局域网/回环/反代)视为 `allow`;`p2pGuard` 尚未成功获取 peer 表(或快照超过 30s 未刷新)时判定为 `unknown`,不拦截。刷新失败时,30s 内的上一次成功快照继续生效,超过后标记 `available=false` 并保留 `error`。
- `GET /status` 响应追加 `p2pGuard: { enabled, available, checkedAt, relayIps, error? }`。
- 启动时守卫立即刷新一次(有界),之后按 `intervalMs` / 失败退避 15000ms 轮询;CLI 缺失或解析失败只告警,不影响主服务启动与旧客户端。
