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
const allowlist = readFileSync(resolve(root, "windows/src/ui.rs"), "utf8");
for (const name of ["rules","mouse","sharing","settings","about"]) {
  assert.ok(page.includes('id="' + name + '-page"'));
}
for (const action of ["save", "moveRule", "saveGesture", "setMouseGestures", "setGestureOverlay", "setReverseMouseScroll", "setShortcutRecording", "addExcludedApp", "listRunningApps", "chooseFolder", "setMenuBarVisible", "importRules", "importGestures"]) {
  assert.ok(page.includes('"' + action + '"') && allowlist.includes('"' + action + '"'), action);
}
console.log("PASS settings page markup and Windows action whitelist");
const english = JSON.parse(readFileSync(resolve(root, "Resources/en.json"), "utf8"));

(async () => {
  const source = readFileSync(resolve(root, "Resources/layout.js"), "utf8");
  assert.doesNotMatch(source, /innerHTML/);
  for (const [, label] of source.matchAll(/"([^"\n]*[一-鿿][^"\n]*)"/g)) assert.ok(english[label], label);
  const element = () => ({
    clientWidth: 600, clientHeight: 230, dataset: {}, style: {},
    addEventListener(type, callback) { this[type] = callback; },
    append() {}, replaceChildren() {}, setAttribute() {}, querySelectorAll() { return []; },
  });
  const context = { document: { activeElement: null, createElement: element }, ResizeObserver: class { observe() {} } };
  runInNewContext(source, context);
  const elements = {};
  const section = { querySelector(id) { return elements[id] ??= element(); } };
  const book = { id: "peer:book", rect: [480, 1440, 1600, 900], remote: true };
  let state = {
    configRevision: 12, role: "controller",
    config: { schemaVersion: 2, edge: { side: "left" }, topology: layout.buildLayout([mac, book]) },
    displays: [{ id: "mac", rect: mac.rect, primary: true }],
    devices: { trusted: { book: { displayName: "MacBook", outboundControl: true } } },
    deviceStates: {},
  };
  const sent = [];
  const view = context.keyArcLayout.create(section, s => s, async message => {
    sent.push(message);
    return { kvm: { ...state, configRevision: 13, config: { ...state.config, topology: message.topology } } };
  }, next => { state = next.kvm; view.update(state, "zh"); });
  const save = elements["#layout-save"], status = elements["#layout-status"];
  view.update(state, "zh");
  assert.equal(save.disabled, true);
  state.devices.trusted.windows = { displayName: "Windows", outboundControl: true };
  view.update(state, "zh");
  assert.match(status.textContent, /新配对设备/);
  assert.equal(status.dataset.pending, "true");
  assert.equal(save.disabled, false);
  state.deviceStates.windows = { session: "ready", peerScreen: { logicalWidth: 1920, logicalHeight: 1080 } };
  view.update(state, "zh");
  await save.click();
  assert.equal(sent.length, 1);
  assert.equal(sent[0].action, "kvm.saveLayout");
  assert.equal(sent[0].configRevision, 12);
  assert.equal(sent[0].topology.remoteNodes.length, 2);
  const links = sent[0].topology.links;
  assert.deepEqual(Object.fromEntries(links.map(l => [l.fromSide, l.to])), { left: "peer:windows", bottom: "peer:book" });
  assert.equal(status.dataset.pending, "false");
  assert.equal(save.disabled, true);
  links.reverse();
  view.update(state, "zh");
  assert.equal(save.disabled, true);
  state.config.edge.cornerDp = 40;
  view.update(state, "zh");
  assert.equal(save.disabled, false);
  assert.match(status.textContent, /排布尚未生效/);
})().catch(error => { console.error(error); process.exitCode = 1; });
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

// Exercise the actual editor with a minimal DOM and a native bridge that records requests.
function loadEditor() {
  const elements = new Map();
  const element = () => ({
    dataset: {}, children: [], textContent: "", hidden: false, ownerDocument: {},
    addEventListener() {}, append() {}, replaceChildren() {}, focus() {}, scrollIntoView() {},
    getAttribute(name) { return this[name]; }, setAttribute(name, value) { this[name] = value; },
    removeAttribute(name) { delete this[name]; }, querySelector: element, insertRow: element, insertCell: element,
  });
  const get = selector => {
    if (!elements.has(selector)) elements.set(selector, { ...element(), id: selector.slice(1) });
    return elements.get(selector);
  };
  const nav = [];
  for (const [tag] of page.matchAll(/<(?:button|section)\b[^>]*>/g)) {
    const id = tag.match(/\bid="([^"]+)"/)?.[1];
    const name = tag.match(/data-page="([^"]+)"/)?.[1];
    if (!id && !name) continue;
    const node = get(id ? "#" + id : "nav-" + name);
    node.hidden = /\shidden\b/.test(tag);
    if (name) { node.dataset.page = name; nav.push(node); }
  }
  const document = {
    createTreeWalker: () => ({ nextNode: () => false }), createElement: element,
    querySelector: get, querySelectorAll: selector => selector === ".nav-button" ? nav : [],
    addEventListener() {},
  };
  const requests = [];
  const window = {
    addEventListener() {}, keyArcSharing: require("../Resources/sharing.js"),
    keyArcLayout: { create: () => ({ update() {} }) },
    webkit: { messageHandlers: { keyboardRules: { postMessage: body => { requests.push(body); } } } },
  };
  const context = { document, window, NodeFilter: { SHOW_TEXT: 4 }, Option: class {}, ResizeObserver: class { observe() {} } };
  runInNewContext(bridge, context);
  for (const [, source] of page.matchAll(/<script>([\s\S]*?)<\/script>/g)) runInNewContext(source, context);
  return { get, window, requests, sharingStatus: context.sharingStatus };
}

const { sharingStatus } = loadEditor();

(async () => {
  const local = ["rules", "mouse", "settings", "about"];
  for (const pages of [undefined, local, [...local, "sharing"]]) {
    const { get, window, requests } = loadEditor();
    const visible = pages?.includes("sharing") ?? false;
    const nav = get("nav-sharing"), status = get("#sharing-status"), summary = get("#status-summary");
    for (const node of [nav, status, get("#sharing-page")]) assert.equal(node.hidden, true, "Hidden before state arrives");
    await new Promise(setImmediate);
    assert.deepEqual(requests.map(r => r.action), ["state"]);
    status.textContent = "设备共享";
    const state = {
      serial: 1, page: "sharing", capabilities: { pages },
      kvm: { platform: "windows", config: { enabled: true, schemaVersion: 2 }, pendingPair: { incoming: true } },
      settings: { mouseScrollState: "paused", mouseGestureState: "paused" }, remapping: { state: "active" },
      rules: { rules: [] }, gestures: { entries: [] }, updates: {}, permission: {},
    };
    window.showAppState(state);
    assert.equal(nav.hidden, !visible);
    assert.equal(status.hidden, !visible);
    assert.equal(get("#sharing-page").hidden, !visible);
    assert.equal(get("#settings-page").hidden, visible);
    assert.equal(get("#permission").hidden, true, "Windows platform survives disabled sharing");
    assert.equal(summary.dataset.state, visible ? "listener" : "active");
    assert.equal(summary.title.includes("设备共享"), visible);
    assert.equal(summary["aria-label"].includes("设备共享"), visible);
    assert.equal(Boolean(get("#kvm-allow").onclick), visible, "Pairing actions require sharing");
    window.showAppState({ ...state, serial: 2, page: "mouse", kvm: { ...state.kvm, platform: "macos" } });
    assert.equal(get("#screen-sharing-exclusion-hint").hidden, false);
    assert.equal(get("#mouse-page").hidden, false);
    if (!visible) {
      nav.onclick();
      await status.onclick();
    }
    await get("#kvm-doctor").onclick();
    await new Promise(setImmediate);
    assert.deepEqual(requests.map(r => r.action), visible ? ["state", "kvm.doctor"] : ["state"]);
    await summary.onclick();
    assert.equal(requests.at(-1).action, "navigate");
    assert.equal(requests.at(-1).page, visible ? "sharing" : "rules");
  }
  console.log("PASS sharing capabilities, initial visibility, restored page, status summary and native requests");
})().catch(error => { console.error(error); process.exitCode = 1; });

const enabled = { config: { enabled: true } };
for (const [kvm, state, label] of [
  [{}, "paused", "未开启"], [enabled, "standby", "待命"],
  [{ ...enabled, deviceStates: { win: { session: "ready" } } }, "active", "已连接在线"],
  [{ ...enabled, needsPermission: true }, "listener", "需要处理"],
]) {
  assert.deepEqual([...sharingStatus(kvm)], [state, label]);
  assert.ok(english[label]);
}
assert.match(page, /!windows && Boolean\(kvm.diagnostics\?\.universalControlActive/);
assert.ok(english["打开显示器设置"]);
console.log("PASS sharing sidebar states and Universal Control guidance");

const sharingSource = readFileSync(resolve(root, "Resources/sharing.js"), "utf8");
const sharing = require("../Resources/sharing.js");
const sharingMarkup = page.slice(page.indexOf('id="sharing-page"'), page.indexOf('id="settings-page"'));
assert.match(page, /<script src="sharing\.js"><\/script>/);
assert.doesNotMatch(page + sharingSource + readFileSync(resolve(root, "Resources/layout.js"), "utf8"), /innerHTML/);
assert.doesNotMatch(sharingMarkup, /layout-(dock|align|side|target)|已信任设备|切换设置/);
assert.equal(english["已配对设备"], "Paired Devices");
assert.ok(sharingMarkup.indexOf('id="kvm-edge-enabled"') < sharingMarkup.indexOf('id="kvm-trusted"'));
assert.match(page, /row\.control\.textContent = state\?\.active \? t\("拉回本机"\) : t\("切到此设备"\)/);
assert.match(page, /picker\.hidden = displays\.length <= 1/);
assert.match(page, /display\.displayName \|\| t\("显示器 \{0\}"/);
assert.match(page, /row\.caption\.textContent = t\("切到此设备快捷键"\)/);
for (const [, source] of [...sharingSource.matchAll(/\bt\("([^"]+)"\)/g),
  ...sharingMarkup.matchAll(/(?:>|aria-label=")([^<>"\n]*[一-鿿][^<>"\n]*)(?=<|")/g)]) {
  assert.ok(english[source.trim()], "Missing sharing translation: " + source);
}
const escapeKey = { mods: ["control", "option", "command"], hid: 41 };
assert.equal(sharing.format(escapeKey, "macos"), "⌃⌥⌘⎋");
assert.equal(sharing.format(escapeKey, "windows"), "Ctrl + Alt + Win + Esc");
assert.equal(sharing.format({ mods: ["control", "option", "shift"], hid: 41 }, "windows"), "Ctrl + Alt + Shift + Esc");
for (const [hid, label] of [[40, "↩"], [42, "⌫"], [43, "⇥"], [44, "␣"], [69, "F12"], [80, "←"], [255, "?"]]) {
  assert.equal(sharing.format({ mods: ["control"], hid }, "macos"), "⌃" + label);
}
assert.equal(sharing.format({ mods: ["control", "option"], hid: 69 }, "windows"), "Ctrl + Alt + F12");

(async () => {
  const document = new EventTarget();
  const window = new EventTarget();
  const context = { document, window, setTimeout, clearTimeout };
  runInNewContext(sharingSource, context);
  const button = Object.assign(new EventTarget(), {
    textContent: "录制", focus() { document.activeElement = this; }, setAttribute() {},
  });
  const field = { ownerDocument: document, dataset: {}, value: "draft" };
  document.activeElement = field;
  for (let i = 0; i < 4; i++) sharing.syncField(field, "old");
  assert.equal(document.activeElement, field);
  assert.equal(field.value, "draft");
  field.dataset.dirty = "1";
  const requests = [], errors = [], saves = [];
  const recorder = context.keyArcSharing.createRecorder({
    t: (s) => s, current: () => ({ platform: "macos", config: { hotkeys: { return: escapeKey } } }),
    request: async (message) => requests.push(message.enabled),
    feedback: (s) => errors.push(s), save: (target, binding) => saves.push([target, binding.hid]),
  });
  const press = (code, flags = {}) => document.dispatchEvent(Object.assign(new Event("keydown"), { code, ...flags }));
  await recorder.start(button, "peer");
  for (let i = 0; i < 4; i++) sharing.syncField(field, "old");
  assert.equal(field.value, "draft");
  assert.equal(document.activeElement, button);
  press("KeyA");
  press("Escape", { ctrlKey: true, altKey: true, metaKey: true });
  assert.equal(errors.length, 2);
  assert.equal(recorder.active(), button);
  press("Escape", { ctrlKey: true });
  assert.deepEqual(saves, [["peer", 41]]);
  await recorder.start(button, "return");
  window.dispatchEvent(new Event("blur"));
  assert.equal(recorder.active(), undefined);
  assert.deepEqual(requests, [true, false, true, false]);
  assert.equal(button.textContent, "录制");
  console.log("PASS shortcut symbols, recording, conflict, focus and draft preservation");
})().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
