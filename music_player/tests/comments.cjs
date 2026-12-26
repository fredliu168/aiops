const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { test } = require("node:test");
const { runInNewContext } = require("node:vm");

const script = readFileSync(require.resolve("../ui/comments.js"), "utf8");
function fixture() {
  const sent = [];
  const list = { setAttribute() {} };
  const button = {};
  const queue = { current: 1 };
  const drawer = {
    dataset: {},
    querySelector: () => button,
    querySelectorAll: () => [],
    replaceChildren() {},
  };
  const byId = new Map(
    [1, 2].map((id) => [id, { title: "曲目" + id, artist: "歌手", source: "local" }]),
  );
  const elements = { commentList: list, commentCount: {}, commentCurrent: {}, podLibrary: {} };
  let now = 1;
  const view = runInNewContext(script + "\ncreateComments()", {
    drawer,
    byId,
    lib: { queue },
    $: (id) => elements[id],
    all: () => [],
    icon: () => "",
    art: () => "",
    observeArt() {},
    esc: (text) => String(text).replaceAll("<", "&lt;"),
    performance: { now: () => now },
    send: (cmd, args) => sent.push({ cmd, ...args }),
  });
  function reply(request, text, error = "") {
    const items = error ? [] : [{ author: "听众", text, likes: 100, time: 44057639000 }];
    view.receive({ ...request, items, error });
  }
  return { view, queue, sent, list, reply, expire: () => (now += 300001) };
}

test("只有主动查看才请求热评，播放队列变化不重置面板，关闭时取消", () => {
  const { view, queue, sent, list, reply } = fixture();
  view.sync();
  assert.equal(sent.length, 0);
  view.open(2);
  assert.equal(queue.current, 1);
  assert.deepEqual(sent[0], { cmd: "comments", id: 2, platform: "qq", request: 1 });
  queue.current = 2;
  view.sync();
  assert.equal(sent.length, 1);
  reply(sent[0], "<测试>");
  assert.match(list.innerHTML, /&lt;测试>/);
  assert.doesNotMatch(list.innerHTML, /1971/);
  view.refresh();
  view.close();
  assert.equal(sent.at(-1).cmd, "cancelComments");
  reply(sent[1], "迟到");
  assert.doesNotMatch(list.innerHTML, /迟到/);
});

test("平台切换丢弃过期结果，错误可重试，分平台缓存只保留五分钟", () => {
  const { view, sent, list, reply, expire } = fixture();
  view.open(1);
  const first = sent.at(-1);
  view.select("netease");
  assert.equal(sent.at(-1).platform, "netease");
  reply(sent.at(-1), "", "网络异常");
  assert.match(list.innerHTML, /网络异常/);
  view.refresh();
  reply(sent.at(-1), "新回复");
  reply(first, "过期回复");
  assert.match(list.innerHTML, /新回复/);
  assert.doesNotMatch(list.innerHTML, /过期回复/);
  view.select("qq");
  reply(sent.at(-1), "另一平台");
  const count = sent.length;
  view.select("netease");
  assert.match(list.innerHTML, /新回复/);
  assert.equal(sent.length, count);
  view.close();
  expire();
  view.open(1);
  assert.equal(sent.length, count + 1);
});
