const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { test } = require("node:test");
const { runInNewContext } = require("node:vm");

const script = readFileSync(require.resolve("../ui/karaoke.js"), "utf8");
// 只模拟歌词行和字词节点，不依赖 WebView 或音频输出设备。
function element() {
  return {
    children: [],
    style: {
      setProperty(key, value) {
        this[key] = value;
      },
    },
    setAttribute(key, value) {
      this[key] = value;
    },
    removeAttribute(key) {
      delete this[key];
    },
    append(child) {
      this.children.push(child);
    },
    replaceChildren(child) {
      this.children = [child];
    },
  };
}
const karaoke = runInNewContext(script + "\nkaraoke", { document: { createElement: element } });

test("按实际拍点短暂点亮，支持变速、暂停后的回退和间奏", () => {
  const beats = [0.5, 1, 1.48, 1.93, 8.4];
  for (const time of [0.5, 1.52, 1.93, 8.4, 1.03]) assert.ok(karaoke.onBeat(beats, time));
  for (const time of [0.49, 0.75, 1.4, 2.1, 8.39, 8.7]) assert.ok(!karaoke.onBeat(beats, time));
  assert.ok(!karaoke.onBeat([], 0));
});

test("同步两处逐字进度，保留留白，支持回退和减少动态效果", () => {
  const rows = [element(), element()];
  const line = {
    time: 1,
    text: "甲乙",
    words: [
      { text: "甲", start: 1.25, end: 1.75 },
      { text: "乙", start: 2, end: 3 },
    ],
  };
  karaoke.mount(rows, line);
  function check(time, percentages, reduced = false) {
    karaoke.paint(time, reduced);
    for (const row of rows) {
      assert.equal(row["aria-label"], line.text);
      assert.deepEqual(
        row.children[0].children.map((word) => word.style["--lit"]),
        percentages,
      );
    }
  }
  check(1, ["0%", "0%"]);
  check(1.5, ["50%", "0%"]);
  check(1.9, ["100%", "0%"]);
  check(2.25, ["100%", "25%"]);
  check(1.5, ["100%", "0%"], true);
  check(1.25, ["0%", "0%"]);
  karaoke.clear();
  assert.equal(rows[0]["aria-label"], undefined);
});

test("普通歌词优先使用不等间隔的节奏，标点与前一个字共用时间", () => {
  const line = { time: 1, text: "甲，乙 ABC", beats: [1, 1.25, 2.5, 3] };
  assert.ok(karaoke.usesBeats(line));
  const parts = karaoke.timing(line, 4);
  assert.deepEqual(
    Array.from(parts, (p) => p.text),
    ["甲，", "乙 ", "ABC"],
  );
  assert.deepEqual(
    Array.from(parts, (p) => p.start),
    [1, 1.25, 2.5],
  );
  assert.equal(parts.at(-1).end, 3);
});

test("节拍数量不符时退回行时间，不拆开组合字符，不延伸到尾奏", () => {
  const line = { time: 1, text: "e\u0301cole 甲", beats: [1, 1.25, 1.5, 2] };
  assert.equal(karaoke.usesBeats(line), false);
  const parts = karaoke.timing(line, 2);
  assert.equal(parts.length, 2);
  assert.equal(parts[1].start, 1.5);
  assert.ok(karaoke.timing(line, undefined, 90)[1].end < 3);
  assert.equal(karaoke.timing({ time: null, text: "甲乙" }).length, 0);
});
