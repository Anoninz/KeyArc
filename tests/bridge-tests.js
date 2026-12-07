"use strict";

const { readFileSync } = require("node:fs");
const { resolve } = require("node:path");
const { runInNewContext } = require("node:vm");
const assert = require("node:assert/strict");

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
