'use strict';

const el = id => document.getElementById(id);
const local = ['localhost', '127.0.0.1', '[::1]'].includes(location.hostname);
const secure = location.protocol === 'https:' || local;
const screen = el('screen');
const context = screen.getContext('2d', { alpha: false });
let state, socket, timer, deadline, pairedAt;
let gesture, markerTimer, lastFrame = 0, pendingFrame;
let mode, canControl, canPoint;

function show(next) {
  state = next;
  const live = state === 'live';
  if (live) el('guide').close();
  document.body.classList.toggle('connected', live);
  el('setup').hidden = live;
  el('live').hidden = el('session').hidden = !live;
  el('help').hidden = live || location.pathname === '/join';
  for (const section of document.querySelector('.content').children) {
    section.hidden = section.id !== state;
  }
  document.title = (live ? '正在协助' : el(state).querySelector('h1').textContent) + ' · 星巡';
}

function inviteLink(code) {
  return location.origin + '/join#' + code;
}

function showRecipient() {
  const code = location.hash.slice(1);
  if (!secure || !/^\d{8}$/.test(code)) return show('invalid');
  el('open').href = 'xingxun-assist://join?server=' + encodeURIComponent(location.origin) + '&code=' + code;
  el('address').textContent = location.origin;
  el('manual-code').textContent = code;
  el('fallback-link').value = inviteLink(code);
  show('join');
}

for (const button of document.querySelectorAll('.copy-link')) {
  button.onclick = async () => {
    const field = state === 'invite' ? el('link') : el('fallback-link');
    const label = button.querySelector('span');
    try {
      await navigator.clipboard.writeText(field.value);
      label.textContent = '链接已复制';
    } catch {
      field.hidden = false;
      field.focus();
      field.select();
      label.textContent = '请手动复制上方链接';
    }
    setTimeout(() => { label.textContent = '复制邀请链接'; }, 3000);
  };
}
el('link').onclick = () => el('link').select();
el('help').onclick = () => el('guide').showModal();
el('reveal').onclick = () => {
  const visible = el('key').type === 'password';
  el('key').type = visible ? 'text' : 'password';
  el('reveal').setAttribute('aria-pressed', visible);
};

function setConnecting(connecting) {
  el('generate').disabled = el('key').disabled = el('name').disabled = connecting;
  el('generate').querySelector('span').textContent = connecting ? '正在连接…' : '生成邀请链接';
}

function error(message) {
  el('error').hidden = false;
  el('error').textContent = message;
}

function send(message) {
  if (socket?.readyState === WebSocket.OPEN) socket.send(JSON.stringify(message));
}

function finish(reason) {
  clearInterval(timer);
  clearTimeout(markerTimer);
  socket?.close();
  socket = null;
  pendingFrame = gesture = null;
  lastFrame = 0;
  screen.width = screen.height = 0;
  el('marker').hidden = true;
  el('link').value = el('code').textContent = el('key').value = '';
  setConnecting(false);
  if (state === 'create') return error(reason);
  el('reason').textContent = reason;
  show('ended');
}

function stop() {
  send({ type: 'stop' });
  finish('连接已关闭。如需再次协助，请生成新的邀请链接。');
}

el('stop').onclick = stop;
for (const button of document.querySelectorAll('.cancel')) button.onclick = stop;
window.addEventListener('pagehide', () => {
  el('key').value = '';
  if (socket) stop();
});
el('reset').onclick = () => {
  show('create');
  el('key').focus();
};

function clock(sec) {
  const pad = n => String(n).padStart(2, '0');
  return pad(Math.floor(sec / 60)) + ':' + pad(sec % 60);
}

function tick() {
  if (state === 'invite') {
    const left = Math.ceil((deadline - Date.now()) / 1000);
    if (left <= 0) return finish('邀请已过期，请重新生成链接。');
    el('expires').textContent = clock(left) + ' 后失效';
  } else if (state === 'live') {
    el('elapsed').textContent = clock(Math.floor((Date.now() - pairedAt) / 1000));
    if (lastFrame && !fresh()) waitForFrame('画面已暂停，恢复后可继续协助');
  } else if (state === 'create' && Date.now() > deadline) {
    finish('连接超时，请检查网络和协助服务。');
  }
}

function receive(message) {
  if (message.type === 'error') return finish(message.message);
  if (message.type === 'ended') return finish('对方已离开。如需再次协助，请生成新的邀请链接。');
  if (state === 'create' && message.type === 'invite' && /^\d{8}$/.test(message.code)) {
    el('code').textContent = message.code;
    el('server').textContent = location.origin;
    el('link').value = inviteLink(message.code);
    deadline = Date.now() + message.expiresIn * 1000;
    show('invite');
    tick();
  } else if (state === 'invite' && message.type === 'paired') {
    pairedAt = Date.now();
    show('paired');
  } else if (state === 'paired' && message.type === 'ready') {
    canControl = message.control === true;
    canPoint = message.point === true;
    el('control').hidden = el('back').hidden = el('home').hidden = !canControl;
    el('point').hidden = !canPoint;
    el('tools').hidden = !canControl && !canPoint;
    setMode(canControl ? 'control' : canPoint ? 'point' : 'view');
    waitForFrame('正在接收手机画面…');
    show('live');
    tick();
  } else {
    finish('协助服务响应异常，请重新连接。');
  }
}

el('create').onsubmit = event => {
  event.preventDefault();
  if (socket || !secure) return;
  const name = el('name').value.trim();
  if (!name) return error('请输入对方认识的称呼。');
  el('error').hidden = true;
  if (el('key').type === 'text') el('reveal').click();
  setConnecting(true);
  const ws = new WebSocket((location.protocol === 'https:' ? 'wss://' : 'ws://') + location.host + '/ws');
  socket = ws;
  deadline = Date.now() + 15000;
  timer = setInterval(tick, 1000);
  ws.onopen = () => {
    if (ws !== socket) return;
    send({ type: 'create', key: el('key').value, name });
    el('key').value = '';
  };
  ws.onmessage = ({ data }) => {
    if (ws !== socket) return;
    if (data instanceof Blob) {
      if (state === 'live') drawFrame(ws, data);
      return;
    }
    try {
      receive(JSON.parse(data));
    } catch {
      finish('协助服务响应异常，请重新连接。');
    }
  };
  ws.onclose = () => {
    if (ws === socket) finish('连接已断开，请检查网络和协助服务。');
  };
};

// Decode one JPEG at a time. When decoding falls behind, keep only the latest one.
async function drawFrame(ws, blob) {
  const busy = !!pendingFrame;
  pendingFrame = blob;
  if (busy) return;
  try {
    while (pendingFrame && ws === socket) {
      const current = pendingFrame;
      const image = await createImageBitmap(current);
      try {
        if (ws !== socket) return;
        if (screen.width !== image.width || screen.height !== image.height) {
          gesture = null;
          screen.width = image.width;
          screen.height = image.height;
        }
        context.drawImage(image, 0, 0);
        lastFrame = Date.now();
        el('waiting').hidden = true;
        updateNavigation();
      } finally {
        image.close();
      }
      if (pendingFrame === current) pendingFrame = null;
    }
  } catch {
    if (ws === socket) finish('无法显示手机画面，请检查浏览器是否支持 JPEG 图像解码。');
  }
}

function fresh() {
  return state === 'live' && !!lastFrame && Date.now() - lastFrame < 8000;
}

function waitForFrame(text) {
  lastFrame = 0;
  gesture = null;
  el('waiting').textContent = text;
  el('waiting').hidden = false;
  updateNavigation();
}

function updateNavigation() {
  el('home').disabled = el('back').disabled = mode !== 'control' || !fresh();
}

function setMode(next) {
  mode = screen.dataset.mode = next;
  gesture = null;
  el('point').setAttribute('aria-pressed', mode === 'point');
  el('control').setAttribute('aria-pressed', mode === 'control');
  el('hint').textContent = {
    point: '点击画面，在对方手机上标出位置',
    control: '点击或拖动操作，系统设置请用指引',
    view: '仅可观看，请通过电话或语音指导对方',
  }[mode];
  updateNavigation();
}

el('point').onclick = () => { if (canPoint) setMode('point'); };
el('control').onclick = () => { if (canControl) setMode('control'); };
for (const type of ['home', 'back']) {
  el(type).onclick = () => { if (fresh() && canControl && mode === 'control') send({ type }); };
}

// Exclude the letterbox margins introduced by object-fit: contain.
function position(event) {
  const rect = screen.getBoundingClientRect();
  const scale = Math.min(rect.width / screen.width, rect.height / screen.height);
  const width = screen.width * scale, height = screen.height * scale;
  const x = (event.clientX - rect.left - (rect.width - width) / 2) / width;
  const y = (event.clientY - rect.top - (rect.height - height) / 2) / height;
  return x >= 0 && x <= 1 && y >= 0 && y <= 1 ? { x, y } : null;
}

screen.oncontextmenu = event => event.preventDefault();
window.addEventListener('blur', () => { gesture = null; });
window.addEventListener('resize', () => { gesture = null; });
screen.onpointerdown = event => {
  gesture = null;
  if (!event.isPrimary || event.button !== 0 || !fresh() || mode === 'view') return;
  const start = position(event);
  if (!start) return;
  screen.setPointerCapture(event.pointerId);
  gesture = { start, id: event.pointerId, time: event.timeStamp, x: event.clientX, y: event.clientY };
};
screen.onpointercancel = screen.onlostpointercapture = () => { gesture = null; };
screen.onpointerup = event => {
  if (event.pointerId !== gesture?.id) return;
  const from = gesture;
  gesture = null;
  if (!fresh()) return;
  const to = position(event);
  if (!to) return;
  const drag = Math.hypot(event.clientX - from.x, event.clientY - from.y) > 7;
  if (mode === 'point' && canPoint) {
    send({ type: 'point', ...to });
  } else if (mode === 'control' && canControl) {
    const duration = Math.round(Math.min(1500, Math.max(100, event.timeStamp - from.time)));
    send(drag ? { type: 'swipe', ...from.start, toX: to.x, toY: to.y, duration } : { type: 'tap', ...to });
  } else return;
  const marker = el('marker');
  const rect = screen.getBoundingClientRect();
  marker.style.left = event.clientX - rect.left + 'px';
  marker.style.top = event.clientY - rect.top + 'px';
  marker.hidden = false;
  clearTimeout(markerTimer);
  markerTimer = setTimeout(() => { marker.hidden = true; }, 650);
};

if (location.pathname === '/join') {
  showRecipient();
  window.addEventListener('hashchange', showRecipient);
} else {
  show('create');
  if (!secure) {
    error('请改用 HTTPS 地址访问协助服务，保护密钥和屏幕内容。');
    el('generate').disabled = el('key').disabled = true;
  }
}
