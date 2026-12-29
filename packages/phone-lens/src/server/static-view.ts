/**
 * The standalone fallback viewfinder page, served at /view.html (loopback only).
 * Same protocol as the future Web UI overlay: WS /ws/view frames + capture control.
 * Picture-in-Picture turns it into a true always-on-top mini window.
 */
export const VIEW_HTML = `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>PhoneLens 直连取景</title>
<style>
  :root { color-scheme: dark; }
  * { box-sizing: border-box; }
  body { margin: 0; font: 13px/1.5 system-ui, "Segoe UI", "Microsoft YaHei", sans-serif;
         background: #101418; color: #dfe7ee; display: flex; flex-direction: column; height: 100vh; }
  header { display: flex; align-items: center; gap: 8px; padding: 8px 12px; background: #171d24; border-bottom: 1px solid #232c36; }
  header h1 { font-size: 13px; margin: 0; font-weight: 600; }
  #dot { width: 9px; height: 9px; border-radius: 50%; background: #e5484d; transition: background .2s; }
  #dot.on { background: #46a758; }
  #fps { margin-left: auto; color: #7d8da0; font-variant-numeric: tabular-nums; }
  main { flex: 1; display: flex; min-height: 0; }
  #stage { flex: 1; display: flex; align-items: center; justify-content: center; background: #0b0e11; position: relative; min-width: 0; }
  canvas { max-width: 100%; max-height: 100%; object-fit: contain; background: #000; }
  #hint { position: absolute; color: #7d8da0; }
  aside { width: 240px; border-left: 1px solid #232c36; padding: 12px; overflow: auto; }
  aside h2 { font-size: 12px; margin: 0 0 8px; color: #9fb0c3; text-transform: uppercase; letter-spacing: .08em; }
  #qrimg { width: 100%; image-rendering: pixelated; background: #fff; padding: 8px; border-radius: 8px; }
  .qr-tabs { display: flex; gap: 4px; margin: 0 0 8px; }
  .qr-tab { flex: 1; padding: 5px 4px; font-size: 12px; border-radius: 8px; background: #1f2937; border: 1px solid #2f3b48; color: #9fb0c3; cursor: pointer; }
  .qr-tab.active { background: #2a5d8f; border-color: #3b7cb5; color: #fff; font-weight: 600; }
  .row { display: flex; gap: 6px; align-items: center; margin: 6px 0; }
  .row code { background: #1d242d; padding: 2px 8px; border-radius: 6px; letter-spacing: .12em; font-size: 15px; }
  .row a { color: #3b7cb5; text-decoration: none; }
  .row a:hover { text-decoration: underline; }
  button { background: #1f2937; border: 1px solid #2f3b48; color: #dfe7ee; padding: 6px 10px; border-radius: 8px; cursor: pointer; font-size: 12px; }
  button:hover { background: #28323e; }
  button:disabled { opacity: .45; cursor: default; }
  #shoot { padding: 10px; font-size: 14px; background: #2a5d8f; border-color: #3b7cb5; }
  #pip { display: none; }
  #log { margin-top: 10px; font-size: 12px; color: #8fa1b5; max-height: 160px; overflow: auto; }
  #log div { padding: 2px 0; border-bottom: 1px dashed #202832; }
  #log .ok { color: #58b368; } #log .err { color: #e5696e; }
</style>
</head>
<body>
<header>
  <div id="dot"></div><h1>PhoneLens 直连取景</h1>
  <span id="dev"></span>
  <span id="fps"></span><span id="age"></span>
</header>
<main>
  <div id="stage"><canvas width="854" height="480"></canvas><div id="hint">等待手机连接…</div></div>
  <aside>
    <h2>配对</h2>
    <div id="qrtabs" class="qr-tabs" style="display:none">
      <button id="qr-tab-lan" class="qr-tab active">局域网</button>
      <button id="qr-tab-vpn" class="qr-tab">虚拟网</button>
      <button id="qr-tab-remote" class="qr-tab">远程</button>
    </div>
    <img id="qrimg" alt="配对二维码">
    <div class="row"><code id="paircode"></code><button id="refresh">刷新</button></div>
    <div class="row" id="urls"></div>
    <div class="row"><span id="qhint" style="color:#7d8da0;font-size:11px"></span></div>
    <div class="row"><a href="https://github.com/yxqfg/phone-lens/releases/latest/download/app-release.apk" target="_blank" rel="noopener">📱 手机还没装 App？点此下载（Android APK）</a></div>
    <h2 style="margin-top:14px">快门</h2>
    <div class="row">
      <button id="shoot" disabled>◉ 拍照</button>
      <button id="pip">置顶小窗</button>
    </div>
    <div id="log"></div>
  </aside>
</main>
<video id="pipvid" muted playsinline style="display:none"></video>
<script>
'use strict';
const $ = (id) => document.getElementById(id);
const canvas = $('stage').querySelector('canvas');
const ctx2d = canvas.getContext('2d');
const logEl = $('log');
let lastFrameAt = 0, frames = 0, fpsTimer = 0, pendingShot = null;
let streamRotation = 0;
// The newest transient-error log entry (capture declined / no camera / timeout).
// These describe a MOMENTARY condition — the moment the world recovers (stream
// back on, phone back online, photo actually landing) the stale complaint must
// go, instead of sitting in the log forever like a permanent failure.
let lastTransientErr = null;
function clearTransientErr() {
  if (lastTransientErr && lastTransientErr.isConnected) lastTransientErr.remove();
  lastTransientErr = null;
}
const TRANSIENT_ERR_CODES = new Set(['CAPTURE_DECLINED', 'NO_CAMERA', 'CAPTURE_TIMEOUT']);

function log(msg, cls) {
  const d = document.createElement('div');
  if (cls) d.className = cls;
  d.textContent = new Date().toLocaleTimeString() + ' ' + msg;
  logEl.prepend(d);
  while (logEl.childElementCount > 50) logEl.lastChild.remove();
}

// QR lifecycle mirrors the main client (client.js refreshQr + its effect):
// fetch on open, refresh right after the one-time code expires (+800ms grace),
// and a 30s drift/sleep safety net. These timers only ever READ /qr.json —
// no write endpoint is ever called automatically (AGENTS.md #22).
let qrExpireTimer = null;
let qrData = null;
let qrTab = 'lan';
const QR_TABS = ['lan', 'vpn', 'remote'];
function qrTabAvailable(j, t) {
  if (!j) return false;
  if (t === 'lan') return !!j.pngDataUrl;
  if (t === 'vpn') return !!j.virtualPngDataUrl;
  if (t === 'remote') return !!j.remotePngDataUrl;
  return false;
}
// 1.3.7: 只占一块二维码位；多个码（局域网/虚拟网/远程）用顶部切换条切换，
// 切换条只在可用码 >1 时显示、高度紧凑（不挤占取景/侧栏空间）。
function renderQr() {
  const j = qrData;
  if (!j) return;
  const avail = QR_TABS.filter((t) => qrTabAvailable(j, t));
  if (!avail.includes(qrTab)) qrTab = avail[0] || 'lan';
  $('qrtabs').style.display = avail.length > 1 ? 'flex' : 'none';
  for (const t of QR_TABS) {
    const b = $('qr-tab-' + t);
    if (!b) continue;
    b.style.display = avail.includes(t) ? '' : 'none';
    b.className = 'qr-tab' + (qrTab === t ? ' active' : '');
  }
  $('paircode').textContent = j.code || '';
  let src = '', hint = '', urls = [];
  if (qrTab === 'vpn') {
    src = j.virtualPngDataUrl || '';
    let vhost = j.virtualHost || '';
    if (!vhost && j.virtualPayload) {
      try { vhost = new URLSearchParams(String(j.virtualPayload).split('?')[1] || '').get('host') || ''; } catch (e) {}
    }
    hint = '虚拟网地址: ' + (vhost || '见二维码') + '（手机接入同一虚拟网(EasyTier 等)后扫码即可，按局域网处理）';
    if (vhost) urls = ['http://' + vhost + ':' + (location.port || '8791')];
  } else if (qrTab === 'remote') {
    src = j.remotePngDataUrl || '';
    let rurl = '';
    if (j.remotePayload) {
      try {
        const p = new URLSearchParams(String(j.remotePayload).split('?')[1] || '');
        const rhost = p.get('host') || '';
        const rscheme = p.get('scheme') || 'https';
        const rport = p.get('port') || '';
        if (rhost) rurl = rscheme + '://' + (rhost.indexOf(':') >= 0 ? '[' + rhost + ']' : rhost) + ':' + rport;
      } catch (e) {}
    }
    hint = '远程地址: ' + (rurl || '见二维码') + '（需在 App 开启「远程连接(实验)」后扫码）';
  } else {
    src = j.pngDataUrl || '';
    urls = j.urls || [];
  }
  $('qrimg').src = src;
  $('qhint').textContent = hint;
  $('qhint').parentElement.style.display = hint ? 'flex' : 'none';
  // R8-04: build the link rows via textContent — the innerHTML join let a
  // crafted url string inject markup into this page
  const urlsBox = $('urls');
  urlsBox.textContent = '';
  for (const u of urls) {
    const s = document.createElement('span');
    s.style.color = '#7d8da0';
    s.textContent = String(u);
    urlsBox.appendChild(s);
    urlsBox.appendChild(document.createElement('br'));
  }
}
for (const t of QR_TABS) {
  const b = $('qr-tab-' + t);
  if (b) b.addEventListener('click', () => { qrTab = t; renderQr(); });
}
async function refreshQr() {
  try {
    const r = await fetch('/qr.json');
    const j = await r.json();
    qrData = j;
    renderQr();
    // R8-03: rotate before the code dies — one-time codes burn after their
    // TTL, so a page left open used to show a dead QR forever
    if (typeof j.expiresAt === 'number' && j.expiresAt > 0) {
      if (qrExpireTimer) clearTimeout(qrExpireTimer);
      qrExpireTimer = setTimeout(() => { void refreshQr(); }, Math.max(j.expiresAt - Date.now(), 0) + 800);
    }
  } catch (e) { log('二维码加载失败: ' + e.message, 'err'); }
}
// drift/sleep safety net (same 30s cadence as the main client's effect)
setInterval(() => { void refreshQr(); }, 30_000);
$('refresh').onclick = () => { wsSend({ type: 'refresh_pairing' }); setTimeout(refreshQr, 150); };

function drawFrame(buf) {
  const blob = new Blob([buf], { type: 'image/jpeg' });
  const url = URL.createObjectURL(blob);
  const img = new Image();
  img.onload = () => {
    const r = ((streamRotation % 360) + 360) % 360;
    const swap = r === 90 || r === 270;
    const w = swap ? img.height : img.width;
    const h = swap ? img.width : img.height;
    if (canvas.width !== w || canvas.height !== h) { canvas.width = w; canvas.height = h; }
    ctx2d.save();
    ctx2d.translate(w / 2, h / 2);
    ctx2d.rotate(r * Math.PI / 180);
    ctx2d.drawImage(img, -img.width / 2, -img.height / 2);
    ctx2d.restore();
    URL.revokeObjectURL(url);
    $('hint').style.display = 'none';
    frames++;
    const now = performance.now();
    if (now - fpsTimer >= 1000) { $('fps').textContent = (frames * 1000 / (now - fpsTimer)).toFixed(1) + ' fps'; frames = 0; fpsTimer = now; }
    lastFrameAt = now;
  };
  // truncated/corrupt JPEG: onload never fires and the blob URL leaks —
  // revoke on error too (same fix the main client already has)
  img.onerror = () => URL.revokeObjectURL(url);
  img.src = url;
}

let ws = null;
function connect() {
  const proto = location.protocol === 'https:' ? 'wss' : 'ws';
  ws = new WebSocket(proto + '://' + location.host + '/ws/view');
  ws.binaryType = 'arraybuffer';
  ws.onopen = () => { log('已连接'); refreshQr(); };
  ws.onclose = () => { $('dot').className = ''; setTimeout(connect, 1500); };
  ws.onerror = () => {};
  ws.onmessage = (ev) => {
    if (ev.data instanceof ArrayBuffer) { drawFrame(ev.data); return; }
    // R8-04: a malformed text frame must not kill this handler with an
    // uncaught throw (same guard as the main client's onmessage)
    let m;
    try {
      m = JSON.parse(ev.data);
    } catch { return; }
    switch (m.type) {
      case 'meta':
        $('dot').className = m.camera.connected ? 'on' : '';
        $('dev').textContent = m.camera.name || (m.camera.connected ? '已连接' : '未连接');
        $('shoot').disabled = !m.camera.connected;
        if (m.camera.rotation !== undefined) streamRotation = m.camera.rotation;
        $('hint').style.display = m.camera.connected ? 'none' : '';
        if (m.camera.connected) clearTransientErr();
        break;
      case 'frame_meta':
        if (m.rotation !== undefined) streamRotation = m.rotation;
        break;
      case 'paired':
        // pairing consumed the one-time code: rotate the QR now, don't wait
        // for the uplink (this page keys off nothing else to trigger it)
        log('设备已配对' + (m.name ? ': ' + m.name : '') + ',二维码已更换', 'ok');
        void refreshQr();
        break;
      case 'network_changed':
        // 需求3: the host's LAN address changed — a read-only re-fetch, NOT a
        // pairing-code rotation (the code stays valid; only its host moves)
        log('网络地址已变化,正在更新二维码…');
        void refreshQr();
        break;
      case 'capture_pending':
        pendingShot = m.captureId;
        log('快门已触发' + (m.note ? '(' + m.note + ')' : '') + '…');
        break;
      // modern-protocol branches (this page previously only knew the retired
      // messages, so photos succeeded silently and preview-off was invisible)
      case 'pending_image':
        if (pendingShot) { pendingShot = null; log('照片已入库,已放入输入框' + (m.name ? ': ' + m.name : ''), 'ok'); }
        else log('照片已入库,已放入输入框' + (m.name ? ': ' + m.name : ''), 'ok');
        clearTransientErr();
        break;
      case 'upload_saved':
        if (pendingShot) pendingShot = null;
        log('已保存至 ' + (m.dir || '指定文件夹') + (m.name ? ' · ' + m.name : ''), 'ok');
        clearTransientErr();
        break;
      case 'preview_state':
        if (!m.on && m.reason === 'offline') { $('dev').textContent = '连接已断开'; $('hint').textContent = '等待手机连接…'; $('hint').style.display = ''; }
        else if (!m.on) { $('dev').textContent = '预览已关闭'; $('hint').textContent = '手机端已停止预览'; $('hint').style.display = ''; }
        else if (m.on) clearTransientErr();
        break;
      case 'devices': {
        const active = (m.devices || []).find((d) => d.active);
        $('dot').className = active ? 'on' : '';
        $('dev').textContent = active ? (active.name || '已连接') : '未连接';
        $('shoot').disabled = !active;
        $('hint').style.display = active ? 'none' : '';
        $('hint').textContent = '等待手机连接…';
        if (active) clearTransientErr();
        break;
      }
      case 'error': {
        // hub broadcasts carry a human-readable Chinese message now — show it
        // alone; the wire code is only a fallback for unknown/legacy types
        log(m.message || ('错误 ' + m.code), 'err');
        if (TRANSIENT_ERR_CODES.has(m.code)) lastTransientErr = logEl.firstElementChild;
        break;
      }
    }
  };
}
function wsSend(obj) { if (ws && ws.readyState === 1) ws.send(JSON.stringify(obj)); }

$('shoot').onclick = () => wsSend({ type: 'capture', note: '' });

// PiP: mirror the canvas into a video stream, then request Picture-in-Picture.
$('pip').onclick = async () => {
  try {
    const stream = canvas.captureStream(10);
    const v = $('pipvid');
    // stop the PREVIOUS stream's tracks before replacing srcObject — each
    // unchecked re-request used to leak one live MediaStream per click
    const old = v.srcObject;
    if (old instanceof MediaStream) old.getTracks().forEach((t) => t.stop());
    v.srcObject = stream;
    await v.play();
    await v.requestPictureInPicture();
  } catch (e) { log('画中画失败: ' + e.message, 'err'); }
};

setInterval(() => {
  if (document.pictureInPictureElement) return;
  if (performance.now() - lastFrameAt > 4000 && lastFrameAt > 0) $('hint').style.display = '';
  $('age').textContent = lastFrameAt > 0 ? ' · ' + ((performance.now() - lastFrameAt) / 1000).toFixed(1) + 's前' : '';
}, 1000);
if (document.pictureInPictureEnabled) $('pip').style.display = '';

connect();
</script>
</body>
</html>
`;
