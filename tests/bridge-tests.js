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
assert.match(page, /\.output \{[^}]*grid-template-columns: minmax\(0, 1fr\);/);
assert.match(page, /\.output-toolbar \{[^}]*display: flex;[^}]*flex-wrap: wrap;/);
for (const prefix of ["", "mouse-rule-", "gesture-"]) {
  assert.match(page, new RegExp(
    `<div class="output-toolbar">\\s*<select id="${prefix}kind"[^>]*>[\\s\\S]*?</select>\\s*` +
    `<div id="${prefix}output-recording"></div>\\s*<select id="${prefix}media"[^>]*></select>\\s*</div>\\s*` +
    `<div id="${prefix}to" class="key-controls"></div>`
  ));
}
assert.match(page, /id="kvm-guide-card" class="settings-card kvm-guide"/);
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
    clientWidth: 600, clientHeight: 230, dataset: {}, style: {}, children: [],
    addEventListener(type, callback) { this[type] = callback; },
    append(...nodes) { this.children.push(...nodes); }, replaceChildren() { this.children = []; },
    setAttribute() {}, querySelectorAll() { return []; }, focus() {},
    setPointerCapture() {}, hasPointerCapture() { return true; }, releasePointerCapture() { this.released = true; },
  });
  const context = { document: { activeElement: null, createElement: element }, ResizeObserver: class { observe() {} } };
  runInNewContext(source, context);
  const elements = {};
  const section = { querySelector(id) { return elements[id] ??= element(); } };
  const screen = { id: "peer:book", rect: [480, 1440, 1600, 900], remote: true };
  const spare = { id: "peer:spare", rect: [-1600, 200, 1600, 900], remote: true };
  let newest = {
    serial: 1,
    kvm: {
      configRevision: 12, role: "controller",
      config: { schemaVersion: 2, topology: layout.buildLayout([mac, screen, spare]) },
      displays: [{ id: "mac", rect: mac.rect, primary: true }],
      devices: { trusted: { book: { displayName: "MacBook", outboundControl: false }, spare: { displayName: "Spare", enabled: false } } },
      deviceStates: {},
    },
  };
  const sent = [];
  const saves = [];
  let visible = true;
  const view = context.keyArcLayout.create(section, key => key, message => {
    sent.push(message);
    if (message.action === "kvm.state") return Promise.resolve(newest);
    return new Promise((resolve, reject) => saves.push({ resolve, reject }));
  }, next => {
    if (next.serial < newest.serial) return;
    newest = next;
    view.update(next.kvm, "zh", visible);
  });
  const stage = elements["#layout-stage"];
  const status = elements["#layout-status"];
  const retry = elements["#layout-retry"];
  const card = () => stage.children.find(node => node.title?.startsWith("MacBook"));
  const down = button => button.pointerdown({ button: 0, pointerId: 1, clientX: 50, clientY: 50 });
  const move = button => button.pointermove({ pointerId: 1, clientX: 77, clientY: 50 });
  const up = button => button.pointerup({ type: "pointerup", pointerId: 1 });
  const nudge = button => button.keydown({ key: "ArrowRight", shiftKey: true, preventDefault() {} });
  const release = button => button.keyup({ key: "ArrowRight" });
  const settle = () => new Promise(setImmediate);
  const rect = message => [...message.topology.remoteNodes.find(node => node.id === "peer:book").rect];
  const authoritative = (revision, topology, serial = newest.serial + 1) => ({
    serial,
    kvm: { ...newest.kvm, configRevision: revision, config: { ...newest.kvm.config, topology } },
  });
  view.update(newest.kvm, "zh");
  assert.equal(view.closeReady(), true, "An untouched layout can close");
  const disabled = stage.children.find(node => node.title?.startsWith("Spare"));
  assert.equal(disabled.dataset.disabled, "true");
  assert.equal(disabled.children.at(-1).textContent, "已停用");
  let button = card();
  down(button);
  move(button);
  assert.equal(sent.length, 0, "Dragging starts no write until release");
  assert.equal(view.closeReady(), true, "An unfinished drag can close");
  up(button);
  assert.equal(view.closeReady(), false, "An in-flight save delays closing");
  assert.equal(sent.length, 1);
  const first = sent[0];
  assert.equal(first.configRevision, 12);
  assert.ok(first.topology.remoteNodes.some(node => node.id === "peer:spare"), "Disabled devices keep their layout");
  button = card();
  const dx = 27 / (parseFloat(button.style.width) / screen.rect[2]);
  down(button);
  move(button);
  up(button);
  assert.equal(sent.length, 1, "A second drag queues behind the first request");
  button = card();
  nudge(button);
  assert.equal(sent.length, 1, "A nudge starts no write until keyup");
  release(button);
  const newer = authoritative(14, first.topology, 3);
  newest = newer;
  view.update(newer.kvm, "zh");
  const stale = authoritative(13, first.topology, 2);
  saves[0].resolve(stale);
  await settle();
  assert.equal(sent.length, 2);
  assert.equal(sent[1].configRevision, 14, "A stale completion cannot roll back pushed state");
  assert.deepEqual(rect(sent[1]), [Math.round(rect(first)[0] + dx) + 10, ...rect(first).slice(1)],
    "The queued drag and nudge survive the first completion");

  const peerEdit = first.topology.remoteNodes.map(node => ({
    id: node.id, rect: node.id === "peer:spare" ? [-1600, 225, 1600, 900] : [...node.rect], remote: true,
  }));
  const newerTopology = layout.buildLayout([mac, ...peerEdit]);
  // The native conflict refresh reports an unrelated peer's edit only.
  newest = authoritative(15, newerTopology);
  saves[1].reject(new Error("排布已在别处更新，请检查后重新保存。"));
  await settle();
  assert.equal(sent[2].action, "kvm.state");
  assert.equal(sent[3].configRevision, 15);
  assert.deepEqual(rect(sent[3]), rect(sent[1]));
  assert.deepEqual([...sent[3].topology.remoteNodes.find(node => node.id === "peer:spare").rect], [-1600, 225, 1600, 900]);
  saves[2].resolve(authoritative(16, sent[3].topology));
  await settle();
  assert.equal(status.dataset.pending, "false");

  button = card(); down(button); move(button);
  button.lostpointercapture({ type: "lostpointercapture", pointerId: 1 });
  assert.equal(sent.length, 4, "Lost pointer capture cancels the unfinished edit");
  button = card(); down(button); move(button);
  view.update({ ...newest.kvm, role: "receiver" }, "zh");
  assert.equal(button.released, true);
  assert.equal(section.hidden, true);
  view.update(newest.kvm, "zh");
  button = card(); nudge(button);
  view.update(newest.kvm, "zh", false);
  view.update(newest.kvm, "zh", true);
  button = card(); nudge(button); release(button);
  assert.equal(sent.length, 5, "A new gesture can save after role change and navigation");

  saves[3].reject(new Error("无法保存排布"));
  await settle();
  assert.equal(sent.at(-1).action, "kvm.state");
  assert.match(status.textContent, /无法保存排布/);
  assert.equal(retry.hidden, false);
  assert.equal(view.closeReady(), true, "A persistent failure retains its draft without keeping the editor open");
  retry.click();
  assert.equal(view.closeReady(), false, "Retrying delays closing only while work is pending");
  assert.equal(sent.at(-1).action, "kvm.saveLayout");
  saves[4].resolve(authoritative(17, sent.at(-1).topology));
  await settle();
  assert.equal(status.dataset.pending, "false");
  assert.equal(retry.hidden, true);
  assert.equal(view.closeReady(), true, "Closing is ready again after the retry completes");

  // The saved seams form a chain. B's first acknowledgement must not
  // re-anchor it to A's newer, still unsaved position.
  const desk = { id: mac.id, rect: [0, 0, 1600, 900] };
  const a = { id: "peer:alpha", rect: [1600, 0, 1600, 900], remote: true };
  const b = { id: "peer:beta", rect: [3200, 0, 1600, 900], remote: true };
  newest = authoritative(20, layout.buildLayout([desk, a, b]));
  newest.kvm.displays = [{ id: "mac", rect: desk.rect, primary: true }];
  newest.kvm.devices = { trusted: { alpha: { displayName: "Alpha" }, beta: { displayName: "Beta" } } };
  view.update(newest.kvm, "zh");
  const peerCard = name => stage.children.find(node => node.title?.startsWith(name));
  const pressArrow = (node, key) => node.keydown({ key, shiftKey: true, preventDefault() {} });
  const moveDown = name => {
    const node = peerCard(name);
    pressArrow(node, "ArrowDown");
    node.keyup({ key: "ArrowDown" });
  };
  const yOf = (message, id) => message.topology.remoteNodes.find(node => node.id === "peer:" + id).rect[1];
  moveDown("Beta");
  const betaSave = sent.at(-1);
  assert.equal(yOf(betaSave, "beta"), 10);
  moveDown("Alpha");
  assert.equal(sent.at(-1), betaSave, "The second edit waits for the first acknowledgement");
  visible = false;
  view.update(newest.kvm, "zh", visible);
  assert.equal(view.closeReady(), false, "Switching pages keeps committed work pending");
  saves.at(-1).resolve(authoritative(21, betaSave.topology));
  await settle();
  const chainSave = sent.at(-1);
  assert.notEqual(chainSave, betaSave, "Queued edits continue saving with the page hidden");
  assert.equal(chainSave.configRevision, 21);
  assert.equal(yOf(chainSave, "alpha"), 10);
  assert.equal(yOf(chainSave, "beta"), 10, "A later edit of the anchor does not shift the saved child twice");
  assert.equal(section.hidden, true);
  assert.equal(view.closeReady(), false);
  const conflict = authoritative(22, betaSave.topology);
  newest = conflict;
  saves.at(-1).reject(new Error("排布已在别处更新，请检查后重新保存。"));
  await settle();
  const replay = sent.at(-1);
  assert.equal(replay.configRevision, 22);
  assert.equal(yOf(replay, "beta"), 10);
  assert.equal(view.closeReady(), false, "Closing waits for a hidden-page conflict replay");
  saves.at(-1).resolve(authoritative(23, replay.topology));
  await settle();
  assert.equal(section.hidden, true);
  assert.equal(view.closeReady(), true, "The hidden page can close without being reopened");

  visible = true;
  view.update(newest.kvm, "zh", visible);
  const bad = peerCard("Beta");
  pressArrow(bad, "ArrowLeft");
  assert.equal(view.closeReady(), true, "An unfinished nudge can close");
  bad.keyup({ key: "ArrowLeft" });
  assert.equal(sent.at(-1), replay, "An overlapping layout sends no request");
  assert.equal(view.closeReady(), true, "An invalid draft can close");
  console.log("PASS automatic layout writes, conflict replay, chained seams and hidden-page close readiness");
})().catch(error => { console.error(error); process.exitCode = 1; });
const copy = [...new Set([...page.matchAll(/\bt\(\s*"([^"]*[一-鿿][^"]*)"/g)].map((match) => match[1]))];
assert.ok(copy.length > 100, "The editor keeps its authored copy translated");
const untranslated = copy.filter((source) => !(source in english));
assert.deepEqual(untranslated, [], `Missing English copy: ${untranslated.join(" | ")}`);
for (const source of ["设备共享尚未开启，开启后将自动搜索同一局域网内已开启共享的设备。",
  "正在搜索同一局域网内已开启“设备共享”的设备……若未出现，请确认对方也已开启共享且允许本地网络/专用网络防火墙，或直接用下方手动 IP 配对。",
  "打开输入权限引导", "需要处理", "初始化准备", "初始化完成"]) {
  assert.ok(english[source], `The setup guide translation exists: ${source}`);
}
console.log("PASS setup guide markup, scenario copy, and complete English translations");

// Exercise the actual editor with a minimal DOM and a native bridge that records requests.
function loadEditor() {
  const elements = new Map();
  const element = () => {
    const subelements = new Map();
    return {
      dataset: {}, children: [], textContent: "", hidden: false, ownerDocument: {}, style: {}, classList: { add() {} },
      addEventListener() {}, get childElementCount() { return this.children.length; }, append(...nodes) { this.children.push(...nodes); },
      replaceChildren(...nodes) { this.children = nodes; },
      add(node) { this.append(node); if (this.value === undefined) this.value = node.value; },
      get options() { return this.children; },
      get valueAsNumber() { return this.value === "" || this.value === undefined ? NaN : Number(this.value); },
      focus() {}, scrollIntoView() {}, showModal() { this.open = true; },
      close() { this.open = false; this.onclose?.(); }, click() { return this.onclick?.(); },
      getAttribute(name) { return this[name]; }, setAttribute(name, value) { this[name] = value; },
      removeAttribute(name) { delete this[name]; },
      querySelector(selector) {
        if (!subelements.has(selector)) subelements.set(selector, element());
        return subelements.get(selector);
      },
      insertRow() { const row = element(); this.append(row); return row; },
      insertCell() { const cell = element(); this.append(cell); return cell; },
    };
  };
  const get = selector => {
    if (!elements.has(selector)) elements.set(selector, Object.assign(element(), { id: selector.slice(1) }));
    return elements.get(selector);
  };
  const nav = [];
  for (const [tag] of page.matchAll(/<(?:button|section|dialog|input)\b[^>]*>/g)) {
    const id = tag.match(/\bid="([^"]+)"/)?.[1];
    const name = tag.match(/data-page="([^"]+)"/)?.[1];
    if (!id && !name) continue;
    const node = get(id ? "#" + id : "nav-" + name);
    node.hidden = /\shidden\b/.test(tag);
    if (/\sdisabled\b/.test(tag)) node.disabled = true;
    if (name) { node.dataset.page = name; nav.push(node); }
  }
  const windowEvents = new EventTarget(), documentEvents = new EventTarget();
  const document = {
    documentElement: { dataset: {} }, createTreeWalker: () => ({ nextNode: () => false }), createElement: element,
    querySelector: get, querySelectorAll: selector => selector === ".nav-button" ? nav : [],
    addEventListener: documentEvents.addEventListener.bind(documentEvents),
    removeEventListener: documentEvents.removeEventListener.bind(documentEvents),
  };
  const requests = [];
  const window = {
    removeEventListener: windowEvents.removeEventListener.bind(windowEvents),
    addEventListener: windowEvents.addEventListener.bind(windowEvents), keyArcEnglish: english, keyArcSharing: require("../Resources/sharing.js"),
    keyArcLayout: { create: () => ({ update() {}, closeReady: () => true }) },
    webkit: { messageHandlers: { keyboardRules: { postMessage: body => { requests.push(body); } } } },
  };
  const timers = new Map();
  let timerId = 0;
  const context = {
    document, window, NodeFilter: { SHOW_TEXT: 4 },
    Option: class { constructor(label, value) { this.textContent = label; this.value = value; } },
    ResizeObserver: class { observe() {} },
    setTimeout(callback, delay) { timers.set(++timerId, { callback, delay }); return timerId; },
    clearTimeout: id => timers.delete(id),
  };
  runInNewContext(bridge, context);
  for (const [, source] of page.matchAll(/<script>([\s\S]*?)<\/script>/g)) runInNewContext(source, context);
  return { get, window, requests, windowEvents, documentEvents, timers, document, rows: runInNewContext("pairedRows", context), sharingStatus: context.sharingStatus };
}

const { sharingStatus } = loadEditor();

(async () => {
  const { window, requests, rows, get } = loadEditor();
  let serial = 0;
  for (const language of ["zh-Hans", "en"]) {
    const translate = source => language === "en" ? english[source] : source;
    for (const [role, label, inputMode, action] of [
      ["controller", "紧急拉回本机", "remote", "拉回本机"],
      ["receiver", "停止被控", "receiving", "停止被控"],
      ["both", "结束当前控制", "transitioning", "取消切换"],
    ]) {
      const kvm = { role, inputMode, platform: "macos",
        activeDeviceId: inputMode === "transitioning" ? null : "pc", transitionPeer: "pc",
        devices: { trusted: { pc: { displayName: "Desk", outboundControl: role !== "receiver" } } },
        deviceStates: { pc: { session: "ready", platform: "windows", active: inputMode !== "transitioning" } },
        windowsPointerPercent: { pc: 135 },
        config: { enabled: true, schemaVersion: 2, revision: 9, devices: { pc: { alias: "Desk" } } } };
      window.showAppState({ serial: ++serial, page: "sharing", language, kvm,
        capabilities: { pages: ["rules", "sharing", "settings"] }, settings: {}, remapping: { state: "active" },
        rules: { rules: [] }, gestures: { entries: [] }, updates: {}, permission: {} });
      assert.equal(get("#kvm-safety-label").textContent, translate(label));
      assert.equal(get("#kvm-safety-hint").hidden, role !== "receiver");
      assert.equal(get("#kvm-return").textContent, translate(action));
      const row = rows.get("pc");
      assert.equal(row.control, undefined);
      assert.equal(row.grant, undefined);
      assert.equal(row.enabled.checked, true);
      assert.equal(row.enabled.disabled, false);
      assert.equal(row.enabledLabel.textContent, translate("允许切换"));
      assert.equal(row.speedRow.hidden, role === "receiver");
      assert.equal(row.speed.value, "135");
    }
  }
  rows.get("pc").reset.onclick();
  await new Promise(setImmediate);
  const reset = requests.find(request => request.action === "kvm.saveSettings");
  assert.equal(reset.revision, 9);
  assert.equal(reset.patch.windowsPointer.id, "pc");
  assert.equal(reset.patch.windowsPointer.percent, 100);
  console.log("PASS rendered bilingual safety actions, receiver row, speed and reset request");
})().catch(error => { console.error(error); process.exitCode = 1; });

(async () => {
  const local = ["rules", "mouse", "settings", "about"];
  for (const pages of [undefined, local, [...local, "sharing"]]) {
    const { get, window, requests } = loadEditor();
    const visible = pages?.includes("sharing") ?? false;
    const nav = get("nav-sharing"), status = get("#sharing-status"), summary = get("#status-summary");
    for (const node of [nav, status, get("#sharing-page")]) assert.equal(node.hidden, true, "Hidden before state arrives");
    await new Promise(setImmediate);
    assert.deepEqual(requests.map(r => r.action), ["state"]);
    assert.equal(window.keyArcLayoutCloseReady, undefined);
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
    assert.equal(window.keyArcLayoutCloseReady?.(), visible ? true : undefined);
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
for (const [role, zh, en] of [
  ["receiver", "停止被控", "Stop remote control"],
  ["both", "结束当前控制", "End current control"],
  ["controller", "紧急拉回本机", "Return control to this device"],
]) {
  assert.equal(sharing.safetyLabel(role), zh);
  assert.equal(english[zh], en);
  for (const [inputMode, action] of [["remote", "拉回本机"], ["receiving", "停止被控"],
       ["transitioning", "取消切换"], ["local", ""]]) {
    const state = { inputMode, role, activeDeviceId: "peer" };
    assert.equal(sharing.returnLabel(state), action);
    if (action) assert.ok(english[action]);
  }
}
const handoff = { inputMode: "remote", activeDeviceId: "a", handoffTarget: "b" };
assert.equal(sharing.returnLabel(handoff), "取消切换");
const waitingForGrant = { inputMode: "local", activeDeviceId: null, handoffTarget: "b" };
assert.equal(sharing.returnLabel(waitingForGrant), "取消切换");
assert.equal(sharing.returnLabel({inputMode:"transitioning", transitionPeer:"a"}, "a"), "取消切换");
const speedState = { platform:"macos", role:"both", devices:{trusted:{a:{outboundControl:true,displayName:"Windows PC"}}} };
speedState.windowsPointerPercent = { a: 150 };
assert.equal(sharing.pointerLabel(speedState,"a"), "");
speedState.deviceStates = {a:{platform:"macos"}};
assert.equal(sharing.pointerLabel(speedState,"a"), "");
speedState.deviceStates.a.platform = "windows";
assert.equal(sharing.pointerLabel(speedState,"a"), "Windows 指针速度");
assert.equal(sharing.pointerLabel({...speedState,platform:"windows"},"a"), "");
console.log("PASS role labels, directional controls, handoff precedence and Windows speed eligibility");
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

(async () => {
  const mouseActions = ["setMouseButtonRemap", "saveMouseRule", "deleteMouseRule",
    "setMouseRuleEnabled", "startMouseSourceRecording", "cancelMouseSourceRecording"];
  for (const action of mouseActions) assert.ok(!allowlist.includes('"' + action + '"'), action);
  assert.match(page, /id="mouse-remap-title">鼠标按键改键<\/h2>/);
  assert.equal(english["鼠标按键改键"], "Mouse Button Remapping");
  assert.match(english["用中键（按钮 3）和更高编号的鼠标按键触发快捷键或媒体操作。"], /middle button \(button 3\) or a higher-numbered mouse button/);
  assert.match(english["请按一下中键或更高编号的鼠标按键，可同时按修饰键。按 Esc 取消。"], /middle button or a higher-numbered mouse button/);


  const state = {
    page: "mouse", language: "en", kvm: { platform: "macos" }, settings: {},
    remapping: { state: "paused" }, rules: { rules: [], keys: ["a"], media: ["PLAY"] },
    mouseRules: { path: "/test/mouse-rules.json", revision: "", ready: true, rules: [] },
    gestures: { path: "/test/gestures.json", revision: "", ready: true, entries: [],
      excludedApps: ["com.apple.ScreenSharing"], manualExcludedApps: [], defaultScreenSharingExclusion: true },
    updates: {}, permission: {},
  };
  const all = { mouseButtonRemap: true };
  for (const [capabilities, platform, mouseVisible] of [
    [undefined, "macos", false],
    [{ mouseButtonRemap: 1 }, "macos", false],
    [all, "macos", true],
    [{ inputInspector: true }, "macos", false],
    [all, "windows", false],
    [all, "linux", false],
  ]) {
    const { get, window, requests } = loadEditor();
    for (const id of ["#mouse-remap-group", "#mouse-rule-dialog"]) {
      assert.equal(get(id).hidden, true, id + " starts hidden");
    }
    await new Promise(setImmediate);
    window.showAppState({ ...state, serial: 1, capabilities, kvm: { platform } });
    assert.equal(get("#mouse-remap-group").hidden, !mouseVisible);
    assert.equal(get("#shared-exclusion-description").hidden, !mouseVisible);
    const before = requests.length;
    if (!mouseVisible) {
      get("#mouse-remap-enabled").onchange({ target: { checked: true } });
      get("#add-mouse-rule").onclick();
      get("#record-mouse-source").onclick();
    }
    assert.equal(requests.length, before, "Unavailable features issue no requests");
  }

  for (const [platform, page, open, prefix] of [
    ["macos", "rules", "#add", ""],
    ["windows", "rules", "#add", ""],
    ["macos", "mouse", "#add-mouse-rule", "mouse-rule-"],
    ["macos", "mouse", "#add-gesture", "gesture-"],
    ["windows", "mouse", "#add-gesture", "gesture-"],
  ]) {
    const { get, window } = loadEditor();
    await new Promise(setImmediate);
    window.showAppState({ ...state, serial: 1, page, capabilities: all, kvm: { platform } });
    get("#gesture-pad").clientWidth = 0;
    get(open).onclick();
    const field = name => get(`#${prefix}${name}`);
    const [recorder] = field("output-recording").children;
    const [selectors, modifiers] = field("to").children;
    assert.equal(recorder.className, "recording-row");
    assert.equal(selectors.className, "key-selectors");
    assert.equal(modifiers.className, "modifier-grid");
    assert.equal(selectors.children[1].required, true);
    const kind = field("kind");
    for (const isMedia of [true, false]) {
      kind.value = isMedia ? "media" : "key";
      kind.onchange();
      assert.equal(field("output-recording").hidden, isMedia);
      assert.equal(field("to").hidden, isMedia);
      assert.equal(field("media").hidden, !isMedia);
      assert.equal(selectors.children[1].required, !isMedia);
    }
  }
  console.log("PASS shared rule output layout and key/media switching on supported Mac and Windows editors");

  for (const [page, selector, platform, capabilities, waitForOwner] of [
    ["mouse", "#mouse-rule-to", "macos", all, true],
    ["rules", "#from", "macos", all, true],
    ["rules", "#to", "macos", undefined, false],
    ["rules", "#from", "windows", all, false],
    ["rules", "#from", "windows", { pages: ["rules", "settings"] }, false],
    ["rules", "#from", "windows", { pages: ["rules", "sharing"] }, true],
  ]) {
    const { window, get, documentEvents, windowEvents } = loadEditor();
    await new Promise(setImmediate);
    window.showAppState({ ...state, serial: 1, page, capabilities, kvm: { platform } });
    get(page === "mouse" ? "#add-mouse-rule" : "#add").onclick();
    const [row, selectors] = selector === "#from"
      ? get(selector).children
      : [get(selector.replace(/to$/, "output-recording")).children[0], get(selector).children[0]];
    const [button, hint] = row.children;
    const key = selectors.children[1];
    const starts = [];
    window.webkit.messageHandlers.keyboardRules.postMessage = message => {
      if (message.action === "setShortcutRecording" && message.enabled) {
        return new Promise((resolve, reject) => starts.push({ resolve, reject }));
      }
    };
    const press = name => documentEvents.dispatchEvent(Object.assign(new Event("keydown", { cancelable: true }),
      { key: name, code: "Key" + name.toUpperCase(), getModifierState: () => false }));
    button.onclick();
    assert.equal(button["aria-pressed"], String(!waitForOwner));
    press("a");
    await new Promise(setImmediate);
    if (!waitForOwner) {
      assert.equal(key.value, "a", "Old hosts and local-only Windows keep immediate web recording");
      starts[0].resolve();
      continue;
    }
    assert.equal(key.value, "", "No shortcut is recorded before the native acknowledgement");
    starts[0].reject(new Error("timeout"));
    await new Promise(setImmediate);
    assert.equal(button["aria-pressed"], "false");
    assert.equal(hint.textContent, english["无法开始录制，请手动选择。"]);
    button.onclick();
    windowEvents.dispatchEvent(new Event("blur"));
    button.onclick();
    await new Promise(setImmediate);
    starts[1].resolve();
    await new Promise(setImmediate);
    assert.equal(button["aria-pressed"], "false", "A late acknowledgement cannot activate the next attempt");
    starts[2].resolve();
    await new Promise(setImmediate);
    assert.equal(button["aria-pressed"], "true");
    if (platform === "windows") {
      const show = (serial, inputMode) => window.showAppState({
        ...state, serial, page, capabilities, kvm: { platform, inputMode },
      });
      show(2, "receiving");
      press("a");
      assert.equal(key.value, "", "An incoming lease ends the approved recorder");
      show(3, "local");
      button.onclick();
      await new Promise(setImmediate);
      show(4, "transitioning");
      starts[3].resolve();
      await new Promise(setImmediate);
      press("a");
      assert.equal(key.value, "", "A late approval after a lease change cannot record remote keys");
      assert.equal(button["aria-pressed"], "false");
      continue;
    }
    press("a");
    assert.equal(key.value, "a");
    assert.equal(button["aria-pressed"], "false");
  }
  console.log("PASS keyboard and mouse shortcut acknowledgement, rejection, stale reply and legacy hosts");

  const { window, get, requests, windowEvents, documentEvents, timers } = loadEditor();
  await new Promise(setImmediate);
  let serial = 0;
  let current = { ...state, capabilities: all };
  const show = (patch = {}) => {
    current = { ...current, ...patch };
    window.showAppState({ ...current, serial: ++serial });
  };
  show();
  show({ settings: { ...state.settings, mouseButtonRemapState: "permission" } });
  assert.equal(get("#mouse-remap-action").hidden, false);
  await get("#mouse-remap-action").onclick();
  assert.equal(requests.at(-1).action, "authorize");
  show({ settings: { ...state.settings, mouseButtonRemapState: "listener" } });
  await get("#mouse-remap-action").onclick();
  assert.equal(requests.at(-1).action, "check");
  await get("#mouse-remap-enabled").onchange({ target: { checked: true } });
  assert.equal(requests.at(-1).action, "setMouseButtonRemap");
  assert.equal(requests.at(-1).enabled, true);
  get("#excluded-app-input").value = "com.apple.ScreenSharing";
  await get("#excluded-app-form").onsubmit({ preventDefault() {} });
  assert.equal(requests.at(-1).action, "addExcludedApp");
  assert.equal(requests.at(-1).manual, true);
  assert.equal(requests.at(-1).path, state.gestures.path);
  const excludedList = get("#excluded-app-list");
  assert.equal(excludedList.children[0].children.at(-1).textContent, "Allow Right-Click Gestures");
  show({ gestures: { ...state.gestures, revision: "explicit", manualExcludedApps: ["com.apple.ScreenSharing"],
    defaultScreenSharingExclusion: false } });
  const removeManual = excludedList.children[0].children.at(-1);
  assert.equal(removeManual.textContent, "Remove Exclusion");
  await removeManual.onclick();
  assert.equal(requests.at(-1).action, "removeExcludedApp");
  assert.equal(requests.at(-1).manual, true);
  assert.equal(requests.at(-1).revision, "explicit");


  get("#add-mouse-rule").onclick();
  const record = get("#record-mouse-source"), input = get("#mouse-button-number");
  assert.equal(get("#mouse-rule-dialog").open, true);
  const start = async () => {
    await record.onclick();
    assert.equal(requests.at(-1).action, "startMouseSourceRecording");
    assert.equal(record["aria-pressed"], "true");
    return requests.at(-1).sessionId;
  };
  const checkCancel = async session => {
    await new Promise(setImmediate);
    assert.equal(requests.at(-1).action, "cancelMouseSourceRecording");
    assert.equal(requests.at(-1).sessionId, session);
    assert.equal(record["aria-pressed"], "false");
  };
  const first = await start();
  const escape = Object.assign(new Event("keydown", { cancelable: true }), { key: "Escape" });
  documentEvents.dispatchEvent(escape);
  assert.equal(escape.defaultPrevented, true);
  await checkCancel(first);
  const second = await start();
  assert.notEqual(first, second);
  show({ mouseSourceRecording: { sessionId: first, status: "captured", source: { buttonNumber: 99, modifiers: [] } } });
  assert.equal(input.value, "");
  show({ mouseSourceRecording: { sessionId: second, status: "captured", source: { buttonNumber: 4, modifiers: ["rightCmd"] } } });
  assert.equal(input.value, 5);
  assert.equal(record["aria-pressed"], "false");
  assert.equal(requests.at(-1).action, "startMouseSourceRecording", "A successful one-shot capture is already closed natively");
  const third = await start();
  const deadline = [...timers.values()].find(timer => timer.delay === 30000);
  assert.ok(deadline);
  deadline.callback();
  await checkCancel(third);

  const fourth = await start();
  windowEvents.dispatchEvent(new Event("blur"));
  await checkCancel(fourth);
  const fifth = await start();
  show({ kvm: { platform: "macos", inputMode: "remote" } });
  await checkCancel(fifth);
  record.onclick();
  await checkCancel(fifth);
  show({ kvm: { platform: "macos", inputMode: "local" } });
  const sixth = await start();
  show({ page: "rules" });
  await checkCancel(sixth);
  assert.equal(get("#mouse-rule-dialog").open, false);

  show({ page: "mouse" });
  get("#add-mouse-rule").onclick();
  const seventh = await start();
  get("#mouse-rule-cancel").onclick();
  await checkCancel(seventh);

  get("#add-mouse-rule").onclick();
  const last = await start();
  show({ mouseSourceRecording: { sessionId: last, status: "captured", source: { buttonNumber: 3, modifiers: ["rightCmd"] } } });
  get("#mouse-rule-kind").value = "media";
  get("#mouse-rule-kind").onchange();
  await get("#mouse-rule-form").onsubmit({ preventDefault() {} });
  const save = requests.at(-1);
  assert.equal(save.action, "saveMouseRule");
  assert.equal(save.path, state.mouseRules.path);
  assert.equal(save.revision, state.mouseRules.revision);
  assert.equal(save.index, null);
  assert.deepEqual(JSON.parse(JSON.stringify(save.mouseRule)), {
    buttonNumber: 3, modifiers: ["rightCmd"], allowExtraModifiers: false, name: "", enabled: true, media: "PLAY",
  });
  assert.doesNotMatch(page.slice(page.indexOf("let nextMouseSourceSession"), page.indexOf("const directions")),
    /(?:mousedown|mouseup|auxclick|pointerdown|event\.button)/);
  console.log("PASS mouse editor capabilities, shared exclusions, and one-shot capture lifecycle");
})().catch(error => { console.error(error); process.exitCode = 1; });

(async () => {
  assert.doesNotMatch(page, /(?:rules|mouse)-input-inspector/);
  assert.ok(!allowlist.includes('"setInputInspector"'));
  const nav = ["sharing", "inspector", "about"].map(name => page.indexOf('data-page="' + name + '"'));
  assert.ok(nav[0] >= 0 && nav[0] < nav[1] && nav[1] < nav[2]);
  const inspectorMarkup = page.slice(page.indexOf('id="inspector-page"'), page.indexOf('id="settings-page"'));
  const inspectorCopy = [
    ["输入检测", "Input Inspector"],
    ["显示输入检测浮窗", "Show Input Inspector window"],
    ["检测窗口会在其他应用上方保持显示，方便查看键盘和鼠标按键、左右修饰键、事件来源、处理结果以及最近记录。",
      "The inspector window stays above other apps so you can see keyboard and mouse buttons, left and right modifiers, event sources, how events were handled, and recent history."],
    ["只显示键位和事件信息，不解析输入文本。最近记录只保存在内存中，不写入磁盘。",
      "The inspector shows key positions and event details without interpreting typed text. Recent history is kept in memory and never written to disk."],
  ];
  for (const [zh, en] of inspectorCopy) {
    assert.ok(inspectorMarkup.includes(zh), zh);
    assert.equal(english[zh], en);
  }

  const localPages = ["settings", "rules", "mouse", "about"];
  const sharingPages = [...localPages, "sharing"];
  const state = {
    rules: { rules: [] }, gestures: { entries: [] }, settings: {}, remapping: { state: "paused" },
    permission: {}, updates: {},
  };
  for (const [pages, capability, platform] of [
    [undefined, undefined, undefined],
    [undefined, true, "macos"],
    [localPages, true, "macos"],
    [sharingPages, true, "macos"],
    [[...localPages, "inspector"], undefined, "macos"],
    [[...localPages, "inspector"], false, "macos"],
    [[...localPages, "inspector"], "true", "macos"],
    [[...localPages, "inspector"], true, "windows"],
    [[...sharingPages, "inspector"], true, "windows"],
    [[...localPages, "inspector"], true, "linux"],
  ]) {
    const { get, window, requests } = loadEditor();
    const tab = get("nav-inspector"), toggle = get("#input-inspector-enabled");
    assert.ok(tab.hidden && get("#inspector-page").hidden && toggle.disabled, "Inspector starts hidden and disabled");
    tab.onclick();
    await toggle.onchange({ target: { checked: true } });
    window.showAppState({ ...state, serial: 1, page: "inspector", capabilities: { pages, inputInspector: capability },
      kvm: { platform }, inputInspector: { enabled: true, running: true, starting: true } });
    assert.ok(tab.hidden && get("#inspector-page").hidden && toggle.disabled && !toggle.checked);
    assert.equal(get("#settings-page").hidden, false, "A stale inspector page falls back to settings");
    assert.equal(get("nav-settings")["aria-current"], "page");
    assert.equal(get("nav-sharing").hidden, !(pages?.includes("sharing") ?? false), "Sharing keeps its existing gate");
    for (const name of localPages) assert.equal(get("nav-" + name).hidden, false);
    tab.onclick();
    await toggle.onchange({ target: { checked: true } });
    await new Promise(setImmediate);
    assert.deepEqual(requests.map(request => request.action), ["state"]);
  }

  for (const [pages, platform] of [[localPages, undefined], [sharingPages, "macos"]]) {
    const { get, window, requests } = loadEditor();
    await new Promise(setImmediate);
    let serial = 0;
    let current = { ...state, page: "rules", capabilities: { pages: [...pages, "inspector"], inputInspector: true },
      kvm: { platform } };
    const show = (patch = {}) => {
      current = { ...current, ...patch };
      window.showAppState({ ...current, serial: ++serial });
    };
    const toggle = get("#input-inspector-enabled");
    const text = get("#input-inspector-status");
    show();
    assert.equal(get("nav-inspector").hidden, false);
    assert.equal(get("#inspector-page").hidden, true);
    await toggle.onchange({ target: { checked: true } });
    assert.deepEqual(requests.map(request => request.action), ["state"], "The toggle can only act on the inspector page");
    get("nav-inspector").onclick();
    await new Promise(setImmediate);
    assert.equal(requests.at(-1).action, "navigate");
    assert.equal(requests.at(-1).page, "inspector");
    show({ page: "inspector", inputInspector: { enabled: false, running: false } });
    assert.equal(get("#inspector-page").hidden, false);
    assert.equal(get("nav-inspector")["aria-current"], "page");
    assert.equal(toggle.disabled, false);
    assert.equal(toggle.checked, false);
    await toggle.onchange({ target: { checked: true } });
    assert.equal(requests.at(-1).action, "setInputInspector");
    assert.equal(requests.at(-1).enabled, true);
    const afterEnable = requests.length;

    const statuses = [
      [{ enabled: true, running: false, starting: true }, true, "正在准备", "Preparing"],
      [{ enabled: true, running: true, starting: false }, true, "检测中", "Inspecting input"],
      [{ enabled: true, running: false, starting: false }, true, "检测已暂停", "Inspection paused"],
      [{ enabled: false, running: false, starting: false }, false, "检测已关闭", "Inspection off"],
    ];
    for (const language of ["zh-Hans", "en"]) {
      for (const [inputInspector, checked, zh, en] of statuses) {
        show({ language, inputInspector });
        assert.equal(toggle.checked, checked);
        assert.equal(text.textContent, language === "en" ? en : zh);
      }
    }
    assert.equal(requests.length, afterEnable, "Native or menu state pushes update the switch without sending requests");

    show({ inputInspector: { enabled: true, running: false } });
    assert.equal(toggle.checked, true);
    assert.equal(text.textContent, "Inspection paused");
    await toggle.onchange({ target: { checked: false } });
    assert.equal(requests.at(-1).action, "setInputInspector");
    assert.equal(requests.at(-1).enabled, false);
    show({ inputInspector: { enabled: false, running: false } });
    assert.equal(toggle.checked, false);
    assert.equal(text.textContent, "Inspection off");
    show({ capabilities: { pages: [...pages, "inspector"], inputInspector: false } });
    assert.ok(get("#inspector-page").hidden && get("nav-inspector").hidden && toggle.disabled);
    assert.equal(get("#settings-page").hidden, false);
  }
  console.log("PASS Input Inspector navigation, capability gates, bilingual status, and native toggle synchronization");
})().catch(error => { console.error(error); process.exitCode = 1; });

{
  const cases = [
    [[], ""],
    [["192.168.1.2"], "192.168.1.2"],
    [["[fe80::1%6]:47823", "192.168.1.2:47823"], "192.168.1.2"],
    [["::ffff:192.168.1.3"], "192.168.1.3"],
    [["[fe80::1%6]:47823", "[::ffff:192.168.1.4]:47823"], "192.168.1.4"],
    [["  [::FFFF:192.168.1.5%en0]:47823  "], "192.168.1.5"],
    [["[2001:db8::2]:47823"], "2001:db8::2"],
    [["fe80::1%en0"], "fe80::1%en0"],
    [["2001:db8::1234"], "2001:db8::1234"],
    [["[2001:db8::2]:47823", "999.168.1.2:47823"], "2001:db8::2"],
  ];
  for (const [addresses, expected] of cases) {
    assert.equal(sharing.preferredAddress(addresses), expected, JSON.stringify(addresses));
  }
  console.log("PASS nearby address selection across IPv4, mapped IPv4, endpoint ports and IPv6 fallback");
}

(async () => {
  assert.doesNotMatch(page, /id="layout-(save|reset)"/);
  assert.match(page, /#role-hint, #kvm-safety-hint, #kvm-emergency-default \{ margin: 0; padding: 0 14px 12px; \}/);
  assert.match(page, /\[data-platform="windows"\] \.sidebar-status-list \{ display: grid; \}/);
  assert.match(page, /<details class="settings-card kvm-advanced">\s*<summary>手动添加（进阶）<\/summary>/);
  assert.equal(sharing.deviceEnabled({ outboundControl: false }), true);
  assert.equal(sharing.deviceEnabled({ enabled: false, outboundControl: true }), false);

  for (const [platform, language, defaultKey] of [
    ["windows", "en", "Ctrl + Alt + Win + Space"], ["macos", "zh-Hans", "⌃⌥⌘Space"],
  ]) {
    const { get, window, requests, document, rows } = loadEditor();
    await new Promise(setImmediate);
    const state = {
      capabilities: { pages: ["settings", "rules", "mouse", "sharing", "about"] }, language, page: "sharing",
      rules: { rules: [] }, gestures: { entries: [] }, updates: {}, permission: {},
      settings: { mouseScrollState: "active" }, remapping: { state: "paused" },
      kvm: { platform, role: "both", inputMode: "receiving", activeDeviceId: "pc",
        config: { schemaVersion: 2, revision: 5, enabled: false, hotkeys: { return: { mods: ["control"], hid: 41 } } },
        pendingPair: { incoming: true, peerName: "Desk", address: "192.168.1.3", peerFingerprint: "AAAA", localFingerprint: "BBBB", direction: "inbound", id: "request" },
        devices: { trusted: { pc: { displayName: "Desk", outboundControl: false } },
          discovered: [{ id: "new", name: "New PC", role: "receiver",
            addresses: ["[fe80::1%6]:47823", "[::ffff:192.168.1.2]:47823"], leafSha256: "ABCDEF" }] },
        deviceStates: { pc: { platform: "windows", active: true, session: "ready" } }
      },
    };
    let serial = 0;
    let current = state;
    const show = patch => {
      current = { ...current, ...patch };
      window.showAppState({ ...current, serial: ++serial });
    };
    show({});
    assert.equal(document.documentElement.dataset.platform, platform);
    assert.equal(get("#scroll-settings").hidden, platform === "windows");
    assert.equal(get("#scroll-status").hidden, platform === "windows");
    assert.equal(get("#gesture-settings-title").hidden, false);
    assert.equal(get("nav-sharing").hidden, false);
    assert.equal(get("#sharing-status").hidden, false);
    assert.ok(get("#kvm-emergency-default").textContent.includes(defaultKey));
    assert.equal(get("#kvm-emergency").textContent, platform === "windows" ? "Ctrl + Esc" : "⌃⎋", "Custom binding remains visible");
    assert.equal(get("#kvm-return").hidden, false);
    assert.equal(get("#sidebar-kvm-return").hidden, true);
    const confirmation = get("#kvm-prompt-data").textContent;
    assert.match(confirmation, /AAAA.*BBBB/);
    assert.ok(confirmation.includes(language === "en" ? "current roles and switches" : "随双方当前角色和开关变化"));
    const row = rows.get("pc");
    assert.equal(row.enabled.disabled, false, "Global sharing off still allows editing an individual device");
    assert.equal(row.enabled.checked, true, "Legacy false outboundControl is not an opt-out");
    assert.equal(row.shortcut.hidden, false);
    row.enabled.checked = false;
    await row.enabled.onchange();
    assert.deepEqual(JSON.parse(JSON.stringify(requests.at(-1))), { action: "kvm.setDeviceEnabled", target: "pc", enabled: false });
    show({ kvm: { ...state.kvm, devices: { ...state.kvm.devices, trusted: { pc: { ...state.kvm.devices.trusted.pc, enabled: false } } } } });
    assert.equal(row.enabled.checked, false);
    assert.equal(row.status.textContent, language === "en" ? "Disabled" : "已停用");
    const nearby = () => get("#kvm-discovered").children[0].children[0];
    const role = language === "en" ? "Receiver" : "受控端";
    assert.equal(nearby().children[0].textContent, `New PC · ${role} · 192.168.1.2`);
    const details = () => nearby().children[1];
    assert.equal(details().children[1].textContent, "[fe80::1%6]:47823\n[::ffff:192.168.1.2]:47823\nUUID · new\nSHA-256 · ABCDEF");
    details().open = true;
    get("#kvm-endpoint").value = "my-host:47823";
    show({ kvm: { ...current.kvm, devices: { ...current.kvm.devices,
      discovered: [{ ...state.kvm.devices.discovered[0], addresses: ["[2001:db8::2]:47823"] }] } } });
    assert.equal(nearby().children[0].textContent, `New PC · ${role} · 2001:db8::2`);
    assert.equal(details().open, true);
    assert.equal(get("#kvm-endpoint").value, "my-host:47823");
    show({ page: "mouse" });
    assert.equal(get("#sidebar-kvm-return").hidden, false);
    await get("#sidebar-kvm-return").onclick();
    assert.equal(requests.at(-1).action, "kvm.return");
  }
  console.log("PASS Windows visibility, bilingual pairing, persistent nearby details, per-device switching and global return");
})().catch(error => { console.error(error); process.exitCode = 1; });
