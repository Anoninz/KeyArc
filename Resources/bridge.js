(() => {
  "use strict";
  if (window.keyArcNative) return;
  const wk = window.webkit?.messageHandlers?.keyboardRules;
  const webview = window.chrome?.webview;
  const pending = new Map();
  const documentID = globalThis.crypto?.randomUUID?.() ?? String(Date.now());
  let sequence = 0;

  function request(message) {
    if (!message || typeof message.action !== "string") return Promise.reject(new Error("Invalid request"));
    if (wk) return Promise.resolve().then(() => wk.postMessage(message));
    if (!webview) return Promise.reject(new Error("Native settings bridge is unavailable"));
    if (pending.size >= 32) return Promise.reject(new Error("Too many pending requests"));
    const { action, ...args } = message;
    const id = documentID + "-" + (++sequence);
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        pending.delete(id);
        reject(new Error("Native request timed out"));
      }, action === "kvm.pair" || action === "checkForUpdates" ? 66_000 : 5_000);
      pending.set(id, { resolve, reject, timer });
      try {
        webview.postMessage({ id, action, args });
      } catch (error) {
        clearTimeout(timer);
        pending.delete(id);
        reject(error);
      }
    });
  }

  webview?.addEventListener("message", ({ data }) => {
    if (data?.kind === "state") {
      window.showAppState?.(data.state);
      return;
    }
    if (data?.kind !== "reply") return;
    const reply = pending.get(data.id);
    if (!reply) return;
    pending.delete(data.id);
    clearTimeout(reply.timer);
    if (data.ok === true) reply.resolve(data.state);
    else reply.reject(new Error(data.error || "Native request failed"));
  });
  window.addEventListener("pagehide", () => {
    for (const { timer, reject } of pending.values()) {
      clearTimeout(timer);
      reject(new Error("Settings page was closed or reloaded"));
    }
    pending.clear();
  });
  window.keyArcNative = Object.freeze({
    request,
    acceptsState: (next, previous) => Number.isSafeInteger(next?.serial) && next.serial >= (previous?.serial ?? 0),
  });
})();
