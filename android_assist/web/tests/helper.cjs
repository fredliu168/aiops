// Run after building the relay. Requires Node.js 22+, playwright-core and Chrome.
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { spawn } = require('node:child_process');
const { once } = require('node:events');
const { randomBytes } = require('node:crypto');
const { join } = require('node:path');
const { chromium } = require('playwright-core');

test('Browser and relay respect the phone’s permissions and coordinates', { timeout: 45000 }, async t => {
  const key = randomBytes(32).toString('hex');
  const relay = spawn(join(__dirname, '../../relay/target/debug/xingxun-assist'), {
    env: { ...process.env, ASSIST_KEY: key, ASSIST_LISTEN: '127.0.0.1:0' },
  });
  t.after(() => relay.kill());
  const [log] = await once(relay.stdout, 'data');
  const host = log.toString().match(/127\.0\.0\.1:\d+/)[0];
  const origin = 'http://' + host;
  const browser = await chromium.launch({ channel: 'chrome' });
  t.after(() => browser.close());
  const page = await browser.newPage({ hasTouch: true });
  page.setDefaultTimeout(3500);
  const errors = [];
  page.on('pageerror', err => errors.push(String(err)));
  await page.clock.install();
  await page.goto(origin);
  await page.fill('#name', '小李');
  await page.fill('#key', 'x'.repeat(32));
  await page.click('#generate');
  await page.waitForSelector('#error');
  assert.equal(await page.inputValue('#key'), '');

  // A generated portrait frame allows testing real JPEG decoding without a device.
  const jpeg = await page.evaluate(() => {
    const testFrame = document.createElement('canvas');
    testFrame.width = 360;
    testFrame.height = 720;
    testFrame.getContext('2d').fillRect(0, 0, 360, 720);
    return testFrame.toDataURL('image/jpeg').split(',')[1];
  });
  const frame = Buffer.from(jpeg, 'base64');

  async function pair(control, point) {
    await page.fill('#key', key);
    await page.click('#generate');
    await page.waitForSelector('#invite');
    const link = await page.inputValue('#link');
    assert.match(link, /\/join#\d{8}$/);
    const code = link.split('#')[1];
    assert.equal(await page.textContent('#server'), origin);
    assert.equal(await page.textContent('#code'), code);
    const phone = new WebSocket('ws://' + host + '/ws');
    t.after(() => phone.close());
    const messages = [];
    phone.onmessage = ({ data }) => messages.push(JSON.parse(data));
    await once(phone, 'open');
    phone.send(JSON.stringify({ type: 'join', code }));
    await page.waitForSelector('#paired');
    assert.equal(await page.isVisible('#live'), false);
    phone.send(JSON.stringify({ type: 'ready', control, point }));
    await page.waitForSelector('#waiting');
    assert.equal(await page.isEnabled('#back'), false);
    phone.send(frame);
    await page.waitForSelector('#waiting', { state: 'hidden' });
    await page.waitForSelector('#screen');
    assert.deepEqual(messages.shift(), { type: 'request', name: '小李' });
    return { phone, messages, link, code };
  }

  const { phone, messages, link, code } = await pair(true, true);
  const box = await page.locator('#screen').boundingBox();
  const cx = box.x + box.width / 2, cy = box.y + box.height / 2;
  await page.mouse.click(5, cy); // Outside the image, in the left margin.
  await page.mouse.click(cx, cy);
  await page.mouse.move(cx, cy);
  await page.mouse.down();
  await page.mouse.move(cx, cy - box.height / 4);
  await page.mouse.up();
  await page.click('#back');
  await page.click('#home');
  await page.click('#point');
  assert.equal(await page.isEnabled('#back'), false);
  await page.touchscreen.tap(cx, cy);
  await page.waitForSelector('#marker');
  await page.clock.fastForward(9500);
  await page.waitForSelector('#waiting');
  await page.mouse.click(cx, cy);
  phone.send(frame);
  await page.waitForSelector('#waiting', { state: 'hidden' });
  const closed = once(phone, 'close');
  await page.click('#stop');
  await page.waitForSelector('#ended');
  await closed;
  assert.deepEqual(messages.map(m => m.type), ['tap', 'swipe', 'back', 'home', 'point', 'ended']);
  assert.equal(messages[0].x, 0.5);
  assert.equal(messages[0].y, 0.5);
  assert.ok(Math.abs(messages[1].toY - 0.25) < 0.005);
  assert.ok(messages[1].duration >= 100 && messages[1].duration <= 1500);

  await page.click('#reset');
  await page.setViewportSize({ width: 360, height: 800 });
  const guided = await pair(false, true);
  assert.equal(await page.isVisible('#control'), false);
  assert.equal(await page.isVisible('#home'), false);
  assert.equal(await page.isVisible('#point'), true);
  assert.equal(await page.evaluate(() => document.body.scrollWidth), 360);
  guided.phone.close();
  await page.waitForSelector('#ended');

  await page.click('#reset');
  const watching = await pair(false, false);
  assert.equal(await page.isVisible('#tools'), false);
  await page.locator('#screen').tap();
  watching.phone.send(JSON.stringify({ type: 'stop' }));
  await page.waitForSelector('#ended');
  assert.equal(watching.messages.some(m => m.type === 'tap' || m.type === 'point'), false);

  await page.goto(link);
  assert.equal(await page.getAttribute('#open', 'href'),
    'xingxun-assist://join?server=' + encodeURIComponent(origin) + '&code=' + code);
  await page.click('summary');
  assert.equal(await page.textContent('#address'), origin);
  assert.equal(await page.textContent('#manual-code'), code);
  await page.goto(origin + '/join#bad-code');
  await page.waitForSelector('#invalid');
  assert.deepEqual(errors, []);
});
