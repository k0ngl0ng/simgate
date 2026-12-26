'use strict';
/* SIMGate web console — vanilla JS, no build step. Works LAN-direct or via the relay path prefix. */

const $ = (id) => document.getElementById(id);
const TOKEN_KEY = 'simgate.token';
const S = {
  token: localStorage.getItem(TOKEN_KEY) || '',
  info: null, status: null, sms: [], calls: [], clients: [],
  dial: '', es: null, tab: 'status', callTimer: null,
};

/* ---------------------------------------------------------------- utils */
async function api(path, opts = {}) {
  const headers = Object.assign({}, opts.headers || {});
  if (S.token) headers['Authorization'] = 'Bearer ' + S.token;
  if (opts.body && typeof opts.body === 'string') headers['Content-Type'] = 'application/json';
  const res = await fetch(path, Object.assign({}, opts, { headers }));
  if (res.status === 401) { logoutLocal(); throw new Error('未配对'); }
  const ct = res.headers.get('content-type') || '';
  let data = null;
  if (ct.includes('application/json')) data = await res.json();
  if (!res.ok) throw new Error((data && data.error) || ('HTTP ' + res.status));
  return data;
}
function esc(s) { return String(s == null ? '' : s).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c])); }
function toast(msg, ms = 2200) {
  const t = $('toast'); t.textContent = msg; t.classList.remove('hidden');
  clearTimeout(t._h); t._h = setTimeout(() => t.classList.add('hidden'), ms);
}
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

/* ---------------------------------------------------------------- boot */
async function boot() {
  bindUI();
  try { S.info = await api('api/v1/info'); } catch (e) { toast('无法连接设备: ' + e.message, 4000); }
  // 双向语音需要后端提供 PCM，且页面是安全上下文（HTTPS/localhost），
  // 否则 iOS Safari 不提供 getUserMedia。纯 HTTP 时给出 HTTPS 引导。
  A.available = !!(S.info && S.info.audio) && !!window.isSecureContext && !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia);
  updateAudioHint();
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
  if (S.es) { S.es.close(); S.es = null; }
}

async function enterMain() {
  $('pair-screen').classList.add('hidden');
  $('main').classList.remove('hidden');
  await refreshAll();
  connectEvents();
  setInterval(() => { if (!document.hidden && S.token) refreshStatus(); }, 5000);
  setInterval(() => { if (!document.hidden && S.token && !S.es) refreshSMS(); }, 12000);
}

async function refreshAll() { await Promise.all([refreshStatus(), refreshSMS(), refreshClients()]); }

async function refreshStatus() {
  try {
    const r = await api('api/v1/status');
    S.status = r; S.calls = r.calls || [];
    renderStatus();
  } catch (e) { /* 401 handled in api */ }
}
async function refreshSMS() {
  try { const r = await api('api/v1/sms'); S.sms = r.sms || []; renderSMS(); } catch (e) {}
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
  es.onopen = () => { clearTimeout(es._retry); };
  es.onerror = () => { /* browser auto-reconnects */ };
  const on = (name, fn) => es.addEventListener(name, ev => { try { fn(JSON.parse(ev.data)); } catch (e) {} });
  on('sms.new', (ev) => { refreshSMS(); if (ev.sms && ev.sms.dir === 'in') toast('新短信: ' + ev.sms.peer); });
  on('call.update', (ev) => { if (ev.call) handleCallUpdate(ev.call); });
  on('status', (ev) => { if (ev.status) { refreshStatus(); } });
}

/* ---------------------------------------------------------------- render */
function renderStatus() {
  const st = (S.status && S.status.modem) || {};
  const dev = (S.status && S.status.device) || {};
  $('dev-name').textContent = dev.name || (S.info && S.info.name) || '';
  const dot = $('modem-dot');
  dot.className = 'dot ' + (st.present && st.registered ? 'on' : 'off');
  $('st-operator').textContent = st.operator || (st.registered ? '已注册' : '无服务');
  const bars = document.querySelectorAll('#st-signal i');
  bars.forEach((b, i) => b.classList.toggle('on', i < (st.signal || 0)));
  const reg = $('st-reg'); reg.textContent = st.registered ? '已注册' : '未注册';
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

function renderSMS() {
  const box = $('sms-list');
  if (!S.sms.length) { box.innerHTML = '<div class="empty">暂无短信</div>'; return; }
  box.innerHTML = S.sms.map(m => {
    const cls = m.dir === 'out' ? 'out' : 'in';
    const peer = m.dir === 'out' ? ('发至 ' + esc(m.peer)) : esc(m.peer);
    return '<div class="sms ' + cls + '"><div>' + esc(m.text) + '</div>' +
      '<div class="meta"><span>' + peer + '</span><span>' + esc(fmtTime(m.ts)) + '</span></div></div>';
  }).join('');
  box.scrollTop = box.scrollHeight;
}

function currentCall() {
  if (!S.calls.length) return null;
  const rank = { ringing: 4, active: 3, dialing: 2, alerting: 2, held: 1 };
  return S.calls.slice().sort((a, b) => (rank[b.state] || 0) - (rank[a.state] || 0))[0];
}

function renderCalls() {
  const c = currentCall();
  const card = $('call-card'), banner = $('active-call-banner');
  if (!c) {
    card.classList.add('hidden');
    banner.classList.add('hidden');
    stopAudio();
    return;
  }
  const rank = { ringing: '来电', active: '通话中', dialing: '拨号中', alerting: '振铃中', held: '保持' };
  card.classList.remove('hidden');
  $('call-state').textContent = (rank[c.state] || c.state) + (c.dir === 'in' ? ' · 来电' : ' · 去电');
  $('call-number').textContent = c.number;
  $('btn-answer').classList.toggle('hidden', !(c.state === 'ringing' && c.dir === 'in'));
  $('btn-audio').classList.toggle('hidden', c.state !== 'active');
  $('btn-audio').classList.toggle('active', A.on);
  $('btn-audio').textContent = A.on ? '音频开' : '音频';
  updateAudioHint();
  if (c.state === 'active' && A.armed && A.available && (!A.on || A.callId !== c.id)) startAudio(c);
  if (c.state !== 'active' && A.on) stopAudio(true);
  banner.classList.remove('hidden');
  $('banner-text').textContent = (rank[c.state] || c.state) + ' ' + c.number;
  $('banner-hangup').onclick = () => hangup(c.id);
  if (c.state === 'active') {
    clearInterval(S.callTimer);
    const t0 = new Date(c.started_at || Date.now()).getTime();
    const tick = () => {
      const cc = currentCall(); if (!cc || cc.id !== c.id || cc.state !== 'active') return;
      $('call-state').textContent = '通话中 · ' + fmtDur((Date.now() - t0) / 1000);
    };
    tick(); S.callTimer = setInterval(tick, 1000);
  }
}

function renderClients() {
  const ul = $('client-list');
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

/* ---------------------------------------------------------------- actions */
async function doPair() {
  const code = $('pair-code').value.replace(/\D/g, '');
  const name = $('pair-name').value.trim() || 'device';
  $('pair-err').textContent = '';
  if (code.length !== 6) { $('pair-err').textContent = '请输入 6 位配对码'; return; }
  try {
    const r = await fetch('api/v1/pair', {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ code, name }),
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
  if (S.es) { S.es.close(); S.es = null; }
  showPair();
}

async function sendSMS(ev) {
  ev.preventDefault();
  const to = $('sms-to').value.trim(), text = $('sms-text').value.trim();
  if (!to || !text) { toast('请填写号码和内容'); return; }
  $('sms-send').disabled = true;
  try {
    await api('api/v1/sms', { method: 'POST', body: JSON.stringify({ to, text }) });
    $('sms-text').value = ''; await refreshSMS();
  } catch (e) { toast(e.message); }
  $('sms-send').disabled = false;
}

async function dial() {
  const num = S.dial.trim();
  if (!num) { toast('请输入号码'); return; }
  armAudio(); // 在点击手势内申请麦克风/音频上下文
  try { const r = await api('api/v1/call/dial', { method: 'POST', body: JSON.stringify({ number: num }) });
    S.calls.push(r.call); renderCalls(); switchTab('call');
  } catch (e) { toast(e.message); }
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

/* ---------------------------------------------------------------- call audio (8 kHz mono S16LE PCM over HTTPS) */
const A = {
  available: false, on: false, armed: false, callId: null, gen: 0,
  ac: null, stream: null, micPromise: null,
  playBuf: null, playPos: 0, playNode: null,
  micSrc: null, micNode: null, micZero: null, micQ: [],
  abortOut: null, uplinkTimer: null, uplinkBusy: false, upT0: 0, upSent: 0,
  ringTimer: null,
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

function setAudioState(txt) { const el = $('audio-state'); if (el) el.textContent = txt || ''; }
function updateAudioUI() {
  const b = $('btn-audio'); if (b) { b.classList.toggle('active', A.on); b.textContent = A.on ? '音频开' : '音频'; }
  if (A.on) setAudioState(A.ringTimer ? '' : '手机通话音频已开启');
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
  const beep = () => {
    const ctx = A.ac; if (!ctx || ctx.state !== 'running') return;
    try {
      const t0 = ctx.currentTime;
      [[880, 0], [880, 0.5]].forEach(([f, d]) => {
        const o = ctx.createOscillator(), g = ctx.createGain();
        o.type = 'sine'; o.frequency.value = f;
        g.gain.setValueAtTime(0, t0 + d);
        g.gain.linearRampToValueAtTime(0.22, t0 + d + 0.02);
        g.gain.setValueAtTime(0.22, t0 + d + 0.32);
        g.gain.linearRampToValueAtTime(0, t0 + d + 0.4);
        o.connect(g); g.connect(ctx.destination);
        o.start(t0 + d); o.stop(t0 + d + 0.45);
      });
    } catch (e) {}
  };
  primeAudioContext();
  beep();
  A.ringTimer = setInterval(beep, 2400);
}
function stopRing() {
  if (A.ringTimer) { clearInterval(A.ringTimer); A.ringTimer = null; }
}

/* ---------------------------------------------------------------- call state */
function handleCallUpdate(c) {
  if (c.state === 'ended') {
    S.calls = S.calls.filter(x => x.id !== c.id);
    if (A.callId === c.id) { A.armed = false; stopAudio(); }
    if (!S.calls.length) stopRing();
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

// 上行按真实时间连续发送（无语音时补静音帧），与设备端 aplay 的 8 kHz 时钟同步。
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
  out.set(take);
  A.uplinkBusy = true;
  const cid = A.callId, gen = A.gen;
  fetch('api/v1/audio/in?call=' + encodeURIComponent(cid), {
    method: 'POST',
    headers: { 'Authorization': 'Bearer ' + S.token, 'Content-Type': 'application/octet-stream' },
    body: out.buffer,
  }).catch(() => {}).finally(() => { if (gen === A.gen) A.uplinkBusy = false; });
}

async function downlinkLoop(gen, callId) {
  while (A.on && A.gen === gen && A.callId === callId) {
    const c = currentCall();
    if (!c || c.id !== callId || c.state !== 'active') return;
    const ac = new AbortController(); A.abortOut = ac;
    try {
      const res = await fetch('api/v1/audio/out?call=' + encodeURIComponent(callId), {
        headers: { 'Authorization': 'Bearer ' + S.token }, signal: ac.signal,
      });
      if (!res.ok || !res.body) throw new Error('音频流不可用 (HTTP ' + res.status + ')');
      const reader = res.body.getReader();
      let rem = null;
      for (;;) {
        const { value, done } = await reader.read();
        if (done) break;
        if (!value || !value.length) continue;
        let bytes = value;
        if (rem) { const u = new Uint8Array(rem.length + bytes.length); u.set(rem); u.set(bytes, rem.length); bytes = u; rem = null; }
        if (bytes.length % 2) { rem = bytes.slice(bytes.length - 1); bytes = bytes.slice(0, bytes.length - 1); }
        if (bytes.length) pushDownlink(new Int16Array(bytes.buffer, bytes.byteOffset, bytes.length / 2));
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
}

function stopAudio(keepMic) {
  stopAudioInternal();
  if (!keepMic) {
    try { if (A.stream) A.stream.getTracks().forEach(t => t.stop()); } catch (e) {}
    A.stream = null; A.micPromise = null;
  }
  updateAudioUI();
}

async function toggleAudio() {
  const c = currentCall();
  if (!A.available) { updateAudioHint(); toast('双向语音需要 HTTPS 打开本页（见下方提示）'); return; }
  if (A.on) { A.armed = false; stopAudio(); return; }
  A.armed = true;
  primeAudioContext(); getMic();
  if (c && c.state === 'active') await startAudio(c);
  updateAudioUI();
}

// 任意点击都顺便唤醒音频上下文（iOS 需要在用户手势里 resume）
document.addEventListener('pointerdown', () => { if (!A.ac || A.ac.state === 'suspended') primeAudioContext(); }, { passive: true });

/* ---------------------------------------------------------------- UI wiring */
function switchTab(view) {
  S.tab = view;
  document.querySelectorAll('.tab').forEach(t => t.classList.toggle('active', t.dataset.view === view));
  ['status', 'sms', 'call', 'device'].forEach(v => $('view-' + v).classList.toggle('hidden', v !== view));
}

function bindUI() {
  $('pair-btn').onclick = doPair;
  $('pair-code').addEventListener('keydown', e => { if (e.key === 'Enter') doPair(); });
  $('refresh-btn').onclick = () => { refreshAll().then(() => toast('已刷新')); };
  $('sms-form').onsubmit = sendSMS;
  $('dial-call').onclick = dial;
  $('dial-del').onclick = () => { S.dial = S.dial.slice(0, -1); renderDial(); };
  $('dial-clear').onclick = () => { S.dial = ''; renderDial(); };
  document.querySelectorAll('.keypad button').forEach(b => b.onclick = () => { if (S.dial.length < 20) S.dial += b.dataset.k; renderDial(); });
  $('btn-hangup').onclick = () => { const c = currentCall(); if (c) hangup(c.id); };
  $('btn-answer').onclick = () => { const c = currentCall(); if (c) answer(c.id); };
  $('btn-audio').onclick = toggleAudio;
  $('logout-btn').onclick = () => { logoutLocal(); };
  document.querySelectorAll('.tab').forEach(t => t.onclick = () => switchTab(t.dataset.view));
  document.addEventListener('visibilitychange', () => { if (!document.hidden && S.token) refreshStatus(); });
}
function renderDial() { $('dial-display').textContent = S.dial || '输入号码'; }

boot();
