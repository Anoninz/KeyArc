"use strict";

const { readFileSync } = require("node:fs");
const { resolve } = require("node:path");
const { runInNewContext } = require("node:vm");
const assert = require("node:assert/strict");
const layout = require("../Resources/layout.js");

const root = resolve(__dirname, "..");
const bridge = readFileSync(resolve(root, "Resources/bridge.js"), "utf8");
const page = readFileSync(resolve(root, "Resources/rules-editor.html"), "utf8");
assert.match(page, /<script src="bridge\.js"><\/script>/);
assert.match(page, /window\.keyArcNative\.acceptsState\(state, appState\)/);
for (const script of page.matchAll(/<script>([\s\S]*?)<\/script>/g)) {
  new (require("node:vm").Script)(script[1]);
}

(async () => {
  const wk = {
    addEventListener() {},
    webkit: { messageHandlers: { keyboardRules: { postMessage: ({ action }) => {
      if (action === "bad") return Promise.reject(new Error("WK error"));
      return Promise.resolve({ serial: 1, action });
    } } } },
  };
  runInNewContext(bridge, { window: wk });
  assert.equal((await wk.keyArcNative.request({ action: "kvm.state" })).serial, 1);
  await assert.rejects(wk.keyArcNative.request({ action: "bad" }), /WK error/);

  const sent = [];
  const timers = new Map();
  let serial = 0;
  let listener;
  let hidden;
  let version = 0;
  const window = {
    chrome: { webview: {
      postMessage: (msg) => sent.push(msg),
      addEventListener: (_, callback) => { listener = callback; },
    } },
    addEventListener: (_, callback) => { hidden = callback; },
    showAppState(state) {
      if (!this.keyArcNative.acceptsState(state, { serial })) return;
      serial = state.serial;
    },
  };
  runInNewContext(bridge, {
    window,
    setTimeout(callback) { const id = ++version; timers.set(id, callback); return id; },
    clearTimeout: (id) => timers.delete(id),
  });
  const send = (data) => listener({ data });
  const first = window.keyArcNative.request({ action: "kvm.pair", target: "localhost" });
  const second = window.keyArcNative.request({ action: "kvm.doctor" });
  assert.equal(sent[0].args.target, "localhost");
  send({ kind: "reply", id: sent[1].id, ok: true, state: { serial: 5 } });
  send({ kind: "reply", id: sent[0].id, ok: false, error: "Pair denied" });
  window.showAppState(await second);
  await assert.rejects(first, /Pair denied/);
  send({ kind: "state", state: { serial: 4 } });
  assert.equal(serial, 5);
  send({ kind: "state", state: { serial: 6 } });
  assert.equal(serial, 6);
  const topology = { remoteNodes: [], links: [] };
  const saved = window.keyArcNative.request(layout.saveRequest(12, topology));
  const saveEnvelope = sent.at(-1);
  assert.equal(saveEnvelope.action, "kvm.saveLayout");
  assert.equal(saveEnvelope.args.configRevision, 12);
  assert.deepEqual(JSON.parse(JSON.stringify(saveEnvelope.args.topology)), topology);
  send({ kind: "reply", id: saveEnvelope.id, ok: true, state: { serial: 7 } });
  assert.equal((await saved).serial, 7);
  const lost = window.keyArcNative.request({ action: "kvm.state" });
  timers.values().next().value();
  await assert.rejects(lost, /timed out/);
  const reload = window.keyArcNative.request({ action: "state" });
  hidden();
  await assert.rejects(reload, /closed or reloaded/);
  console.log("PASS WK and WebView2 request, error, reload, timeout and serial contract");
})().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});

assert.match(page, /<script src="layout\.js"><\/script>/);
const mac = { id: "display:mac", rect: [0, 0, 2560, 1440] };
const winSize = layout.dimensions({ logicalWidth: 1920, logicalHeight: 1080, physicalWidth: 3840, physicalHeight: 2160, scalePercent: 200 });
assert.deepEqual(winSize, [1920, 1080]);
assert.equal(winSize[0] / mac.rect[2], 0.75);
assert.deepEqual(layout.dimensions(null), [1600, 900]);
const win = { id: "peer:windows", rect: layout.dock([0, 0, ...winSize], mac.rect, "right", 0.5), remote: true };
assert.deepEqual(win.rect, [2560, 180, 1920, 1080]);
assert.deepEqual(layout.snap([2565, 180, ...winSize], [mac], 10), win.rect);
assert.deepEqual(layout.snap([-1, -1081, ...winSize], [mac], 10), [0, -1080, ...winSize]);
const config = layout.buildLayout([mac, win]);
assert.equal(config.links.length, 1);
assert.deepEqual(config.links[0].fromSpan, [9284, 56251]);
assert.equal(config.links[0].toSide, "left");
assert.deepEqual(layout.saveRequest(9, config), { action: "kvm.saveLayout", configRevision: 9, topology: config });
assert.equal(layout.buildLayout([mac, { ...win, rect: [2000, 180, ...winSize] }]).error, "屏幕不能重叠");
assert.equal(layout.buildLayout([mac, { ...win, rect: [2800, 180, ...winSize] }]).error, "每台受控设备都需要连接到主控");
const halfArranged = layout.buildLayout([mac, win, { ...win, id: "peer:another", rect: [6000, 180, ...winSize] }]);
assert.equal(halfArranged.error, "每台受控设备都需要连接到主控");
assert.equal(halfArranged.links.length, 1);
console.log("PASS logical screen sizing, snapping, seams, overlap and saveLayout contract");

assert.doesNotMatch(page, /\.innerHTML\s*=/, "The editor never assigns innerHTML");
assert.match(page, /id="kvm-guide-card" class="settings-card kvm-guide"/);
assert.match(page, /id="sharing-badge" class="nav-badge" hidden/);
assert.match(page, /function drawKVMGuide\(/);
assert.match(page, /function kvmGuideStep\(/);
assert.match(page, /drawKVMGuide\(kvm, cfg\);/);
const english = JSON.parse(readFileSync(resolve(root, "Resources/en.json"), "utf8"));
const copy = [...new Set([...page.matchAll(/\bt\(\s*"([^"]*[一-鿿][^"]*)"/g)].map((match) => match[1]))];
assert.ok(copy.length > 100, "The editor keeps its authored copy translated");
const untranslated = copy.filter((source) => !(source in english));
assert.deepEqual(untranslated, [], `Missing English copy: ${untranslated.join(" | ")}`);
for (const source of ["设备共享尚未开启，开启后将自动搜索同一局域网内已开启共享的设备。",
  "正在搜索同一局域网内已开启“设备共享”的设备……若未出现，请确认对方也已开启共享且允许本地网络/专用网络防火墙，或直接用下方手动 IP 配对。",
  "打开输入权限引导", "需要处理", "待配对", "初始化准备", "初始化完成"]) {
  assert.ok(english[source], `The setup guide translation exists: ${source}`);
}
console.log("PASS setup guide markup, scenario copy, and complete English translations");
