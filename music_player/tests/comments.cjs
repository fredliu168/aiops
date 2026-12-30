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
  const elements = {
    commentList: list,
    commentCount: {},
    commentCurrent: {},
    podLibrary: {},
    localTools: {},
    commentTitle: {},
  };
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
  return { view, byId, drawer, queue, sent, list, reply, tools: elements.localTools, expire: () => (now += 300001) };
}

test("远程歌曲优先读 AIOps 评论，支持版本、筛选和回复，切换本地库时不沿用远程编号", () => {
  const { view, byId, drawer, sent, list, tools } = fixture();
  byId.get(2).source = "remote";
  view.sync("/test/comments.sqlite");
  view.open(2);
  assert.deepEqual(sent[0], { cmd: "comments", id: 2, platform: "aiops", request: 1 });
  assert.match(drawer.innerHTML, /data-platform="aiops"/);
  const versions = [{ id: "3", count: 2 }, { id: "4", count: 1 }];
  view.receive({ ...sent[0], items: [], versions, selected: "" });
  assert.match(list.innerHTML, /选择/);
  assert.match(tools.innerHTML, /编号 3/);
  assert.doesNotMatch(tools.innerHTML, /pickCommentFile/);
  view.version("3");
  assert.equal(sent[1].version, "3");
  assert.equal(sent[1].platform, "aiops");
  const row = { author: "<听众>", likes: 1, time: 0 };
  const items = [
    { ...row, text: "热门", hot: true, replies: [{ ...row, text: "<回复>" }] },
    { ...row, text: "最新", latest: true },
  ];
  view.receive({ ...sent[1], items, versions, selected: "3" });
  assert.match(list.innerHTML, /&lt;回复>/);
  assert.doesNotMatch(list.innerHTML, /最新/);
  view.filter("latest");
  assert.match(list.innerHTML, /最新/);
  assert.equal(sent.length, 2);
  view.select("local");
  assert.equal(sent[2].platform, "local");
  assert.equal(sent[2].version, undefined);
  assert.match(tools.innerHTML, /pickCommentFile/);
  view.close();
  view.open(1);
  assert.doesNotMatch(drawer.innerHTML, /data-platform="aiops"/);
  assert.equal(sent.at(-1).platform, "local");
});

test("没有本地评论库时远程空页不自动查询第三方，刷新后可以主动切换在线平台", () => {
  const { view, byId, sent, list, reply } = fixture();
  byId.get(1).source = "remote";
  view.sync();
  view.open(1);
  assert.equal(sent[0].platform, "aiops");
  view.receive({ ...sent[0], items: [], versions: [] });
  assert.match(list.innerHTML, /AIOps/);
  assert.equal(sent.length, 1);
  view.refresh();
  assert.equal(sent[1].platform, "aiops");
  view.select("qq");
  assert.equal(sent[2].cmd, "cancelComments");
  assert.equal(sent[3].platform, "qq");
  reply(sent[3], "平台评论");
  reply(sent[1], "过期评论");
  assert.match(list.innerHTML, /平台评论/);
  assert.doesNotMatch(list.innerHTML, /过期评论/);
});

test("本地优先，筛选不重复读库，回复按纯文本显示，刷新与重新打开均读新数据", () => {
  const { view, sent, list, tools } = fixture();
  view.sync("/test/comments.sqlite");
  assert.equal(sent.length, 0);
  view.open(1);
  assert.deepEqual(sent[0], { cmd: "comments", id: 1, platform: "local", request: 1 });
  const row = { author: "听众", likes: 1, time: 0, replies: [] };
  const items = [
    { ...row, text: "双标签", hot: true, latest: true, replies: [{ ...row, text: "<回复>" }] },
    { ...row, text: "新评论", latest: true, time: 1600000000000 },
    { ...row, text: "历史评论" },
  ];
  view.receive({ ...sent[0], items });
  assert.match(list.innerHTML, /双标签/);
  assert.match(list.innerHTML, /&lt;回复>/);
  assert.doesNotMatch(list.innerHTML, /新评论/);
  assert.match(tools.innerHTML, /全部 3/);
  view.filter("latest");
  assert.ok(list.innerHTML.indexOf("新评论") < list.innerHTML.indexOf("双标签"));
  view.filter("all");
  assert.equal(list.innerHTML.match(/双标签/g).length, 1);
  assert.match(list.innerHTML, /历史评论/);
  assert.equal(sent.length, 1);
  view.refresh();
  view.receive({ ...sent[1], items: [{ ...row, text: "已更新" }] });
  assert.match(list.innerHTML, /已更新/);
  view.close();
  view.open(1);
  assert.equal(sent.length, 3);
  assert.ok(sent.every((r) => r.platform === "local"));
});

test("同名版本由用户选择，换库时取消旧请求，未匹配不会自动联网", () => {
  const { view, sent, list, reply, tools } = fixture();
  view.sync("/test/a.sqlite");
  view.open(2);
  const versions = [
    { id: "5", count: 20 },
    { id: "8", count: 10 },
  ];
  view.receive({ ...sent[0], items: [], versions, selected: "" });
  assert.match(list.innerHTML, /选择/);
  assert.match(tools.innerHTML, /编号 8/);
  view.version("7");
  assert.equal(sent.length, 1);
  view.version("8");
  assert.equal(sent[1].version, "8");
  view.sync("/test/b.sqlite");
  assert.equal(sent[2].cmd, "cancelComments");
  assert.equal(sent[3].version, undefined);
  reply(sent[3], "", "未收录");
  reply(sent[1], "旧库");
  assert.match(list.innerHTML, /未收录/);
  assert.doesNotMatch(list.innerHTML, /旧库/);
  assert.equal(sent.length, 4);
  assert.equal(sent[3].platform, "local");
  view.select("qq");
  assert.equal(sent.at(-1).platform, "qq");
  view.close();
  view.open(1);
  assert.equal(sent.at(-1).platform, "local");
});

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
