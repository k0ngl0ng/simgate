'use strict';
/* SIMGate web console — vanilla JS, no build step. Works LAN-direct or via the relay path prefix. */

const $ = (id) => document.getElementById(id);
const TOKEN_KEY = 'simgate.token';
const SEEN_KEY = 'simgate.seen';
const INSTANCE_KEY = 'simgate.instance';
// Stable per-install id: a re-pair from this same PWA / browser replaces its
// previous client entry on the device instead of adding a duplicate.
function pwaInstance() {
  let v = '';
  try { v = localStorage.getItem(INSTANCE_KEY) || ''; } catch (_) {}
  if (!v) {
    v = (window.crypto && crypto.randomUUID)
      ? crypto.randomUUID()
      : ('inst-' + Date.now().toString(16) + '-' + Math.random().toString(16).slice(2, 12));
    try { localStorage.setItem(INSTANCE_KEY, v); } catch (_) {}
  }
  return v;
}
const S = {
  token: localStorage.getItem(TOKEN_KEY) || '',
  info: null, features: {}, status: null, sms: [], calls: [], clients: [],
  dial: '', tab: 'status', callTimer: null, timers: [],
  dtmfCall: null, reconnecting: false,
};

/* ---------------------------------------------------------------- utils */
function toast(msg, ms = 2200) {
  const t = $('toast'); if (!t) return;
  t.textContent = msg; t.classList.remove('hidden');
  clearTimeout(t._h); t._h = setTimeout(() => t.classList.add('hidden'), ms);
}
function esc(s) { return String(s == null ? '' : s).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c])); }
function fmtTime(ts) {
  if (!ts) return '';
  const d = new Date(ts); if (isNaN(d)) return '';
  const p = n => String(n).padStart(2, '0');
  const now = new Date();
  const sameDay = d.toDateString() === now.toDateString();
  return (sameDay ? '' : (d.getMonth() + 1) + '/' + d.getDate() + ' ') + p(d.getHours()) + ':' + p(d.getMinutes());
}
function fmtDur(sec) {
  sec = Math.max(0, Math.floor(sec));
  return String(Math.floor(sec / 60)).padStart(2, '0') + ':' + String(sec % 60).padStart(2, '0');
}
function tsOf(m) { const t = m && m.ts ? new Date(m.ts).getTime() : 0; return isNaN(t) ? 0 : t; }
function isNetworkError(e) { return !!(e && (e.name === 'TypeError' || /网络不可用|Failed to fetch|NetworkError|Load failed/i.test(e.message || ''))); }

/* ---------------------------------------------------------------- connection state */
const NET = { online: true, auto: true, retryAt: 0, tick: null };

async function api(path, opts = {}) {
  const headers = Object.assign({}, opts.headers || {});
  if (S.token) headers['Authorization'] = 'Bearer ' + S.token;
  if (opts.body && typeof opts.body === 'string') headers['Content-Type'] = 'application/json';
  let res;
  try {
    res = await fetch(path, Object.assign({}, opts, { headers }));
  } catch (e) {
    netFail();
    throw new Error('网络不可用');
  }
  if (res.status === 401) { logoutLocal(); throw new Error('未配对'); }
  const ct = res.headers.get('content-type') || '';
  let data = null;
  if (ct.includes('application/json')) data = await res.json().catch(() => null);
  if (!res.ok) {
    const err = new Error((data && data.error) || ('HTTP ' + res.status));
    if (data && data.code) err.code = data.code;
    throw err;
  }
  if (S.token) netOk();
  return data;
}

function renderNet() {
  const b = $('net-banner'); if (!b) return;
  if (NET.online) { b.classList.add('hidden'); return; }
  b.classList.remove('hidden');
  let t;
  if (!NET.auto) t = '自动连接已暂停';
  else {
    const s = Math.max(0, Math.ceil((NET.retryAt - Date.now()) / 1000));
    t = '连接已断开 · ' + s + ' 秒后自动重连';
  }
  $('net-text').textContent = t;
  $('net-pause').textContent = NET.auto ? '暂停' : '恢复';
}
function netFail() {
  if (!S.token) return;
  NET.online = false;
  if (NET.auto && !NET.retryAt) NET.retryAt = Date.now() + 3000;
  renderNet();
  if (NET.auto) startNetTick();
}
function netOk() {
  if (NET.online && !NET.tick) return;
  NET.online = true; NET.retryAt = 0;
  stopNetTick();
  renderNet();
}
function startNetTick() {
  if (NET.tick) return;
  NET.tick = setInterval(() => {
    if (NET.online) { stopNetTick(); return; }
    if (NET.auto && Date.now() >= NET.retryAt) {
      NET.retryAt = Date.now() + 3000;
      reconnect();
    }
    renderNet();
  }, 1000);
}
function stopNetTick() { if (NET.tick) { clearInterval(NET.tick); NET.tick = null; } }
function reconnect() {
  if (S.reconnecting || !S.token) return;
  S.reconnecting = true;
  Promise.all([refreshStatus(), refreshSMS(), refreshClients()]).finally(() => { S.reconnecting = false; });
}

/* ---------------------------------------------------------------- boot */
async function boot() {
  bindUI();
  try { S.info = await api('api/v1/info'); } catch (e) { toast('无法连接设备: ' + e.message, 4000); }
  S.features = (S.info && S.info.features) || {};
  // 双向语音需要后端提供 PCM，且页面是安全上下文（HTTPS/localhost），
  // 否则 iOS Safari 不提供 getUserMedia。纯 HTTP 时给出 HTTPS 引导。
  A.available = !!(S.info && S.info.audio) && !!window.isSecureContext && !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia);
  updateAudioHint();
  updateRingHint();
  if (!S.token) return showPair();
  try {
    await enterMain();
  } catch (e) {
    showPair();
  }
}

function showPair() {
  $('pair-screen').classList.remove('hidden');
  $('main').classList.add('hidden');
  clearTimers();
  if (S.es) { S.es.close(); S.es = null; }
  stopNetTick();
}

function clearTimers() {
  S.timers.forEach(t => clearInterval(t));
  S.timers = [];
  stopCallTimer();
}
function stopCallTimer() {
  if (S.callTimer) { clearInterval(S.callTimer); S.callTimer = null; }
}

async function enterMain() {
  $('pair-screen').classList.add('hidden');
  $('main').classList.remove('hidden');
  clearTimers();
  NET.online = true; NET.retryAt = 0; renderNet();
  await refreshAll();
  connectEvents();
  // Opened from a Web Push notification (?call=<id>): jump to the call tab so
  // the incoming/active call card and answer button are right there.
  if (new URLSearchParams(location.search).get('call')) switchTab('call');
  refreshPushState();
  S.timers.push(setInterval(() => { if (!document.hidden && S.token && NET.online) refreshStatus(); }, 5000));
  S.timers.push(setInterval(() => { if (!document.hidden && S.token && NET.online) refreshSMS(); }, 15000));
}

async function refreshAll() { await Promise.all([refreshStatus(), refreshSMS(), refreshClients()]); }

async function refreshStatus() {
  try {
    const r = await api('api/v1/status');
    S.status = r; S.calls = r.calls || [];
    renderStatus();
  } catch (e) { /* 401 handled in api; network errors mark offline */ }
}
async function refreshSMS() {
  try {
    const r = await api('api/v1/sms');
    const list = (r.sms || []).slice().sort((a, b) => tsOf(a) - tsOf(b));
    S.sms = list;
    initSeen(list);
    recomputeUnread();
    renderSMS();
  } catch (e) {}
}
async function refreshClients() {
  try { const r = await api('api/v1/clients'); S.clients = r.clients || []; renderClients(); } catch (e) {}
}

/* ---------------------------------------------------------------- SSE */
function connectEvents() {
  if (S.es) { S.es.close(); S.es = null; }
  if (!window.EventSource) return;
  const es = new EventSource('api/v1/events?token=' + encodeURIComponent(S.token));
  S.es = es;
  es.onopen = () => {
    // 断线期间漏掉的事件（含挂断）在这里补齐
    netOk();
    refreshAll();
  };
  es.onerror = () => { /* browser auto-reconnects; status polling marks offline */ };
  const on = (name, fn) => es.addEventListener(name, ev => { try { fn(JSON.parse(ev.data)); } catch (e) {} });
  on('sms.new', (ev) => { refreshSMS(); if (ev.sms && ev.sms.dir === 'in') toast('新短信: ' + ev.sms.peer); });
  on('call.update', (ev) => { if (ev.call) handleCallUpdate(ev.call); });
  on('status', (ev) => { if (ev.status) refreshStatus(); });
}

/* ---------------------------------------------------------------- render */
function renderStatus() {
  const st = (S.status && S.status.modem) || {};
  const dev = (S.status && S.status.device) || {};
  $('dev-name').textContent = dev.name || (S.info && S.info.name) || '';
  const dot = $('modem-dot');
  dot.className = 'dot ' + (st.present && st.registered ? 'on' : (st.present ? '' : 'off'));
  let opText = '运营商未知', regText = '未检测到基带';
  if (st.present) {
    if (st.registered) {
      opText = st.operator || '运营商未知';
      regText = '已注册';
    } else {
      opText = st.operator || '运营商未知';
      regText = 'SIM 已识别 · 等待驻网';
    }
  }
  $('st-operator').textContent = opText;
  const bars = document.querySelectorAll('#st-signal i');
  const sig = st.present && st.registered && typeof st.signal === 'number' ? st.signal : 0;
  bars.forEach((b, i) => b.classList.toggle('on', i < sig));
  const reg = $('st-reg'); reg.textContent = regText;
  $('st-backend').textContent = st.backend || '—';
  $('st-relay').textContent = '中继：' + ((S.status && S.status.relay) || '未配置');
  $('st-number').textContent = st.number || '—';
  $('st-model').textContent = st.model || '—';
  $('st-imei').textContent = st.imei || '—';
  $('st-device-id').textContent = dev.id || '—';
  $('st-uptime').textContent = dev.uptime != null ? fmtDur(dev.uptime) : '—';
  $('st-error').textContent = st.error ? ('基带错误: ' + st.error) : '';
  $('dev-version').textContent = dev.version || '—';
  $('dev-backend').textContent = dev.backend || '—';
  $('dev-relay').textContent = (S.status && S.status.relay) || '未配置';
  $('dev-id').textContent = dev.id || '—';
  renderCalls();
}

/* ---------------------------------------------------------------- SMS threads */
const SMS = { thread: null, seen: {}, unread: {}, seenInit: false, renderedMax: {} };

function loadSeen() {
  try { SMS.seen = JSON.parse(localStorage.getItem(SEEN_KEY) || '{}') || {}; } catch (e) { SMS.seen = {}; }
}
function saveSeen() {
  try { localStorage.setItem(SEEN_KEY, JSON.stringify(SMS.seen)); } catch (e) {}
}
function initSeen(list) {
  if (SMS.seenInit) return;
  SMS.seenInit = true;
  let changed = false;
  for (const m of list) {
    if (m.dir !== 'in') continue;
    const p = m.peer || '';
    if (p in SMS.seen) continue;
    // Respect the modem's read flag on first load: unread (read:false) rows
    // start above the watermark and light up the badge.
    SMS.seen[p] = 0; changed = true;
    if (m.read !== false) {
      const t = tsOf(m);
      if (t > SMS.seen[p]) SMS.seen[p] = t;
    }
  }
  if (changed) saveSeen();
}
function markSeen(peer) {
  if (!peer) return;
  let max = 0;
  for (const m of S.sms) if ((m.peer || '') === peer) max = Math.max(max, tsOf(m));
  const cur = SMS.seen[peer] || 0;
  if (max > cur) { SMS.seen[peer] = max; saveSeen(); recomputeUnread(); }
}
function recomputeUnread() {
  const u = {};
  const open = SMS.thread || null;
  for (const m of S.sms) {
    if (m.dir !== 'in') continue;
    const p = m.peer || '';
    if (p === open) continue;
    if (tsOf(m) > (SMS.seen[p] || 0)) u[p] = (u[p] || 0) + 1;
  }
  SMS.unread = u;
  const total = Object.values(u).reduce((a, b) => a + b, 0);
  const badge = $('sms-badge');
  if (badge) {
    badge.textContent = total > 99 ? '99+' : String(total);
    badge.classList.toggle('hidden', total === 0);
  }
  document.title = (total ? '(' + total + ') ' : '') + 'SIMGate · 随身 5G 通话短信网关';
}

function threads() {
  const map = new Map();
  for (const m of S.sms) {
    const p = m.peer || '';
    let t = map.get(p);
    if (!t) { t = { peer: p, last: m, ts: tsOf(m), count: 0 }; map.set(p, t); }
    t.count++;
    if (tsOf(m) >= t.ts) { t.last = m; t.ts = tsOf(m); }
  }
  return Array.from(map.values()).sort((a, b) => b.ts - a.ts);
}

function renderSMS(forceBottom) {
  if (SMS.thread === null) { renderThreads(); return; }
  renderThreadView(!!forceBottom);
}

function renderThreads() {
  const ul = $('thread-list'), empty = $('thread-empty');
  if (!ul) return;
  const list = threads();
  empty.classList.toggle('hidden', list.length > 0);
  ul.innerHTML = list.map(t => {
    const m = t.last;
    const preview = (m.dir === 'out' ? '我: ' : '') + (m.text || '');
    const un = SMS.unread[t.peer] || 0;
    const initial = (t.peer || '?').replace(/^\+?86/, '').slice(-2) || '?';
    return '<li class="thread" data-peer="' + esc(t.peer) + '">' +
      '<span class="avatar">' + esc(initial) + '</span>' +
      '<span class="thread-main"><span class="thread-name">' + esc(t.peer || '未知号码') + '</span>' +
      '<span class="thread-preview">' + esc(preview) + '</span></span>' +
      '<span class="thread-side"><span class="thread-time">' + esc(fmtTime(t.ts)) + '</span>' +
      (un ? '<span class="unread">' + (un > 99 ? '99+' : un) + '</span>' : '') + '</span></li>';
  }).join('');
  ul.querySelectorAll('.thread').forEach(li => li.onclick = () => openThread(li.dataset.peer));
}

function showThreadView() {
  $('sms-threads').classList.add('hidden');
  $('sms-thread-view').classList.remove('hidden');
}
function openThread(peer) {
  SMS.thread = peer;
  SMS.renderedMax[peer] = SMS.renderedMax[peer] || 0;
  showThreadView();
  $('sms-to').classList.toggle('hidden', !!peer);
  $('sms-to').value = peer || '';
  $('sms-thread-title').textContent = peer || '新信息';
  const sub = $('sms-thread-sub');
  sub.textContent = peer ? '' : '输入号码发送第一条短信';
  if (peer) { markSeen(peer); loadRegion(peer); }
  renderSMS(true);
  recomputeUnread();
  $('sms-text').focus();
}
function closeThread() {
  SMS.thread = null;
  $('sms-thread-view').classList.add('hidden');
  $('sms-threads').classList.remove('hidden');
  recomputeUnread();
  renderSMS();
}

function scrollThreadBottom(smooth) {
  const box = $('sms-list'); if (!box) return;
  if (smooth && box.scrollTo) box.scrollTo({ top: box.scrollHeight, behavior: 'smooth' });
  else box.scrollTop = box.scrollHeight;
  const chip = $('sms-newchip'); if (chip) chip.classList.add('hidden');
}

function renderThreadView(forceBottom) {
  const box = $('sms-list');
  const peer = SMS.thread;
  const list = peer ? S.sms.filter(m => (m.peer || '') === peer) : [];
  const near = box.scrollHeight - box.scrollTop - box.clientHeight < 80;
  const oldMax = SMS.renderedMax[peer] || 0;
  const newMax = list.length ? tsOf(list[list.length - 1]) : 0;
  const grew = newMax > oldMax && oldMax > 0;
  SMS.renderedMax[peer] = newMax;

  if (!list.length) {
    box.innerHTML = '<div class="empty">' + (peer ? '暂无短信' : '输入号码和内容，发送第一条短信') + '</div>';
    $('sms-newchip').classList.add('hidden');
    return;
  }
  box.innerHTML = list.map(m => {
    const cls = m.dir === 'out' ? 'out' : 'in';
    let status = '';
    if (m.dir === 'out') status = m.status === 'failed' ? '发送失败' : (m.status === 'pending' ? '发送中' : '已提交');
    return '<div class="sms ' + cls + '" data-id="' + esc(m.id) + '">' +
      '<div class="sms-text">' + esc(m.text) + '</div>' +
      '<div class="meta"><span>' + esc(fmtTime(m.ts)) + (status ? ' · ' + esc(status) : '') + '</span>' +
      '<button class="sms-del" data-del="' + esc(m.id) + '" aria-label="删除这条短信" title="删除">×</button></div></div>';
  }).join('');
  box.querySelectorAll('[data-del]').forEach(b => b.onclick = () => deleteSMS(b.dataset.del));

  if (forceBottom || near) {
    scrollThreadBottom(false);
    markSeen(peer);
  } else if (grew) {
    $('sms-newchip').classList.remove('hidden');
  }
}

async function deleteSMS(id) {
  if (!confirm('删除这条短信？将同时删除模块内记录，无法撤销，也不会撤回已发送短信。')) return;
  try {
    await api('api/v1/sms/' + encodeURIComponent(id), { method: 'DELETE' });
    await refreshSMS();
    toast('已删除');
  } catch (e) {
    if (e.code === 'unconfirmed' || /未确认/.test(e.message)) { toast('删除结果未确认，请刷新核对，不要立即重复删除', 4000); await refreshSMS(); }
    else toast(e.message);
  }
}

function loadRegion(peer) {
  const sub = $('sms-thread-sub'); if (!sub || !peer) return;
  if (!(S.features && S.features.region)) return;
  api('api/v1/region?number=' + encodeURIComponent(peer)).then(r => {
    if (SMS.thread === peer && r && r.region) sub.textContent = r.region;
  }).catch(() => {});
}

/* ---------------------------------------------------------------- clients */
function renderClients() {
  const ul = $('client-list');
  if (!ul) return;
  if (!S.clients.length) { ul.innerHTML = '<li><span class="sub">还没有已配对的客户端</span></li>'; return; }
  ul.innerHTML = S.clients.map(c =>
    '<li><div><div>' + esc(c.name) + '</div><div class="sub">' + esc(c.id) + ' · ' + esc(fmtTime(c.created_at)) + '</div></div>' +
    '<button class="btn ghost sm" data-del="' + esc(c.id) + '">移除</button></li>'
  ).join('');
  ul.querySelectorAll('[data-del]').forEach(b => b.onclick = async () => {
    if (!confirm('移除该客户端？它需要重新配对。')) return;
    try { await api('api/v1/clients/' + encodeURIComponent(b.dataset.del), { method: 'DELETE' }); await refreshClients(); toast('已移除'); }
    catch (e) { toast(e.message); }
  });
}

let pairCodeTimer = null;
async function generatePairCode() {
  const out = $('pair-code-out');
  if (!out) return;
  try {
    const r = await api('api/v1/pair/code', { method: 'POST', body: JSON.stringify({ ttl_seconds: 600 }) });
    let left = r.expires_in || 600;
    const render = () => {
      if (left <= 0) { out.textContent = '已过期'; if (pairCodeTimer) { clearInterval(pairCodeTimer); pairCodeTimer = null; } return; }
      out.textContent = (r.code || '') + ' · ' + Math.floor(left / 60) + ':' + String(left % 60).padStart(2, '0');
    };
    render();
    if (pairCodeTimer) clearInterval(pairCodeTimer);
    pairCodeTimer = setInterval(() => { left--; render(); }, 1000);
    toast('配对码已生成：' + r.code, 3500);
  } catch (e) {
    toast('生成配对码失败：' + ((e && e.message) || e), 4000);
  }
}

async function uploadUpdate() {
  const input = $('update-file');
  const out = $('update-out');
  if (!input || !out) return;
  const f = input.files && input.files[0];
  if (!f) { toast('先选择 .sgup 更新包'); return; }
  out.textContent = '上传中…';
  try {
    const buf = await f.arrayBuffer();
    const r = await api('api/v1/system/update', {
      method: 'POST', body: buf, headers: { 'Content-Type': 'application/octet-stream' },
    });
    const prev = (r && r.prev_version) ? ('（' + r.prev_version + ' → ' + r.version + '）') : '';
    out.textContent = '已接受 ' + ((r && r.version) || '') + prev + '，设备重启中…';
    toast('更新包校验通过，设备正在重启', 4000);
  } catch (e) {
    out.textContent = '';
    toast('更新失败：' + ((e && e.message) || e), 5000);
  }
}

/* ---------------------------------------------------------------- actions */
async function doPair() {
  const code = $('pair-code').value.replace(/\D/g, '');
  const name = $('pair-name').value.trim() || 'device';
  $('pair-err').textContent = '';
  if (code.length !== 6) { $('pair-err').textContent = '请输入 6 位配对码'; return; }
  try {
    const r = await fetch('api/v1/pair', {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ code, name, instance: pwaInstance() }),
    });
    const data = await r.json().catch(() => ({}));
    if (!r.ok) throw new Error(data.error || ('HTTP ' + r.status));
    S.token = data.token; localStorage.setItem(TOKEN_KEY, S.token);
    await enterMain();
    toast('配对成功');
  } catch (e) { $('pair-err').textContent = e.message; }
}

function logoutLocal() {
  S.token = ''; localStorage.removeItem(TOKEN_KEY);
  clearTimers();
  stopAudio();
  stopRing();
  NET.online = true; NET.retryAt = 0; stopNetTick();
  if (S.es) { S.es.close(); S.es = null; }
  SMS.thread = null;
  showPair();
}

async function sendSMS(ev) {
  ev.preventDefault();
  const to = (SMS.thread && SMS.thread !== '') ? SMS.thread : $('sms-to').value.trim();
  const text = $('sms-text').value.trim();
  if (!to || !text) { toast('请填写收件人和内容'); return; }
  $('sms-send').disabled = true;
  try {
    await api('api/v1/sms', { method: 'POST', body: JSON.stringify({ to, text }) });
    $('sms-text').value = '';
    if (SMS.thread === null || SMS.thread === '') {
      SMS.thread = to; showThreadView();
      $('sms-to').classList.toggle('hidden', true);
      $('sms-thread-title').textContent = to;
      $('sms-thread-sub').textContent = '';
      loadRegion(to);
    }
    await refreshSMS();
    scrollThreadBottom(false);
    markSeen(to);
  } catch (e) {
    if (e.code === 'unconfirmed') { toast('发送结果未确认，请先刷新核对，不要直接重发', 4200); await refreshSMS(); }
    else toast(e.message);
  }
  $('sms-send').disabled = false;
}

async function dial() {
  const num = S.dial.trim();
  if (!num) { toast('请输入号码'); return; }
  armAudio(); // 在点击手势内申请麦克风/音频上下文
  try {
    const r = await api('api/v1/call/dial', { method: 'POST', body: JSON.stringify({ number: num }) });
    if (r && r.call) { S.calls.push(r.call); renderCalls(); }
    switchTab('call');
  } catch (e) {
    if (e.code === 'unconfirmed') { toast('拨号结果未确认，请先查看通话状态，不要重复拨号', 4200); refreshStatus(); }
    else toast(e.message);
  }
}
async function hangup(id) {
  try { await api('api/v1/call/hangup', { method: 'POST', body: JSON.stringify({ id }) }); stopAudio(); }
  catch (e) { toast(e.message); }
}
async function answer(id) {
  armAudio(); // 接听手势内先拿到麦克风与音频上下文
  const c = currentCall();
  if (c && c.id === id) stopRing();
  try { await api('api/v1/call/answer', { method: 'POST', body: JSON.stringify({ id }) }); }
  catch (e) { toast(e.message); }
}
async function toggleHold() {
  const c = currentCall(); if (!c) return;
  const to = c.state === 'held' ? 'resume' : 'hold';
  try {
    await api('api/v1/call/' + to, { method: 'POST', body: JSON.stringify({ id: c.id }) });
    await refreshStatus();
  } catch (e) { toast(e.message); }
}
async function sendDTMF(digit) {
  const c = currentCall();
  if (!c || c.state !== 'active') { toast('通话接通后才能发送按键'); return; }
  const el = $('dtmf-display');
  if (el) {
    const cur = el.textContent === '—' ? '' : el.textContent;
    el.textContent = (cur + digit).slice(-40) || '—';
  }
  try { await api('api/v1/call/dtmf', { method: 'POST', body: JSON.stringify({ id: c.id, digit }) }); }
  catch (e) { toast(e.message); }
}

/* ---------------------------------------------------------------- call audio (8 kHz mono S16LE PCM over HTTPS) */
const A = {
  available: false, on: false, armed: false, callId: null, gen: 0,
  ac: null, stream: null, micPromise: null, gesture: false, muted: false,
  playBuf: null, playPos: 0, playNode: null,
  micSrc: null, micNode: null, micZero: null, micQ: [],
  abortOut: null, uplinkTimer: null, uplinkBusy: false, upT0: 0, upSent: 0,
  ringTimer: null,
  // audio v2 (see audio_v2.js): per-direction keys derived from the bearer token
  keyIn: null, keyOut: null, txSeq: 0, txPrefix: null, encOn: false,
};

function audioSupported() {
  return !!(S.info && S.info.audio) && !!window.isSecureContext &&
    !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia);
}

function updateAudioHint() {
  const el = $('audio-hint'); if (!el) return;
  let html = '';
  if (S.info && S.info.audio === false) {
    html = '';
  } else if (S.info && !window.isSecureContext) {
    if (S.info.https) {
      const url = 'https://' + location.hostname + ':' + S.info.https + '/';
      html = '听筒双向通话需要 HTTPS：<a href="setup">按引导安装证书</a>（iPhone 只需一次），然后打开 ' + esc(url);
    } else {
      html = '双向通话需要 HTTPS 打开本页。';
    }
  } else if (window.isSecureContext && !(navigator.mediaDevices && navigator.mediaDevices.getUserMedia)) {
    html = '当前浏览器不支持麦克风采集。';
  }
  el.innerHTML = html;
  el.classList.toggle('hidden', !html);
}

function updateRingHint() {
  const el = $('ring-hint'); if (!el) return;
  const show = !!S.token && !!(S.info && S.info.audio !== false) && !A.gesture;
  el.classList.toggle('hidden', !show);
}

function setAudioState(txt) { const el = $('audio-state'); if (el) el.textContent = txt || ''; }
function updateAudioUI() {
  const b = $('btn-audio'); if (b) { b.classList.toggle('active', A.on); b.textContent = A.on ? '音频开' : '音频'; }
  const m = $('btn-mute'); if (m) { m.classList.toggle('active', A.muted); m.textContent = A.muted ? '取消静音' : '静音'; }
  if (A.on) setAudioState(A.ringTimer ? '' : (A.muted ? '已静音' : '手机通话音频已开启'));
  else if (!A.ringTimer) setAudioState('');
}

function primeAudioContext() {
  try {
    if (!A.ac) {
      const AC = window.AudioContext || window.webkitAudioContext;
      if (!AC) return null;
      try { A.ac = new AC({ sampleRate: 8000 }); } catch (e) { A.ac = new AC(); }
    }
    if (A.ac.state === 'suspended') A.ac.resume().catch(() => {});
  } catch (e) { A.ac = null; }
  return A.ac;
}

function getMic() {
  if (A.stream) return Promise.resolve(A.stream);
  if (A.micPromise) return A.micPromise;
  if (!audioSupported()) return Promise.resolve(null);
  A.micPromise = navigator.mediaDevices.getUserMedia({
    audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true, channelCount: 1 },
  }).then(st => { A.stream = st; return st; }).catch(e => {
    A.micPromise = null; setAudioState('麦克风不可用: ' + (e && e.message || e)); return null;
  });
  return A.micPromise;
}

// 在用户手势（拨号/接听/音频按钮）内调用：先拿麦克风、建音频上下文。
function armAudio() {
  if (!audioSupported()) return;
  A.armed = true;
  primeAudioContext();
  getMic();
}

/* ---------------------------------------------------------------- ringtone */
function startRing() {
  if (A.ringTimer) return;
  const ctx = primeAudioContext();
  if (!ctx || ctx.state !== 'running') updateRingHint();
  const beep = () => {
    const c = A.ac; if (!c || c.state !== 'running') return;
    try {
      const t0 = c.currentTime;
      [[880, 0], [880, 0.5]].forEach(([f, d]) => {
        const o = c.createOscillator(), g = c.createGain();
        o.type = 'sine'; o.frequency.value = f;
        g.gain.setValueAtTime(0, t0 + d);
        g.gain.linearRampToValueAtTime(0.22, t0 + d + 0.02);
        g.gain.setValueAtTime(0.22, t0 + d + 0.32);
        g.gain.linearRampToValueAtTime(0, t0 + d + 0.4);
        o.connect(g); g.connect(c.destination);
        o.start(t0 + d); o.stop(t0 + d + 0.45);
      });
    } catch (e) {}
  };
  beep();
  A.ringTimer = setInterval(beep, 2400);
}
function stopRing() {
  if (A.ringTimer) { clearInterval(A.ringTimer); A.ringTimer = null; }
}

/* ---------------------------------------------------------------- call state */
function currentCall() {
  if (!S.calls.length) return null;
  const rank = { ringing: 4, active: 3, dialing: 2, alerting: 2, held: 1 };
  return S.calls.slice().sort((a, b) => (rank[b.state] || 0) - (rank[a.state] || 0))[0];
}

function renderCalls() {
  const c = currentCall();
  const card = $('call-card'), banner = $('active-call-banner'), dialer = document.querySelector('.dialer');
  if (!c) {
    stopCallTimer();
    card.classList.add('hidden');
    banner.classList.add('hidden');
    $('dtmf-panel').classList.add('hidden');
    if (dialer) dialer.classList.remove('hidden');
    S.dtmfCall = null;
    if (A.on || A.armed || A.stream) stopAudio();
    return;
  }
  if (dialer) dialer.classList.add('hidden');
  const rank = { ringing: '来电', active: '通话中', dialing: '拨号中', alerting: '对方振铃中', held: '保持中' };
  card.classList.remove('hidden');
  $('call-state').textContent = (rank[c.state] || c.state) + (c.dir === 'in' ? ' · 来电' : ' · 去电');
  $('call-number').textContent = c.number || '未知号码';
  $('btn-answer').classList.toggle('hidden', !(c.state === 'ringing' && c.dir === 'in'));
  $('btn-audio').classList.toggle('hidden', c.state !== 'active');
  $('btn-mute').classList.toggle('hidden', c.state !== 'active');
  $('btn-dtmf').classList.toggle('hidden', c.state !== 'active');
  $('btn-hold').classList.toggle('hidden', !((c.state === 'active' || c.state === 'held') && S.features && S.features.hold));
  $('btn-hold').textContent = c.state === 'held' ? '恢复' : '保持';
  $('btn-hold').classList.toggle('active', c.state === 'held');
  $('btn-audio').classList.toggle('active', A.on);
  $('btn-audio').textContent = A.on ? '音频开' : '音频';
  if (S.dtmfCall !== c.id) { S.dtmfCall = c.id; $('dtmf-display').textContent = '—'; }
  updateAudioHint();
  if (c.state === 'active' && A.armed && A.available && (!A.on || A.callId !== c.id)) startAudio(c);
  if (c.state !== 'active' && A.on) stopAudio(true);
  banner.classList.remove('hidden');
  $('banner-text').textContent = (rank[c.state] || c.state) + ' ' + (c.number || '');
  $('banner-hangup').onclick = () => hangup(c.id);
  if (c.state === 'active') {
    if (!S.callTimer) startCallTimer(c);
  } else {
    stopCallTimer();
  }
}

function startCallTimer(c) {
  stopCallTimer();
  const t0 = new Date(c.started_at || Date.now()).getTime();
  const tick = () => {
    const cc = currentCall();
    if (!cc || cc.id !== c.id || cc.state !== 'active') { stopCallTimer(); return; }
    const el = $('call-timer');
    if (el) el.textContent = fmtDur((Date.now() - t0) / 1000);
  };
  tick();
  S.callTimer = setInterval(tick, 1000);
}

function handleCallUpdate(c) {
  if (c.state === 'ended') {
    S.calls = S.calls.filter(x => x.id !== c.id);
    if (A.callId === c.id) { A.armed = false; stopAudio(); }
    if (!S.calls.length) { stopRing(); stopCallTimer(); }
    toast('通话结束');
    renderCalls();
    return;
  }
  const prev = S.calls.find(x => x.id === c.id);
  if (prev) Object.assign(prev, c); else S.calls.push(c);
  if (c.state === 'ringing' && c.dir === 'in' && (!prev || prev.state !== 'ringing')) {
    startRing();
    switchTab('call');
    toast('来电: ' + c.number, 4000);
    if (navigator.vibrate) { try { navigator.vibrate([300, 200, 300]); } catch (e) {} }
  }
  if (!S.calls.some(x => x.state === 'ringing' && x.dir === 'in')) stopRing();
  renderCalls();
}

/* ---------------------------------------------------------------- audio pipeline */
function pushDownlink(i16) {
  const sr = A.ac ? A.ac.sampleRate : 8000, ratio = sr / 8000;
  const need = Math.ceil(i16.length * ratio) + 4;
  if (!A.playBuf || A.playPos + need > A.playBuf.length) {
    const nb = new Float32Array(Math.max((A.playBuf ? A.playBuf.length : sr * 2) * 2, A.playPos + need + 1024));
    if (A.playBuf) nb.set(A.playBuf.subarray(0, A.playPos));
    A.playBuf = nb;
  }
  for (let i = 0; i < i16.length; i++) {
    const v0 = i16[i] / 32768, v1 = i + 1 < i16.length ? i16[i + 1] / 32768 : v0;
    const s = Math.floor(i * ratio), e = Math.floor((i + 1) * ratio);
    for (let j = s; j < e; j++) {
      const f = (j - s) / Math.max(1, e - s);
      A.playBuf[A.playPos++] = v0 + (v1 - v0) * f;
    }
  }
}

function micPush(inp, sr) {
  const ratio = sr / 8000;
  const n = Math.floor(inp.length / ratio);
  for (let i = 0; i < n; i++) {
    const p = i * ratio, i0 = Math.floor(p), i1 = Math.min(i0 + 1, inp.length - 1), f = p - i0;
    let v = inp[i0] + (inp[i1] - inp[i0]) * f;
    if (v > 1) v = 1; else if (v < -1) v = -1;
    A.micQ.push(v < 0 ? v * 0x8000 : v * 0x7fff);
  }
  if (A.micQ.length > 9600) A.micQ.splice(0, A.micQ.length - 9600); // 最多缓 1.2 秒
}

// 上行按真实时间连续发送（无语音/静音时补静音帧），与设备端 aplay 的 8 kHz 时钟同步。
function uplinkTick() {
  if (!A.on || !A.callId || A.uplinkBusy) return;
  const now = performance.now();
  if (!A.upT0) { A.upT0 = now; A.upSent = 0; }
  let want = Math.floor((now - A.upT0) * 8) - A.upSent;
  if (want <= 0) return;
  if (want > 1600) want = 1600; // 最多补 200 ms，避免网络抖动后突发
  A.upSent += want;
  const out = new Int16Array(want);
  const take = A.micQ.splice(0, want);
  if (!A.muted) out.set(take);
  A.uplinkBusy = true;
  const cid = A.callId, gen = A.gen;
  let url = 'api/v1/audio/in?call=' + encodeURIComponent(cid);
  let body = out.buffer;
  if (A.encOn && A.keyIn && window.SIMGateAudioV2) {
    url += '&enc=' + SIMGateAudioV2.VERSION;
    const seq = ++A.txSeq;
    body = SIMGateAudioV2.seal(A.keyIn, seq, Date.now() >>> 0, A.txPrefix, new Uint8Array(out.buffer));
  }
  Promise.resolve(body).then((b) => fetch(url, {
    method: 'POST',
    headers: { 'Authorization': 'Bearer ' + S.token, 'Content-Type': 'application/octet-stream' },
    body: b,
  })).catch(() => {}).finally(() => { if (gen === A.gen) A.uplinkBusy = false; });
}

async function downlinkLoop(gen, callId) {
  while (A.on && A.gen === gen && A.callId === callId) {
    const c = currentCall();
    if (!c || c.id !== callId || c.state !== 'active') return;
    const ac = new AbortController(); A.abortOut = ac;
    try {
      const v2 = !!(A.encOn && A.keyOut && window.SIMGateAudioV2);
      const outUrl = 'api/v1/audio/out?call=' + encodeURIComponent(callId) + (v2 ? '&enc=' + SIMGateAudioV2.VERSION : '');
      const res = await fetch(outUrl, {
        headers: { 'Authorization': 'Bearer ' + S.token }, signal: ac.signal,
      });
      if (!res.ok || !res.body) throw new Error('音频流不可用 (HTTP ' + res.status + ')');
      const reader = res.body.getReader();
      let rem = null;
      let fbuf = new Uint8Array(0);
      for (;;) {
        const { value, done } = await reader.read();
        if (done) break;
        if (!value || !value.length) continue;
        if (v2) {
          // Encrypted, authenticated frames (audio v2).
          if (fbuf.length) {
            const u = new Uint8Array(fbuf.length + value.length);
            u.set(fbuf); u.set(value, fbuf.length); fbuf = u;
          } else {
            fbuf = value;
          }
          for (;;) {
            if (fbuf.length < SIMGateAudioV2.HEADER_LEN) break;
            const hlen = (fbuf[9] << 8) | fbuf[10];
            if (fbuf[0] !== SIMGateAudioV2.TYPE_PCM || hlen < 2 || hlen > SIMGateAudioV2.MAX_PAYLOAD || (hlen & 1)) {
              throw new Error('音频帧头无效');
            }
            const total = SIMGateAudioV2.HEADER_LEN + hlen + SIMGateAudioV2.TAG_LEN;
            if (fbuf.length < total) break;
            const frame = fbuf.subarray(0, total);
            fbuf = fbuf.subarray(total);
            const fr = await SIMGateAudioV2.openFrame(A.keyOut, frame);
            pushDownlink(new Int16Array(fr.payload.buffer, fr.payload.byteOffset, fr.payload.length / 2));
          }
          if (fbuf.length && fbuf.byteOffset > 65536) fbuf = fbuf.slice();
        } else {
          let bytes = value;
          if (rem) { const u = new Uint8Array(rem.length + bytes.length); u.set(rem); u.set(bytes, rem.length); bytes = u; rem = null; }
          if (bytes.length % 2) { rem = bytes.slice(bytes.length - 1); bytes = bytes.slice(0, bytes.length - 1); }
          if (bytes.length) pushDownlink(new Int16Array(bytes.buffer, bytes.byteOffset, bytes.length / 2));
        }
      }
    } catch (e) {
      if (e && e.name === 'AbortError') return;
    }
    if (!(A.on && A.gen === gen && A.callId === callId)) return;
    setAudioState('音频重连中…');
    await new Promise(r => setTimeout(r, 600));
  }
}

async function startAudio(c) {
  if (!c || c.state !== 'active') return;
  if (!audioSupported()) { updateAudioHint(); return; }
  if (A.on && A.callId === c.id) return;
  stopAudioInternal();
  A.armed = true;
  const gen = ++A.gen;
  A.callId = c.id;
  // Negotiate encrypted audio when the device advertises it and WebCrypto is available.
  if (S.features && S.features.audio_enc && window.SIMGateAudioV2 && S.token && S.info && S.info.device_id && window.crypto && crypto.subtle) {
    try {
      A.keyOut = await SIMGateAudioV2.deriveKey(S.token, S.info.device_id, 'out');
      A.keyIn = await SIMGateAudioV2.deriveKey(S.token, S.info.device_id, 'in');
      A.txPrefix = SIMGateAudioV2.randomPrefix();
      A.encOn = true;
    } catch (e) { A.keyOut = A.keyIn = null; A.encOn = false; }
    if (gen !== A.gen) return;
  }
  const ac = primeAudioContext();
  if (!ac) { setAudioState('浏览器不支持音频'); return; }
  if (ac.state === 'suspended') { try { await ac.resume(); } catch (e) {} }
  const sr = ac.sampleRate;
  A.playBuf = new Float32Array(sr * 2); A.playPos = 0;
  const play = ac.createScriptProcessor(2048, 0, 1);
  play.onaudioprocess = (ev) => {
    const out = ev.outputBuffer.getChannelData(0);
    const n = out.length;
    if (!A.playBuf) { out.fill(0); return; }
    if (A.playPos >= n) { out.set(A.playBuf.subarray(0, n)); A.playBuf.copyWithin(0, n, A.playPos); A.playPos -= n; }
    else { out.set(A.playBuf.subarray(0, A.playPos)); out.fill(0, A.playPos); A.playPos = 0; }
  };
  play.connect(ac.destination);
  A.playNode = play;

  const stream = await getMic();
  if (gen !== A.gen) return;
  if (stream) {
    const src = ac.createMediaStreamSource(stream);
    const mic = ac.createScriptProcessor(2048, 1, 1);
    const zero = ac.createGain(); zero.gain.value = 0; // 本地静音，避免把麦克风放出来啸叫
    mic.onaudioprocess = (ev) => { if (A.on) micPush(ev.inputBuffer.getChannelData(0), sr); };
    src.connect(mic); mic.connect(zero); zero.connect(ac.destination);
    A.micSrc = src; A.micNode = mic; A.micZero = zero;
  }

  A.micQ = []; A.upT0 = 0; A.upSent = 0; A.uplinkBusy = false;
  A.on = true;
  updateAudioUI();
  A.uplinkTimer = setInterval(uplinkTick, 80);
  downlinkLoop(gen, c.id);
}

function stopAudioInternal() {
  A.gen++;
  A.on = false; A.callId = null; A.uplinkBusy = false;
  clearInterval(A.uplinkTimer); A.uplinkTimer = null;
  try { if (A.abortOut) A.abortOut.abort(); } catch (e) {}
  A.abortOut = null;
  try { if (A.micSrc) A.micSrc.disconnect(); } catch (e) {}
  try { if (A.micNode) A.micNode.disconnect(); } catch (e) {}
  try { if (A.micZero) A.micZero.disconnect(); } catch (e) {}
  try { if (A.playNode) A.playNode.disconnect(); } catch (e) {}
  A.micSrc = A.micNode = A.micZero = A.playNode = null;
  A.playBuf = null; A.playPos = 0; A.micQ = []; A.upT0 = 0; A.upSent = 0;
  A.keyIn = A.keyOut = null; A.txSeq = 0; A.txPrefix = null; A.encOn = false;
}

function stopAudio(keepMic) {
  stopAudioInternal();
  if (!keepMic) {
    try { if (A.stream) A.stream.getTracks().forEach(t => t.stop()); } catch (e) {}
    A.stream = null; A.micPromise = null;
    A.armed = false;
    A.muted = false;
  }
  updateAudioUI();
}

async function toggleAudio() {
  const c = currentCall();
  if (!A.available) { updateAudioHint(); toast('双向语音需要 HTTPS 打开本页（见提示）'); return; }
  if (A.on) { A.armed = false; stopAudio(); return; }
  A.armed = true;
  primeAudioContext(); getMic();
  if (c && c.state === 'active') await startAudio(c);
  updateAudioUI();
}

function toggleMute() {
  A.muted = !A.muted;
  if (A.muted) A.micQ = [];
  updateAudioUI();
  if (!A.on) toast(A.muted ? '已静音（开启音频后生效）' : '已取消静音');
}

// 任意点击都顺便唤醒音频上下文（iOS 需要在用户手势里 resume）
document.addEventListener('pointerdown', () => {
  if (!A.gesture) { A.gesture = true; updateRingHint(); }
  if (!A.ac || A.ac.state === 'suspended') primeAudioContext();
}, { passive: true });

/* ---------------------------------------------------------------- UI wiring */
function switchTab(view) {
  S.tab = view;
  document.querySelectorAll('.tab').forEach(t => t.classList.toggle('active', t.dataset.view === view));
  ['status', 'sms', 'call', 'device'].forEach(v => $('view-' + v).classList.toggle('hidden', v !== view));
}

/* ---------------------------------------------------------------- web push */
const PUSH = { reg: null, sub: null };

function b64uToU8(s) {
  s = String(s).replace(/-/g, '+').replace(/_/g, '/');
  while (s.length % 4) s += '=';
  const raw = atob(s);
  const out = new Uint8Array(raw.length);
  for (let i = 0; i < raw.length; i++) out[i] = raw.charCodeAt(i);
  return out;
}
function pushSupported() {
  return ('serviceWorker' in navigator) && ('PushManager' in window) && !!window.isSecureContext;
}
function pushStandalone() {
  return (window.matchMedia && window.matchMedia('(display-mode: standalone)').matches) || navigator.standalone === true;
}

async function refreshPushState() {
  const el = $('push-state'); if (!el) return;
  if (!window.isSecureContext) {
    el.textContent = '需要 HTTPS 安全连接（信任设备证书后用 https 打开本页）';
    return;
  }
  if (!pushSupported()) {
    el.textContent = '此浏览器不支持 Web Push';
    return;
  }
  try {
    const reg = await navigator.serviceWorker.getRegistration();
    const sub = reg ? await reg.pushManager.getSubscription() : null;
    PUSH.reg = reg; PUSH.sub = sub;
    if (sub) {
      el.textContent = '已开启：来电时即使本页未打开也会弹通知' + (pushStandalone() ? '' : '（提示：添加到主屏幕后更可靠）');
    } else if (!pushStandalone()) {
      el.textContent = '未开启。请先把本页“添加到主屏幕”，再点主屏幕图标打开，然后点“开启通知”';
    } else {
      el.textContent = '未开启：点“开启通知”并允许通知权限';
    }
  } catch (e) {
    el.textContent = '检查推送状态失败：' + (e && e.message || e);
  }
}

async function enablePush() {
  if (!pushSupported()) { toast('当前环境不支持 Web Push（需要 HTTPS）', 3500); return; }
  if (!pushStandalone()) { toast('请先把本页添加到主屏幕，从主屏图标打开再开启', 3500); return; }
  if (!('Notification' in window)) { toast('此环境没有通知权限接口', 3500); return; }
  try {
    const perm = await Notification.requestPermission();
    if (perm !== 'granted') { toast('通知权限未允许', 3000); return; }
    const reg = await navigator.serviceWorker.register('sw.js');
    await navigator.serviceWorker.ready;
    const keyInfo = await api('api/v1/push/key');
    let sub = await reg.pushManager.getSubscription();
    if (!sub) {
      sub = await reg.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: b64uToU8(keyInfo.key) });
    }
    await api('api/v1/push/subscribe', { method: 'POST', body: JSON.stringify(sub.toJSON()) });
    PUSH.reg = reg; PUSH.sub = sub;
    toast('已开启来电推送');
    refreshPushState();
  } catch (e) {
    toast('开启推送失败：' + (e && e.message || e), 4500);
  }
}

async function disablePush() {
  try {
    const reg = await navigator.serviceWorker.getRegistration();
    const sub = reg ? await reg.pushManager.getSubscription() : null;
    if (sub) {
      try { await api('api/v1/push/unsubscribe', { method: 'POST', body: JSON.stringify({ endpoint: sub.endpoint }) }); } catch (_) {}
      await sub.unsubscribe();
    }
    PUSH.sub = null;
    toast('已关闭来电推送');
    refreshPushState();
  } catch (e) {
    toast('关闭推送失败：' + (e && e.message || e), 3500);
  }
}

async function testPush() {
  try {
    const r = await api('api/v1/push/test', { method: 'POST' });
    const errs = (r && r.errors) || [];
    toast(errs.length ? ('已发送 ' + r.sent + ' 条，失败：' + errs[0]) : ('已发送测试通知（' + ((r && r.sent) || 0) + ' 个订阅）'), 3500);
  } catch (e) {
    toast('发送测试失败：' + (e && e.message || e), 4000);
  }
}

if ('serviceWorker' in navigator) {
  navigator.serviceWorker.addEventListener('message', (e) => {
    if (e.data && e.data.type === 'push-click') {
      if (S.token) switchTab('call');
    }
  });
}

function bindUI() {
  loadSeen();
  $('push-enable').onclick = enablePush;
  $('push-disable').onclick = disablePush;
  $('push-test').onclick = testPush;
  $('gen-pair-code').onclick = generatePairCode;
  if ($('update-send')) $('update-send').onclick = uploadUpdate;
  $('pair-btn').onclick = doPair;
  $('pair-code').addEventListener('input', () => {
    const el = $('pair-code');
    const v = el.value.replace(/\D/g, '').slice(0, 6);
    if (el.value !== v) el.value = v;
    $('pair-err').textContent = '';
  });
  $('pair-code').addEventListener('keydown', e => { if (e.key === 'Enter') doPair(); });
  $('refresh-btn').onclick = () => {
    NET.online = true; NET.retryAt = 0; renderNet();
    Promise.all([refreshStatus(), refreshSMS(), refreshClients()]).then(() => toast('已刷新'));
  };
  $('net-retry').onclick = () => { NET.retryAt = 0; reconnect(); };
  $('net-pause').onclick = () => {
    NET.auto = !NET.auto;
    if (NET.auto) { NET.retryAt = Date.now() + 1000; startNetTick(); }
    renderNet();
  };
  $('ring-hint').onclick = () => { A.gesture = true; primeAudioContext(); updateRingHint(); };
  $('sms-form').onsubmit = sendSMS;
  $('sms-new-btn').onclick = () => openThread('');
  $('sms-back').onclick = closeThread;
  $('sms-newchip').onclick = () => { scrollThreadBottom(true); if (SMS.thread) markSeen(SMS.thread); };
  $('dial-call').onclick = dial;
  $('dial-del').onclick = () => { S.dial = S.dial.slice(0, -1); renderDial(); };
  $('dial-clear').onclick = () => { S.dial = ''; renderDial(); };
  document.querySelectorAll('.keypad button').forEach(b => b.onclick = () => { if (S.dial.length < 20) S.dial += b.dataset.k; renderDial(); });
  $('btn-hangup').onclick = () => { const c = currentCall(); if (c) hangup(c.id); };
  $('btn-answer').onclick = () => { const c = currentCall(); if (c) answer(c.id); };
  $('btn-audio').onclick = toggleAudio;
  $('btn-mute').onclick = toggleMute;
  $('btn-dtmf').onclick = () => $('dtmf-panel').classList.toggle('hidden');
  $('dtmf-close').onclick = () => $('dtmf-panel').classList.add('hidden');
  $('btn-hold').onclick = toggleHold;
  document.querySelectorAll('#dtmf-pad button').forEach(b => b.onclick = () => sendDTMF(b.dataset.d));
  $('logout-btn').onclick = () => { logoutLocal(); };
  document.querySelectorAll('.tab').forEach(t => t.onclick = () => switchTab(t.dataset.view));
  document.addEventListener('visibilitychange', () => { if (!document.hidden && S.token && NET.online) refreshStatus(); });
  // 桌面键盘：数字/*/# 输入，Backspace 删除，Enter 拨号（输入框内不拦截）
  document.addEventListener('keydown', (e) => {
    if (S.tab !== 'call' || !S.token) return;
    const tag = (e.target && e.target.tagName) || '';
    if (tag === 'INPUT' || tag === 'TEXTAREA') return;
    if (/^[0-9*#]$/.test(e.key)) { if (S.dial.length < 20) S.dial += e.key; renderDial(); e.preventDefault(); }
    else if (e.key === 'Backspace') { S.dial = S.dial.slice(0, -1); renderDial(); e.preventDefault(); }
    else if (e.key === 'Enter') { dial(); e.preventDefault(); }
  });
}
function renderDial() { $('dial-display').textContent = S.dial || '输入号码'; }

boot();
