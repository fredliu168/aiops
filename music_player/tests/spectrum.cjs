const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { test } = require("node:test");
const { runInNewContext } = require("node:vm");

const script = readFileSync(require.resolve("../ui/portable.js"), "utf8");

test("低音带动双峰，高频独立变化", () => {
  const heights = runInNewContext(script + "\nspectrumHeights");
  const levels = Array(56).fill(0);
  levels[3] = 185;
  const bass = heights(levels);
  assert(bass[3] > bass[2] && bass[2] > bass[1] && bass[1] > bass[0]);
  levels[3] = 0;
  levels[45] = 185;
  const high = heights(levels);
  assert(high[3] < bass[3]);
  assert(high[45] > bass[45] && high[45] > high[46]);
});

test("在同一按钮切换频谱，隐藏后停止绘制和订阅，恢复时丢弃旧数据", () => {
  const watch = [];
  let resize, frame;
  const bars = [], dots = [];
  const ctx = {
    createLinearGradient: () => ({ addColorStop() {} }),
    clearRect() {
      bars.length = dots.length = 0;
    },
    beginPath() {},
    roundRect: (x, y, w, h) => bars.push(h),
    moveTo() {},
    arc: (x, y) => dots.push(y),
    fill() {},
  };
  const canvas = {
    hidden: false,
    get clientWidth() {
      return this.hidden ? 0 : 1024;
    },
    clientHeight: 48,
    getContext: () => ctx,
  };
  const button = {
    setAttribute(key, value) {
      this[key] = value;
    },
  };
  const setup = runInNewContext(script + "\ncreateSpectrum", {
    lib: { dark: false },
    status: { playing: true },
    document: { addEventListener() {} },
    devicePixelRatio: 1,
    reducedMotion: { matches: false },
    performance: { now: () => 0 },
    requestAnimationFrame: (callback) => (frame = callback),
    cancelAnimationFrame: () => (frame = null),
    ResizeObserver: class {
      constructor(callback) {
        resize = callback;
      }
      observe() {}
    },
    send: (cmd, { enabled }) => watch.push([cmd, enabled]),
  });
  const view = setup(canvas, button);
  const sample = { id: 1, end: 100, levels: Array(56).fill(180) };
  view.refresh(1);
  resize();
  const idle = bars.slice();
  view.receive(sample);
  frame(85);
  assert.deepEqual(bars, bars.slice().reverse());
  assert(Math.max(...bars) > Math.max(...idle));
  assert(dots.length > 0);
  button.onclick();
  resize();
  assert.equal(button["aria-pressed"], "false");
  assert.equal(canvas.hidden, true);
  view.receive(sample);
  assert.equal(frame, null);
  button.onclick();
  resize();
  assert.equal(button["aria-pressed"], "true");
  assert.equal(canvas.hidden, false);
  assert.deepEqual(bars, idle);
  assert.deepEqual(watch, [true, false, true].map((enabled) => ["watchWaveform", enabled]));
  view.refresh(2);
  view.receive(sample);
  assert.equal(frame, null);
  view.receive({ ...sample, id: 2 });
  frame(85);
  assert(dots.length > 0);
  frame(500);
  assert.equal(dots.length, 0);
  view.receive({ ...sample, id: 2, levels: Array(56).fill(0) });
  assert.deepEqual(bars, idle);
});
