import assert from "node:assert/strict";
import {spawn} from "node:child_process";
import {randomBytes} from "node:crypto";
import {mkdtemp, mkdir, writeFile, rm} from "node:fs/promises";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {once} from "node:events";
import {createServer} from "node:net";
import {call, importSecret} from "../web/app.js";

// 多设备协同（docs/cinema-sync.md）的 HTTP 集成测试：真实启动服务端，走加密 /v1/call。
const probe = createServer().listen(0, "127.0.0.1");
await once(probe, "listening");
const port = probe.address().port;
await new Promise(resolve => probe.close(resolve));
const base = "http://127.0.0.1:" + port;
const dir = await mkdtemp(join(tmpdir(), "xingxun-cinema-"));
const secret = randomBytes(32).toString("hex");
let child;
try {
  await mkdir(join(dir, "data"));
  await writeFile(join(dir, "key"), secret, {mode: 0o600});
  child = spawn("target/debug/xingxun-aiops", [], {
    env: {...process.env, LISTEN: "127.0.0.1:" + port, KEY_FILE: join(dir, "key"), FILE_ROOT: join(dir, "data")},
  });
  let ready = false;
  for (let i = 0; i < 100; i++) {
    try {ready = (await fetch(base + "/health")).ok;} catch {}
    if (ready) break;
    await new Promise(resolve => setTimeout(resolve, 30));
  }
  assert.ok(ready, "server should start");
  const key = await importSecret(secret);
  const cinema = request => call(key, {op: "cinema", request}, base);
  const rejected = async (request, pattern) => {
    await assert.rejects(cinema(request), error => {
      assert.match(error.message, pattern);
      return true;
    });
  };
  const device = (id, kind, name = id + " 的设备") => ({id, name, kind});

  // ---------- 档案：创建、校验、唯一性 ----------
  assert.deepEqual(await cinema({action: "list_profiles"}), {profiles: []});
  await rejected({action: "create_profile", name: ""}, /1–24/);
  await rejected({action: "create_profile", name: "x".repeat(25)}, /1–24/);
  await rejected({action: "create_profile", name: "Alice", pin: "12"}, /4–8/);
  await rejected({action: "create_profile", name: "Alice", pin: "12a4"}, /4–8/);
  await rejected({action: "create_profile", name: "Alice", color: "gold"}, /#RRGGBB/);
  await rejected({action: "create_profile", name: "Alice", color: "#12345G"}, /#RRGGBB/);
  await rejected({action: "no_such_action"}, /请求格式无效/);
  assert.deepEqual(await cinema({action: "list_profiles"}), {profiles: []});

  const alice = await cinema({action: "create_profile", name: "Alice", color: "#aabbcc"});
  assert.equal(alice.revision, 0);
  assert.match(alice.token, /^[0-9a-f]{64}$/);
  assert.equal(typeof alice.profile.id, "string");
  assert.match(alice.profile.id, /^[0-9a-f]{16}$/);
  assert.equal(alice.profile.name, "Alice");
  assert.equal(alice.profile.color, "#AABBCC");
  assert.equal(alice.profile.has_pin, false);
  assert.ok(alice.profile.created_at > 0 && alice.profile.updated_at > 0);
  const aliceId = alice.profile.id;
  const aliceToken = alice.token;
  await rejected({action: "create_profile", name: "alice"}, /同名/);
  await rejected({action: "unlock_profile", id: "not-a-profile"}, /不存在/);

  // 公开档案列表不泄露令牌或 PIN 哈希。
  {
    const {profiles} = await cinema({action: "list_profiles"});
    assert.equal(profiles.length, 1);
    assert.deepEqual(Object.keys(profiles[0]).sort(), ["color", "created_at", "has_pin", "id", "name", "updated_at"]);
    assert.equal(profiles[0].has_pin, false);
  }

  // ---------- PIN：错 5 次锁定 60 秒 ----------
  const bob = await cinema({action: "create_profile", name: "Bob", pin: "1234"});
  assert.equal(bob.profile.has_pin, true);
  assert.equal(bob.profile.color, "#F2B24C");
  const bobId = bob.profile.id;
  await rejected({action: "unlock_profile", id: bobId}, /请输入 PIN/);
  for (let i = 0; i < 4; i++) await rejected({action: "unlock_profile", id: bobId, pin: "9999"}, /PIN 不正确/);
  await rejected({action: "unlock_profile", id: bobId, pin: "9999"}, /锁定/);
  // 锁定期间即使 PIN 正确也会被拒绝。
  await rejected({action: "unlock_profile", id: bobId, pin: "1234"}, /锁定/);

  // ---------- PIN 修改：撤销其他令牌、保留当前令牌；清除 PIN ----------
  const carol = await cinema({action: "create_profile", name: "Carol", pin: "4321"});
  const carolId = carol.profile.id;
  const carolCreateToken = carol.token;
  await rejected({action: "unlock_profile", id: carolId, pin: "0000"}, /PIN 不正确/);
  const carolUnlock1 = await cinema({action: "unlock_profile", id: carolId, pin: "4321"});
  const carolToken = carolUnlock1.token;
  const carolUnlock2 = await cinema({action: "unlock_profile", id: carolId, pin: "4321"});
  assert.notEqual(carolUnlock2.token, carolToken);
  assert.equal(carolUnlock1.profile.has_pin, true);
  assert.equal(carolUnlock1.revision, 0);
  {
    const changed = await cinema({action: "update_profile", token: carolToken, pin: "8765"});
    assert.equal(changed.profile.has_pin, true);
    assert.equal(changed.token, undefined);
    await rejected({action: "devices", token: carolCreateToken}, /令牌/);
    await rejected({action: "devices", token: carolUnlock2.token}, /令牌/);
    assert.ok(Array.isArray((await cinema({action: "devices", token: carolToken})).devices));
    await rejected({action: "unlock_profile", id: carolId, pin: "4321"}, /PIN 不正确/);
    const unlocked = await cinema({action: "unlock_profile", id: carolId, pin: "8765"});
    // 清除 PIN：当前令牌保留，其它令牌撤销。
    const cleared = await cinema({action: "update_profile", token: carolToken, pin: ""});
    assert.equal(cleared.profile.has_pin, false);
    await rejected({action: "devices", token: unlocked.token}, /令牌/);
    assert.ok(Array.isArray((await cinema({action: "devices", token: carolToken})).devices));
    const withoutPin = await cinema({action: "unlock_profile", id: carolId});
    assert.ok(withoutPin.token);
    // 同名（忽略大小写）被拒绝；改大小写可以。
    await rejected({action: "update_profile", token: carolToken, name: "ALICE"}, /同名/);
    const renamed = await cinema({action: "update_profile", token: carolToken, name: "CAROL"});
    assert.equal(renamed.profile.name, "CAROL");
  }

  // ---------- 同步：进度、观看记录、收藏、墓碑、reset ----------
  const tv = device("tv-1", "tv", "客厅 Apple TV");
  const phone = device("phone-1", "iphone", "iPhone");
  const first = await cinema({action: "sync", token: aliceToken, device: tv});
  assert.equal(first.profile.id, aliceId);
  assert.equal(first.revision, 0);
  assert.equal(first.reset, true);
  assert.deepEqual(first.progress, []);
  assert.deepEqual(first.lists, []);

  const update = await cinema({action: "update_progress", token: aliceToken, device_id: "phone-1", entries: [
    {key: "imdb:tt100", time: 10, duration: 100, title: "Movie One", server_id: "lib", path: "/movies/one.mkv", year: 2024},
    {key: "imdb:tt200", time: 99, duration: 100, title: "Movie Two", server_id: "lib", path: "/movies/two.mkv", year: 2023, season: 2, episode: 3},
  ]});
  assert.equal(update.revision, 3);
  assert.equal(update.progress.length, 1);
  assert.equal(update.progress[0].key, "imdb:tt100");
  assert.equal(update.progress[0].time, 10);
  assert.equal(update.progress[0].duration, 100);
  assert.equal(update.progress[0].completed, false);
  assert.equal(update.progress[0].removed, false);
  assert.equal(update.progress[0].title, "Movie One");
  assert.equal(update.progress[0].server_id, "lib");
  assert.equal(update.progress[0].path, "/movies/one.mkv");
  assert.equal(update.progress[0].year, 2024);
  assert.ok(update.progress[0].updated_at > 0);
  assert.equal(update.lists.length, 2);
  assert.equal(update.lists[0].kind, "watched");
  assert.equal(update.lists[0].key, "imdb:tt100");
  assert.equal(update.lists[0].removed, false);
  assert.equal(update.lists[0].item.title, "Movie One");
  assert.equal(update.lists[1].kind, "watched");
  assert.equal(update.lists[1].key, "imdb:tt200");
  assert.equal(update.lists[1].item.season, 2);

  // 第二台设备（Apple TV）用 since 拉取增量，不 reset。
  let delta = await cinema({action: "sync", token: aliceToken, device: tv, since: 0});
  assert.equal(delta.revision, 3);
  assert.equal(delta.reset, false);
  assert.equal(delta.progress.length, 1);
  assert.equal(delta.lists.length, 2);

  // 重复上报完全相同的数据：revision 不变、返回空数组。
  const same = await cinema({action: "update_progress", token: aliceToken, device_id: "tv-1", entries: [
    {key: "imdb:tt100", time: 10, duration: 100, title: "Movie One", server_id: "lib", path: "/movies/one.mkv", year: 2024},
    {key: "imdb:tt200", time: 99, duration: 100, title: "Movie Two", server_id: "lib", path: "/movies/two.mkv", year: 2023, season: 2, episode: 3},
  ]});
  assert.equal(same.revision, 3);
  assert.deepEqual(same.progress, []);
  assert.deepEqual(same.lists, []);

  // 只改时间：进度更新，观看记录不变；元数据保留。
  const moved = await cinema({action: "update_progress", token: aliceToken, device_id: "tv-1", entries: [
    {key: "imdb:tt100", time: 11, duration: 100},
  ]});
  assert.equal(moved.revision, 4);
  assert.equal(moved.progress.length, 1);
  assert.equal(moved.progress[0].time, 11);
  assert.equal(moved.progress[0].title, "Movie One");
  assert.deepEqual(moved.lists, []);
  delta = await cinema({action: "sync", token: aliceToken, device: phone, since: 3});
  assert.equal(delta.reset, false);
  assert.equal(delta.revision, 4);
  assert.equal(delta.progress.length, 1);
  assert.equal(delta.progress[0].time, 11);
  assert.deepEqual(delta.lists, []);

  // 收藏：true → 新行；false → 墓碑（sync since 能看到）。
  const favorite = await cinema({action: "set_list", token: aliceToken, device_id: "phone-1", kind: "favorites", key: "imdb:tt100", value: true, item: {title: "Movie One", year: 2024}});
  assert.equal(favorite.revision, 5);
  assert.equal(favorite.list.kind, "favorites");
  assert.equal(favorite.list.removed, false);
  assert.deepEqual(favorite.list.item, {title: "Movie One", year: 2024});
  delta = await cinema({action: "sync", token: aliceToken, device: tv, since: 4});
  assert.deepEqual(delta.progress, []);
  assert.equal(delta.lists.length, 1);
  assert.equal(delta.lists[0].kind, "favorites");
  assert.equal(delta.lists[0].removed, false);

  const unfavorite = await cinema({action: "set_list", token: aliceToken, device_id: "phone-1", kind: "favorites", key: "imdb:tt100", value: false});
  assert.equal(unfavorite.revision, 6);
  assert.equal(unfavorite.list.removed, true);
  assert.deepEqual(unfavorite.list.item, {title: "Movie One", year: 2024});
  delta = await cinema({action: "sync", token: aliceToken, device: tv, since: 5});
  assert.equal(delta.lists.length, 1);
  assert.equal(delta.lists[0].kind, "favorites");
  assert.equal(delta.lists[0].key, "imdb:tt100");
  assert.equal(delta.lists[0].removed, true);
  // 重复取消收藏：不改 revision，也不改 updated_at。
  const repeated = await cinema({action: "set_list", token: aliceToken, device_id: "phone-1", kind: "favorites", key: "imdb:tt100", value: false});
  assert.equal(repeated.revision, 6);
  assert.equal(repeated.list.updated_at, unfavorite.list.updated_at);

  // 稍后观看 + 完成：自动移出 later、写 watched、进度墓碑。
  const later = await cinema({action: "set_list", token: aliceToken, device_id: "phone-1", kind: "later", key: "imdb:tt100", value: true, item: {title: "Movie One", server_id: "lib", path: "/movies/one.mkv"}});
  assert.equal(later.revision, 7);
  const completed = await cinema({action: "update_progress", token: aliceToken, device_id: "tv-1", entries: [
    {key: "imdb:tt100", time: 97, duration: 100, title: "Movie One", server_id: "lib", path: "/movies/one.mkv", year: 2024},
  ]});
  assert.equal(completed.revision, 9);
  assert.equal(completed.progress.length, 1);
  assert.equal(completed.progress[0].key, "imdb:tt100");
  assert.equal(completed.progress[0].removed, true);
  assert.equal(completed.progress[0].completed, true);
  assert.equal(completed.lists.length, 1);
  assert.equal(completed.lists[0].kind, "later");
  assert.equal(completed.lists[0].key, "imdb:tt100");
  assert.equal(completed.lists[0].removed, true);
  delta = await cinema({action: "sync", token: aliceToken, device: phone, since: 7});
  assert.equal(delta.revision, 9);
  assert.ok(delta.progress.some(row => row.key === "imdb:tt100" && row.removed === true));
  assert.ok(delta.lists.some(row => row.kind === "later" && row.key === "imdb:tt100" && row.removed === true));

  // completed: true 一次性完成：没有旧进度时不写进度墓碑，直接写 watched 并清 later。
  const laterThree = await cinema({action: "set_list", token: aliceToken, device_id: "phone-1", kind: "later", key: "imdb:tt300", value: true, item: {title: "Movie Three"}});
  assert.equal(laterThree.revision, 10);
  const forced = await cinema({action: "update_progress", token: aliceToken, device_id: "phone-1", entries: [
    {key: "imdb:tt300", time: 1, duration: 100, completed: true, title: "Movie Three"},
  ]});
  assert.equal(forced.revision, 12);
  assert.deepEqual(forced.progress, []);
  assert.equal(forced.lists.length, 2);
  assert.equal(forced.lists[0].kind, "watched");
  assert.equal(forced.lists[0].key, "imdb:tt300");
  assert.equal(forced.lists[0].removed, false);
  assert.equal(forced.lists[1].kind, "later");
  assert.equal(forced.lists[1].removed, true);

  // time < 3 清除旧进度，且不产生 watched。
  const activeFour = await cinema({action: "update_progress", token: aliceToken, device_id: "phone-1", entries: [
    {key: "imdb:tt400", time: 10, duration: 100, title: "Movie Four"},
  ]});
  assert.equal(activeFour.revision, 14);
  assert.equal(activeFour.lists.length, 1);
  assert.equal(activeFour.lists[0].kind, "watched");
  const cleared = await cinema({action: "update_progress", token: aliceToken, device_id: "phone-1", entries: [
    {key: "imdb:tt400", time: 2, duration: 100},
  ]});
  assert.equal(cleared.revision, 15);
  assert.equal(cleared.progress.length, 1);
  assert.equal(cleared.progress[0].removed, true);
  assert.equal(cleared.progress[0].completed, false);
  assert.deepEqual(cleared.lists, []);

  // 留一条有效的“继续观看”供 reset 验证。
  const activeFive = await cinema({action: "update_progress", token: aliceToken, device_id: "phone-1", entries: [
    {key: "imdb:tt500", time: 20, duration: 100, title: "Movie Five", server_id: "lib", path: "/movies/five.mkv"},
  ]});
  assert.equal(activeFive.revision, 17);
  assert.equal(activeFive.progress[0].removed, false);

  // since 超过服务端 revision → reset + 当前有效数据（不含墓碑）。
  const reset = await cinema({action: "sync", token: aliceToken, device: tv, since: 999});
  assert.equal(reset.reset, true);
  assert.equal(reset.revision, 17);
  assert.equal(reset.progress.length, 1);
  assert.equal(reset.progress[0].key, "imdb:tt500");
  assert.ok(reset.progress.every(row => row.removed === false));
  const watched = reset.lists.filter(row => row.kind === "watched");
  assert.equal(watched.length, 5);
  assert.ok(reset.lists.every(row => row.removed === false));
  assert.equal(reset.profile.id, aliceId);
  // since == revision：无变化。
  const current = await cinema({action: "sync", token: aliceToken, device: tv, since: 17});
  assert.equal(current.reset, false);
  assert.equal(current.revision, 17);
  assert.deepEqual(current.progress, []);
  assert.deepEqual(current.lists, []);
  // 不带 since 同样是 reset。
  const withoutSince = await cinema({action: "sync", token: aliceToken, device: tv});
  assert.equal(withoutSince.reset, true);
  assert.equal(withoutSince.revision, 17);
  // 心跳/同步设备更新不改变 revision。
  await cinema({action: "heartbeat", token: aliceToken, device: tv});
  assert.equal((await cinema({action: "sync", token: aliceToken, device: tv, since: 17})).revision, 17);

  // sync 只返回当前档案的数据；Carol 的档案是空的。
  {
    const carolDevice = device("carol-phone", "iphone", "Carol iPhone");
    const carolFirst = await cinema({action: "sync", token: carolToken, device: carolDevice});
    assert.equal(carolFirst.profile.id, carolId);
    assert.equal(carolFirst.revision, 0);
    assert.equal(carolFirst.reset, true);
    assert.deepEqual(carolFirst.progress, []);
    assert.deepEqual(carolFirst.lists, []);
    const carolUpdate = await cinema({action: "update_progress", token: carolToken, device_id: "carol-phone", entries: [
      {key: "imdb:tt100", time: 50, duration: 100, title: "Carol One", server_id: "lib-c", path: "/c.mkv"},
    ]});
    assert.equal(carolUpdate.revision, 2);
    const carolFavorite = await cinema({action: "set_list", token: carolToken, device_id: "carol-phone", kind: "favorites", key: "imdb:tt100", value: true, item: {title: "Carol One"}});
    assert.equal(carolFavorite.revision, 3);
    // Alice 的记录不受影响。
    const aliceAfterCarol = await cinema({action: "sync", token: aliceToken, device: tv, since: 17});
    assert.equal(aliceAfterCarol.revision, 17);
    assert.deepEqual(aliceAfterCarol.progress, []);
    assert.deepEqual(aliceAfterCarol.lists, []);
    const aliceReset = await cinema({action: "sync", token: aliceToken, device: tv, since: 999});
    assert.equal(aliceReset.progress.length, 1);
    assert.equal(aliceReset.progress[0].title, "Movie Five");
    assert.equal(aliceReset.progress[0].server_id, "lib");
    assert.ok(aliceReset.lists.every(row => row.item.title !== "Carol One"));
  }

  // ---------- 遥控：心跳、在线设备、指令轮询、确认、过期名额 ----------
  const beat = await cinema({action: "heartbeat", token: aliceToken, device: tv, state: {
    key: "imdb:tt500", title: "Movie Five", server_id: "lib", path: "/movies/five.mkv", time: 20, duration: 100, playing: true,
  }});
  assert.equal(beat.revision, 17);
  assert.deepEqual(beat.commands, []);
  assert.ok(beat.server_time > 0);
  await cinema({action: "heartbeat", token: aliceToken, device: phone});
  {
    const listed = await cinema({action: "devices", token: aliceToken});
    assert.ok(listed.server_time > 0);
    const ids = listed.devices.map(row => row.id).sort();
    assert.deepEqual(ids, ["phone-1", "tv-1"]);
    const tvRow = listed.devices.find(row => row.id === "tv-1");
    assert.equal(tvRow.name, "客厅 Apple TV");
    assert.equal(tvRow.kind, "tv");
    assert.equal(tvRow.online, true);
    assert.ok(tvRow.last_seen > 0);
    assert.equal(tvRow.state.title, "Movie Five");
    assert.equal(tvRow.state.playing, true);
    const phoneRow = listed.devices.find(row => row.id === "phone-1");
    assert.equal(phoneRow.kind, "iphone");
    assert.equal(phoneRow.online, true);
    assert.equal(phoneRow.state, null);
  }
  // state: null 与缺省 state 都清空快照（Apple TV 停止播放时两种写法都可能出现）。
  await cinema({action: "heartbeat", token: aliceToken, device: tv, state: null});
  {
    const listed = await cinema({action: "devices", token: aliceToken});
    assert.equal(listed.devices.find(row => row.id === "tv-1").state, null);
  }
  await cinema({action: "heartbeat", token: aliceToken, device: tv, state: {
    key: "imdb:tt500", title: "Movie Five", server_id: "lib", path: "/movies/five.mkv", time: 20, duration: 100, playing: true,
  }});
  // sync 只是刷新设备心跳时间，不改动已有快照。
  await cinema({action: "sync", token: aliceToken, device: tv, since: 17});
  {
    const listed = await cinema({action: "devices", token: aliceToken});
    assert.equal(listed.devices.find(row => row.id === "tv-1").state.playing, true);
  }
  await cinema({action: "heartbeat", token: aliceToken, device: tv});
  {
    const listed = await cinema({action: "devices", token: aliceToken});
    assert.equal(listed.devices.find(row => row.id === "tv-1").state, null);
  }
  await rejected({action: "heartbeat", token: aliceToken, device: tv, state: {key: "x"}}, /播放状态/);

  // 请求字段是 command，返回对象里的指令名是 action。
  const issued = await cinema({action: "command", token: aliceToken, device_id: "tv-1", command: "pause"});
  const pause = issued.command;
  assert.equal(pause.action, "pause");
  assert.equal(pause.value, undefined);
  assert.equal(pause.key, undefined);
  assert.match(pause.id, /^[0-9a-f]{32}$/);
  assert.equal(pause.expires_at - pause.created_at, 20000);
  assert.ok(pause.created_at > 0);

  // 缺 command 字段/未知指令/缺参数/非遥控目标。
  await rejected({action: "command", token: aliceToken, device_id: "tv-1", value: 10}, /请求格式无效/);
  await rejected({action: "command", token: aliceToken, device_id: "tv-1", command: "rewind"}, /不支持/);
  await rejected({action: "command", token: aliceToken, device_id: "tv-1", command: "seek"}, /value/);
  await rejected({action: "command", token: aliceToken, device_id: "tv-1", command: "seek", value: -1}, /非负/);
  await rejected({action: "command", token: aliceToken, device_id: "tv-1", command: "skip"}, /value/);
  await rejected({action: "command", token: aliceToken, device_id: "tv-1", command: "open"}, /key/);
  await rejected({action: "command", token: aliceToken, device_id: "tv-1", command: "open", key: "imdb:tt500", value: -5}, /非负/);
  await rejected({action: "command", token: aliceToken, device_id: "phone-1", command: "pause"}, /不支持遥控/);
  await rejected({action: "command", token: aliceToken, device_id: "missing", command: "pause"}, /设备当前离线/);
  await rejected({action: "command", token: carolToken, device_id: "tv-1", command: "pause"}, /设备当前离线/);

  // 心跳轮询：只返回本设备未确认、未过期的指令，按创建时间排序。
  const poll = await cinema({action: "heartbeat", token: aliceToken, device: tv});
  assert.equal(poll.commands.length, 1);
  assert.equal(poll.commands[0].id, pause.id);
  assert.equal(poll.commands[0].action, "pause");
  assert.equal(poll.revision, 17);
  // ack 只对拥有该指令的档案 + 设备生效；返回本次确认的条数。
  assert.equal((await cinema({action: "ack", token: carolToken, device_id: "tv-1", ids: [pause.id]})).acked, 0);
  assert.equal((await cinema({action: "ack", token: aliceToken, device_id: "phone-1", ids: [pause.id]})).acked, 0);
  assert.equal((await cinema({action: "ack", token: aliceToken, device_id: "tv-1", ids: []})).acked, 0);
  assert.equal((await cinema({action: "ack", token: aliceToken, device_id: "tv-1", ids: [pause.id, pause.id, "nope"]})).acked, 1);
  assert.equal((await cinema({action: "ack", token: aliceToken, device_id: "tv-1", ids: [pause.id]})).acked, 0);
  assert.deepEqual((await cinema({action: "heartbeat", token: aliceToken, device: tv})).commands, []);

  // 多种指令与参数回显；open 的 value 默认 0。
  for (const payload of [
    {command: "toggle"},
    {command: "seek", value: 42},
    {command: "skip", value: -5},
    {command: "open", key: "imdb:tt500", value: 12.5, title: "Movie Five", server_id: "lib", path: "/movies/five.mkv"},
    {command: "play"},
    {command: "stop"},
    {command: "open", key: "imdb:tt500"},
  ]) {
    const result = await cinema({action: "command", token: aliceToken, device_id: "tv-1", ...payload});
    assert.equal(result.command.action, payload.command);
  }
  const many = await cinema({action: "heartbeat", token: aliceToken, device: tv});
  assert.deepEqual(many.commands.map(row => row.action), ["toggle", "seek", "skip", "open", "play", "stop", "open"]);
  assert.equal(many.commands[1].value, 42);
  assert.equal(many.commands[2].value, -5);
  assert.equal(many.commands[3].key, "imdb:tt500");
  assert.equal(many.commands[3].value, 12.5);
  assert.equal(many.commands[3].title, "Movie Five");
  assert.equal(many.commands[3].server_id, "lib");
  assert.equal(many.commands[3].path, "/movies/five.mkv");
  assert.equal(many.commands[6].key, "imdb:tt500");
  assert.equal(many.commands[6].value, 0);
  assert.equal((await cinema({action: "ack", token: aliceToken, device_id: "tv-1", ids: many.commands.map(row => row.id)})).acked, 7);
  assert.deepEqual((await cinema({action: "heartbeat", token: aliceToken, device: tv})).commands, []);

  // 每台设备最多 24 条未确认指令。
  await cinema({action: "heartbeat", token: aliceToken, device: tv});
  for (let i = 0; i < 24; i++) {
    await cinema({action: "command", token: aliceToken, device_id: "tv-1", command: "play"});
  }
  await rejected({action: "command", token: aliceToken, device_id: "tv-1", command: "play"}, /24/);
  const capped = await cinema({action: "heartbeat", token: aliceToken, device: tv});
  assert.equal(capped.commands.length, 24);
  assert.equal((await cinema({action: "ack", token: aliceToken, device_id: "tv-1", ids: [capped.commands[0].id]})).acked, 1);
  await cinema({action: "command", token: aliceToken, device_id: "tv-1", command: "play"});
  await rejected({action: "command", token: aliceToken, device_id: "tv-1", command: "play"}, /24/);

  // 设备离线后不允许遥控；remove_device 清掉设备与它的指令，重新心跳后恢复。
  assert.deepEqual(await cinema({action: "remove_device", token: aliceToken, device_id: "tv-1"}), {removed: true});
  assert.deepEqual(await cinema({action: "remove_device", token: aliceToken, device_id: "tv-1"}), {removed: true});
  await rejected({action: "command", token: aliceToken, device_id: "tv-1", command: "pause"}, /设备当前离线/);
  {
    const listed = await cinema({action: "devices", token: aliceToken});
    assert.ok(listed.devices.every(row => row.id !== "tv-1"));
    assert.ok(listed.devices.every(row => row.id !== "carol-phone"));
  }
  const rebeat = await cinema({action: "heartbeat", token: aliceToken, device: tv});
  assert.deepEqual(rebeat.commands, []);

  // ---------- 参数校验与批量上限 ----------
  await rejected({action: "update_progress", token: aliceToken, device_id: "tv-1", entries: Array.from({length: 51}, (_, i) => ({key: "bulk-" + i, time: 10, duration: 100}))}, /50/);
  await rejected({action: "update_progress", token: aliceToken, device_id: "tv-1", entries: [{key: "bad", time: 1, duration: 0}]}, /duration/);
  await rejected({action: "update_progress", token: aliceToken, device_id: "tv-1", entries: [{key: "bad", time: 1}]}, /duration/);
  await rejected({action: "update_progress", token: aliceToken, device_id: "tv-1", entries: [{key: "", time: 1, duration: 10}]}, /内容键/);
  await rejected({action: "set_list", token: aliceToken, device_id: "tv-1", kind: "liked", key: "k", value: true}, /片单类型/);
  await rejected({action: "set_list", token: aliceToken, device_id: "tv-1", kind: "favorites", key: "k", value: "yes"}, /请求格式无效/);
  await rejected({action: "sync", token: aliceToken, device: {id: "tv-2", name: "TV", kind: "watch"}}, /设备类型/);
  // 整批原子：含非法条目的请求不会写入合法条目。
  const beforeAtomic = (await cinema({action: "sync", token: aliceToken, device: tv, since: 999})).revision;
  await rejected({action: "update_progress", token: aliceToken, device_id: "tv-1", entries: [
    {key: "atomic-ok", time: 10, duration: 100},
    {key: "atomic-bad", time: 10, duration: 0},
  ]}, /duration/);
  const atomic = await cinema({action: "sync", token: aliceToken, device: tv, since: 999});
  assert.equal(atomic.revision, beforeAtomic);
  assert.ok(atomic.progress.every(row => row.key !== "atomic-ok"));
  // 无效/过期令牌。
  await rejected({action: "devices", token: "00".repeat(32)}, /令牌/);
  await rejected({action: "sync", token: "bad", device: tv}, /令牌/);

  // ---------- 档案上限 12、删除档案清理子表并撤销令牌 ----------
  {
    const {profiles} = await cinema({action: "list_profiles"});
    for (let i = profiles.length; i < 12; i++) {
      await cinema({action: "create_profile", name: "Extra " + i});
    }
    await rejected({action: "create_profile", name: "Too Many"}, /12/);
    assert.equal((await cinema({action: "list_profiles"})).profiles.length, 12);
  }
  assert.deepEqual(await cinema({action: "delete_profile", token: carolToken}), {deleted: true});
  await rejected({action: "devices", token: carolToken}, /令牌/);
  await rejected({action: "unlock_profile", id: carolId}, /不存在/);
  {
    const {profiles} = await cinema({action: "list_profiles"});
    assert.ok(profiles.every(row => row.id !== carolId));
    assert.equal(profiles.length, 11);
    const aliceRow = profiles.find(row => row.id === aliceId);
    assert.equal(aliceRow.name, "Alice");
    const bobRow = profiles.find(row => row.id === bobId);
    assert.equal(bobRow.has_pin, true);
  }
  // 删除 Carol 后 Alice 的数据仍然完整。
  {
    const final = await cinema({action: "sync", token: aliceToken, device: tv, since: 999});
    assert.equal(final.revision, 17);
    assert.equal(final.progress.length, 1);
    assert.equal(final.progress[0].key, "imdb:tt500");
  }

  console.log("PASS: cinema profiles/PIN lockout/token revocation, incremental sync with tombstones and reset, progress completion and list side effects, favorites, profile isolation, remote command poll/ack/limits/offline, validation");
} finally {
  if (child && child.exitCode === null) {
    const stopped = once(child, "exit");
    child.kill();
    await stopped;
  }
  await rm(dir, {recursive: true, force: true});
}
