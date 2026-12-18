(function (root) {
  "use strict";

  const keys = new Map();
  const codes = new Map();
  function key(hid, code, windows, mac = windows) {
    keys.set(hid, { windows, mac });
    codes.set(code, hid);
  }
  Array.from("ABCDEFGHIJKLMNOPQRSTUVWXYZ", (letter, index) => key(4 + index, "Key" + letter, letter));
  Array.from("1234567890", (digit, index) => {
    key(30 + index, "Digit" + digit, digit);
    key(89 + index, "Numpad" + digit, "Num " + digit);
  });
  for (let number = 1; number <= 20; number++) {
    key((number <= 12 ? 57 : 91) + number, "F" + number, "F" + number);
  }
  for (const binding of [
    [40, "Enter", "Enter", "↩"], [41, "Escape", "Esc", "⎋"], [42, "Backspace", "Backspace", "⌫"],
    [43, "Tab", "Tab", "⇥"], [44, "Space", "Space", "␣"], [45, "Minus", "-"], [46, "Equal", "="],
    [47, "BracketLeft", "["], [48, "BracketRight", "]"], [49, "Backslash", "\\"], [51, "Semicolon", ";"],
    [52, "Quote", "'"], [53, "Backquote", "\x60"], [54, "Comma", ","], [55, "Period", "."],
    [56, "Slash", "/"], [57, "CapsLock", "Caps Lock", "⇪"], [71, "ScrollLock", "Scroll Lock"],
    [73, "Insert", "Insert", "Help"], [74, "Home", "Home", "↖"], [75, "PageUp", "PgUp", "⇞"],
    [76, "Delete", "Del", "⌦"], [77, "End", "End", "↘"], [78, "PageDown", "PgDn", "⇟"],
    [79, "ArrowRight", "Right", "→"], [80, "ArrowLeft", "Left", "←"], [81, "ArrowDown", "Down", "↓"],
    [82, "ArrowUp", "Up", "↑"], [83, "NumLock", "Num Lock", "Clear"], [84, "NumpadDivide", "Num /"],
    [85, "NumpadMultiply", "Num *"], [86, "NumpadSubtract", "Num −"], [87, "NumpadAdd", "Num +"],
    [88, "NumpadEnter", "Num Enter", "⌤"], [99, "NumpadDecimal", "Num ."], [100, "IntlBackslash", "§"],
    [101, "ContextMenu", "Menu"], [103, "NumpadEqual", "Num ="],
  ]) key(...binding);

  const modifiers = [
    ["control", "ctrlKey", "⌃", "Ctrl"], ["option", "altKey", "⌥", "Alt"],
    ["shift", "shiftKey", "⇧", "Shift"], ["command", "metaKey", "⌘", "Win"],
  ];

  function format(binding, platform) {
    if (!binding) return "";
    const windows = platform === "windows";
    const parts = modifiers.filter(([name]) => binding.mods.includes(name))
      .map((entry) => entry[windows ? 3 : 2]);
    if (binding.hid != null) parts.push(keys.get(binding.hid)?.[windows ? "windows" : "mac"] ?? "?");
    return parts.join(windows ? " + " : "");
  }

  function fromEvent(event) {
    const mods = modifiers.filter(([, flag]) => event[flag]).map(([name]) => name);
    return { mods, hid: codes.get(event.code) };
  }

  function conflict(hotkeys, target, binding) {
    const all = { ...hotkeys.switch, return: hotkeys.return };
    return Object.entries(all).some(([id, value]) => id !== target && value &&
      value.hid === binding.hid && value.mods.length === binding.mods.length &&
      value.mods.every((modifier) => binding.mods.includes(modifier)));
  }

  function syncField(input, value) {
    if (input.dataset.dirty && input.value === value) delete input.dataset.dirty;
    if (!input.dataset.dirty && input.ownerDocument.activeElement !== input && input.value !== value) {
      input.value = value;
    }
  }

  function createRecorder({ t, current, request, save, feedback }) {
    let session;
    function end() {
      if (!session) return;
      const { button, label, timer } = session;
      session = undefined;
      clearTimeout(timer);
      document.removeEventListener("keydown", keyDown, true);
      document.removeEventListener("keyup", keyUp, true);
      window.removeEventListener("blur", end);
      window.removeEventListener("pagehide", end);
      button.removeEventListener("blur", end);
      button.setAttribute("aria-pressed", "false");
      button.textContent = label;
      request({ action: "setShortcutRecording", enabled: false }).catch(() => {});
    }

    function keyUp(event) {
      event.preventDefault();
      event.stopImmediatePropagation();
      if (session?.ready) {
        const { mods } = fromEvent(event);
        session.button.textContent = format({ mods }, current().platform) || t("按下组合键");
      }
    }

    function keyDown(event) {
      event.preventDefault();
      event.stopImmediatePropagation();
      if (!session?.ready || event.repeat || event.isComposing) return;
      const { button, target } = session;
      const { platform, config } = current();
      const binding = fromEvent(event);
      if (event.code === "Escape" && !binding.mods.length) return end();
      if (["Control", "Meta", "Shift", "Alt", "AltGraph"].includes(event.key)) {
        button.textContent = format(binding, platform) || t("按下组合键");
        return;
      }
      if (!binding.mods.length || !binding.hid || event.code === "CapsLock" ||
          (platform !== "windows" && [71, 101].includes(binding.hid))) {
        feedback(t("请按下修饰键和一个普通按键"), true);
        return;
      }
      if (conflict(config.hotkeys, target, binding)) {
        feedback(t("此快捷键已被其他操作使用"), true);
        return;
      }
      end();
      save(target, binding);
    }

    async function start(button, target) {
      const cancel = session?.button === button;
      end();
      if (cancel) return;
      const entry = { button, target, label: button.textContent, ready: false, timer: setTimeout(end, 30000) };
      session = entry;
      button.focus();
      button.setAttribute("aria-pressed", "true");
      button.textContent = "…";
      button.addEventListener("blur", end);
      window.addEventListener("blur", end);
      window.addEventListener("pagehide", end);
      document.addEventListener("keydown", keyDown, true);
      document.addEventListener("keyup", keyUp, true);
      try {
        await request({ action: "setShortcutRecording", enabled: true });
        if (session !== entry) return;
        entry.ready = true;
        button.textContent = t("按下组合键");
      } catch {
        if (session !== entry) return;
        end();
        feedback(t("无法开始录制，请重试。"), true);
      }
    }

    return { start, end, active: () => session?.button };
  }

  function safetyLabel(role) {
    return role === "receiver" ? "停止被控" : role === "both" ? "结束当前控制" : "紧急拉回本机";
  }

  function returnLabel(kvm) {
    const switching = !!kvm.handoffTarget || kvm.inputMode === "transitioning";
    if (switching) return "取消切换";
    if (kvm.inputMode === "receiving") return "停止被控";
    if (kvm.inputMode === "remote") return "拉回本机";
    return "";
  }

  const deviceEnabled = (device) => Boolean(device) && device.enabled !== false;

  function preferredAddress(addresses) {
    const ipv4 = /^(\d{1,3}(?:\.\d{1,3}){3})(?::\d+)?(?:%[\w.-]+)?$/;
    let fallback = "";
    for (const address of addresses) {
      const endpoint = address.trim();
      const bracketed = /^\[([^\]]+)\](?::\d+)?$/.exec(endpoint);
      const host = bracketed?.[1] ?? endpoint;
      const v4Host = host.replace(/^::ffff:/i, "");
      const v4 = ipv4.exec(v4Host)?.[1];
      if (v4 && v4.split(".").every(octet => Number(octet) <= 255)) return v4;
      if (!fallback) fallback = host;
    }
    return fallback;
  }

  function pointerLabel(kvm, id) {
    if (kvm.platform !== "macos" || kvm.role === "receiver" || !kvm.devices?.trusted?.[id]) return "";
    const platform = kvm.deviceStates?.[id]?.platform;
    return platform === "windows" ? "Windows 指针速度" : "";
  }

  const api = { safetyLabel, returnLabel, pointerLabel, deviceEnabled, preferredAddress, format, fromEvent, conflict, syncField, createRecorder };
  if (typeof module === "object" && module.exports) module.exports = api;
  else root.keyArcSharing = api;
})(globalThis);
