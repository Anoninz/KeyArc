(function (root) {
  "use strict";

  const sides = ["left", "right", "top", "bottom"];
  const opposite = { left: "right", right: "left", top: "bottom", bottom: "top" };
  const vertical = (side) => side === "left" || side === "right";
  const normalized = (position, start, size) => Math.round(Math.max(0, Math.min(1, (position - start) / size)) * 65535);
  const overlap = (a, b) => a[0] < b[0] + b[2] && b[0] < a[0] + a[2] &&
    a[1] < b[1] + b[3] && b[1] < a[1] + a[3];

  function dimensions(screen) {
    return [screen?.logicalWidth || 1600, screen?.logicalHeight || 900];
  }

  function dock(rect, target, side, alignment) {
    const [x, y, width, height] = target;
    const [, , w, h] = rect;
    const offset = vertical(side) ? (height - h) * alignment : (width - w) * alignment;
    switch (side) {
      case "left": return [x - w, Math.round(y + offset), w, h];
      case "right": return [x + width, Math.round(y + offset), w, h];
      case "top": return [Math.round(x + offset), y - h, w, h];
      default: return [Math.round(x + offset), y + height, w, h];
    }
  }

  function snap(rect, targets, threshold) {
    const [x, y, w, h] = rect;
    const candidates = [];
    for (const { rect: target } of targets) {
      const [tx, ty, tw, th] = target;
      for (const side of sides) {
        const isVertical = vertical(side);
        const open = dock(rect, target, side, 0);
        const distance = Math.abs(isVertical ? x - open[0] : y - open[1]);
        const start = isVertical ? y : x;
        const end = start + (isVertical ? h : w);
        const targetStart = isVertical ? ty : tx;
        const targetEnd = targetStart + (isVertical ? th : tw);
        if (distance > threshold || Math.min(end, targetEnd) <= Math.max(start, targetStart)) continue;
        const axis = isVertical ? 1 : 0;
        const anchor = [0, 0.5, 1].map((alignment) => dock(rect, target, side, alignment)[axis])
          .sort((a, b) => Math.abs(a - start) - Math.abs(b - start))[0];
        open[axis] = Math.abs(anchor - start) <= threshold ? anchor : Math.round(start);
        candidates.push({ rect: open, distance });
      }
    }
    candidates.sort((left, right) => left.distance - right.distance);
    return candidates.find(({ rect: candidate }) => !targets.some(({ rect: target }) => overlap(candidate, target)))
      ?.rect ?? rect.map(Math.round);
  }

  function linkBetween(a, b, corners) {
    const [x, y, w, h] = a.rect;
    const [tx, ty, tw, th] = b.rect;
    let side;
    if (x + w === tx) side = "right";
    else if (tx + tw === x) side = "left";
    else if (y + h === ty) side = "bottom";
    else if (ty + th === y) side = "top";
    else return null;
    const v = vertical(side);
    const left = v ? y : x;
    const right = v ? ty : tx;
    const leftSize = v ? h : w;
    const rightSize = v ? th : tw;
    const start = Math.max(left, right) + corners;
    const end = Math.min(left + leftSize, right + rightSize) - corners;
    if (start >= end) return null;
    return {
      from: a.id, fromSide: side, fromSpan: [start, end].map((p) => normalized(p, left, leftSize)),
      to: b.id, toSide: opposite[side], toSpan: [start, end].map((p) => normalized(p, right, rightSize)),
      bidirectional: true,
    };
  }

  function buildLayout(nodes, corners = 24, suspended = []) {
    const links = [];
    for (let i = 0; i < nodes.length; i++) {
      for (const other of nodes.slice(i + 1)) {
        const node = nodes[i];
        if (!node.remote && !other.remote) continue;
        if (overlap(node.rect, other.rect)) return { error: "屏幕不能重叠" };
        const link = linkBetween(node, other, corners);
        if (link) links.push(link);
      }
    }
    links.push(...suspended);
    const known = new Set(nodes.filter((node) => !node.remote).map(({ id }) => id));
    for (const link of suspended) {
      for (const id of [link.from, link.to]) if (id.startsWith("display:")) known.add(id);
    }
    const spans = new Map();
    for (const link of links) {
      for (const [id, side, span] of [[link.from, link.fromSide, link.fromSpan], [link.to, link.toSide, link.toSpan]]) {
        const key = `${id}:${side}`;
        const others = spans.get(key) ?? [];
        if (others.some(([lo, hi]) => lo <= span[1] && span[0] <= hi)) return { error: "接缝不能重叠" };
        others.push(span);
        spans.set(key, others);
      }
    }
    for (;;) {
      const count = known.size;
      for (const link of links) {
        if (known.has(link.from)) known.add(link.to);
        if (link.bidirectional && known.has(link.to)) known.add(link.from);
      }
      if (count === known.size) break;
    }
    const remoteNodes = nodes.filter((node) => node.remote).map(({ id, rect }) => ({ id, rect: rect.map(Math.round) }));
    if (remoteNodes.some(({ id }) => !known.has(id))) return { links, error: "每台受控设备都需要连接到主控" };
    return { remoteNodes, links };
  }

  // Compare effective seams regardless of JSON key order, peer order or the
  // direction chosen to serialize a two-way link.
  function signature(links, primary) {
    const endpoint = (id, side, span) => [id === "display:primary" && primary ? primary.id : id, side, ...span];
    return JSON.stringify(links.map((link) => {
      const ends = [endpoint(link.from, link.fromSide, link.fromSpan), endpoint(link.to, link.toSide, link.toSpan)];
      if (link.bidirectional) ends.sort((a, b) => a[0].localeCompare(b[0]));
      return JSON.stringify([Boolean(link.bidirectional), ...ends]);
    }).sort());
  }

  function suggest(node, anchors, preferred, corners) {
    const order = [preferred, ...sides.filter((side) => side !== preferred)];
    for (const anchor of anchors) {
      for (const side of order) {
        for (const alignment of [0.5, 0, 1]) {
          const rect = dock(node.rect, anchor.rect, side, alignment);
          if (anchors.some((other) => overlap(rect, other.rect))) continue;
          if (linkBetween(anchor, { ...node, rect }, corners)) return rect;
        }
      }
    }
    return null;
  }

  function saveRequest(configRevision, topology) {
    return { action: "kvm.saveLayout", configRevision, topology };
  }

  function create(section, t, request, applyState) {
    const find = (id) => section.querySelector("#" + id);
    const viewport = find("layout-viewport");
    const stage = find("layout-stage");
    const retry = find("layout-retry");
    const status = find("layout-status");
    const cards = new Map();
    let state, nodes = [], selected, drag, nudge, saving = false, error = "";
    let factor = 1, origin = [0, 0], refreshKey = "";
    const edits = new Map();

    function model(kvm) {
      const saved = new Map((kvm.config.topology?.remoteNodes ?? []).map((node) => [node.id, node.rect]));
      const displays = (kvm.displays ?? []).map((display) => ({
        id: "display:" + display.id, rect: display.rect.map(Math.round),
        name: display.displayName || t(display.primary ? "主显示器" : "本机显示器"),
        hint: `${display.rect[2]}×${display.rect[3]} · ${display.scalePercent || 100}%`,
        primary: display.primary,
      }));
      const remotes = Object.entries(kvm.devices?.trusted ?? {}).map(([id, peer]) => {
          const status = kvm.deviceStates?.[id];
          const screen = status?.peerScreen;

          const node = "peer:" + id;
          const current = saved.get(node);
          // A temporarily offline device keeps its last saved logical size.
          const [w, h] = !screen && current ? current.slice(2) : dimensions(screen);
          const count = screen?.displayCount || 1;
          return {
            id: node, remote: true, displayName: screen?.displayName, name: kvm.config.devices?.[id]?.alias || peer.displayName,
            rect: current ? [current[0], current[1], w, h] : [0, 0, w, h],
            unplaced: !current, online: status?.session === "ready", disabled: peer.enabled === false,
            hint: `${w}×${h} · ${screen?.scalePercent || 100}%` + (count > 1 ? " · " + t("{0} 屏", count) : ""),
          };
        });
      // Follow anchored saved seams if a physical screen changes its logical geometry.
      const placed = new Map(displays.map((node) => [node.id, node]));
      const primary = displays.find((node) => node.primary);
      if (primary) placed.set("display:primary", primary);
      const links = kvm.config.topology?.links ?? [];
      for (let i = 0; i < remotes.length; i++) {
        for (const link of links) {
          const anchor = placed.get(link.from);
          const node = remotes.find(({ id }) => id === link.to);
          if (!anchor || !node || placed.has(node.id)) continue;
          const v = vertical(link.fromSide);
          const size = v ? anchor.rect[3] : anchor.rect[2];
          const nodeSize = v ? node.rect[3] : node.rect[2];
          const offset = size * link.fromSpan[0] / 65535 - nodeSize * link.toSpan[0] / 65535;
          node.rect = dock(node.rect, anchor.rect, link.fromSide, 0);
          node.rect[v ? 1 : 0] += Math.round(offset);
          node.unplaced = false;
          placed.set(node.id, node);
        }
      }
      // Reconstruct saved seams before applying edits so moving an anchor
      // does not shift a peer whose saved position was just acknowledged.
      for (const node of remotes) {
        const edit = edits.get(node.id);
        if (!edit) continue;
        node.rect = [edit[0], edit[1], ...node.rect.slice(2)];
        node.unplaced = false;
      }
      // Reserve saved positions first, even if the new peer sorts before them.
      const all = [...displays, ...remotes.filter((node) => !node.unplaced)];
      for (const node of remotes.filter((item) => item.unplaced)) {
        node.rect = suggest(node, all, kvm.config.edge?.side ?? "right", kvm.config.edge?.cornerDp ?? 24)
          ?? [Math.max(0, ...all.map(({ rect }) => rect[0] + rect[2])) + 100, 0, ...node.rect.slice(2)];
        all.push(node);
      }
      return all;
    }

    function fit() {
      if (drag) return;
      const left = Math.min(0, ...nodes.map(({ rect }) => rect[0]));
      const top = Math.min(0, ...nodes.map(({ rect }) => rect[1]));
      const spanX = Math.max(1, ...nodes.map(({ rect }) => rect[0] + rect[2])) - left;
      const spanY = Math.max(1, ...nodes.map(({ rect }) => rect[1] + rect[3])) - top;
      factor = Math.max(0.01, Math.min((viewport.clientWidth - 32) / spanX, (viewport.clientHeight - 32) / spanY));
      origin = [left - (viewport.clientWidth / factor - spanX) / 2, top - (viewport.clientHeight / factor - spanY) / 2];
    }

    function sourceOf(id) { return nodes.find((node) => node.id === id); }

    function placeElement(element, rect) {
      const [x, y, w, h] = rect;
      element.style.left = (x - origin[0]) * factor + "px";
      element.style.top = (y - origin[1]) * factor + "px";
      element.style.width = w * factor + "px";
      element.style.height = h * factor + "px";
    }

    function topologyFor(layoutNodes, moving = []) {
      const primary = layoutNodes.find((node) => node.primary);
      const saved = state.config.topology?.links ?? [];
      const ids = new Set(layoutNodes.map(({ id }) => id));
      if (primary) ids.add("display:primary");
      const suspended = saved.filter((link) => [link.from, link.to].some((id) => id.startsWith("display:") && !ids.has(id))
        && [link.from, link.to].every((id) => !id.startsWith("peer:")
          || (ids.has(id) && !edits.has(id) && !moving.includes(id))));
      return { primary, saved, suspended, result: buildLayout(layoutNodes, state.config.edge?.cornerDp ?? 24, suspended) };
    }

    function inspect() {
      const { primary, saved, suspended, result } = topologyFor(nodes, [drag?.node.id, nudge?.id]);
      const connected = new Set(saved.flatMap((link) => [link.from, link.to]));
      const unlinked = nodes.some((node) => node.remote && !connected.has(node.id));
      const pending = edits.size > 0 || drag?.moved || Boolean(nudge) || unlinked ||
        (!result.error && signature(result.links, primary) !== signature(saved, primary));
      const prompt = unlinked ? "新配对设备已放入画布，拖动后自动保存。" : "调整屏幕位置后自动保存。";
      const message = result.error || error || (saving ? "正在保存排布…" : pending ? prompt
        : suspended.length ? "部分接缝正在等待屏幕重连" : "");
      status.textContent = t(message);
      status.dataset.pending = String(Boolean(pending));
      status.dataset.invalid = String(Boolean(result.error || error));
      retry.hidden = !error || !edits.size || Boolean(result.error);
      retry.disabled = saving || Boolean(drag || nudge);
      stage.querySelectorAll(".layout-seam").forEach((line) => line.remove());
      for (const link of (pending ? result.links : saved) ?? []) {
        const from = sourceOf(link.from) ?? (link.from === "display:primary" ? primary : null);
        if (!from || (!sourceOf(link.to) && !(link.to === "display:primary" && primary))) continue;
        const [x, y, w, h] = from.rect;
        const side = link.fromSide;
        const v = vertical(side);
        const start = (v ? h : w) * link.fromSpan[0] / 65535;
        const length = (v ? h : w) * (link.fromSpan[1] - link.fromSpan[0]) / 65535;
        const rect = v ? [side === "left" ? x : x + w, y + start, 3 / factor, length]
          : [x + start, side === "top" ? y : y + h, length, 3 / factor];
        const line = document.createElement("div");
        line.className = "layout-seam";
        placeElement(line, rect);
        stage.append(line);
      }
    }

    function choose(id) {
      selected = id;
      for (const [nodeID, card] of cards) card.setAttribute("aria-pressed", String(nodeID === id));
    }

    function draw() {
      for (const node of nodes) {
        const card = cards.get(node.id);
        if (card) placeElement(card, node.rect);
      }
      inspect();
    }

    function rebuild() {
      const focused = cards.get(selected) === document.activeElement;
      fit();
      cards.clear();
      stage.replaceChildren();
      for (const node of nodes) {
        const card = document.createElement(node.remote ? "button" : "div");
        card.className = "layout-screen";
        card.dataset.remote = String(Boolean(node.remote));
        card.dataset.primary = String(Boolean(node.primary));
        card.dataset.disabled = String(Boolean(node.disabled));
        const label = document.createElement("strong");
        label.textContent = node.name;
        const hint = document.createElement("span");
        hint.textContent = node.hint;
        card.append(label);
        if (node.displayName) {
          const display = document.createElement("small");
          display.textContent = node.displayName;
          card.append(display);
        }
        card.append(hint);
        card.title = [node.primary && t("主显示器"), node.name, node.displayName, node.hint,
          node.disabled && t("已停用")].filter(Boolean).join(" · ");
        card.setAttribute("aria-label", card.title);
        if (node.remote) {
          const connection = document.createElement("span");
          connection.textContent = t(node.disabled ? "已停用" : node.online ? "在线" : "离线");
          card.append(connection);
          card.type = "button";
          card.addEventListener("focus", () => choose(node.id));
          card.addEventListener("click", () => choose(node.id));
          card.addEventListener("keydown", (event) => {
            const direction = { ArrowLeft: [-1, 0], ArrowRight: [1, 0], ArrowUp: [0, -1], ArrowDown: [0, 1] }[event.key];
            if (!direction || drag || (nudge && nudge !== node)) return;
            event.preventDefault();
            nudge = node;
            const step = event.shiftKey ? 10 : 1;
            node.rect[0] += direction[0] * step;
            node.rect[1] += direction[1] * step;
            fit();
            draw();
          });
          const finishNudge = () => {
            if (nudge !== node) return;
            nudge = undefined;
            commit(node);
          };
          card.addEventListener("keyup", (event) => {
            if (event.key.startsWith("Arrow")) finishNudge();
          });
          card.addEventListener("blur", () => {
            if (nudge !== node) return;
            nudge = undefined;
            refresh();
          });
          card.addEventListener("pointerdown", (event) => {
            if (event.button !== 0 || nudge || drag) return;
            choose(node.id);
            card.focus({ preventScroll: true });
            drag = { id: event.pointerId, node, start: [event.clientX, event.clientY], original: [...node.rect], moved: false };
            card.setPointerCapture(event.pointerId);
            card.dataset.dragging = "true";
          });
          card.addEventListener("pointermove", (event) => {
            if (drag?.id !== event.pointerId) return;
            const dx = event.clientX - drag.start[0], dy = event.clientY - drag.start[1];
            if (!drag.moved && Math.hypot(dx, dy) < 3) return;
            drag.moved = true;
            const [x, y, w, h] = drag.original;
            node.rect = snap([x + dx / factor, y + dy / factor, w, h], nodes.filter((item) => item !== node), 11 / factor);
            draw();
          });
          const finish = (event) => {
            if (drag?.id !== event.pointerId) return;
            const changed = event.type === "pointerup" && drag.moved;
            if (!changed) node.rect = drag.original;
            drag = undefined;
            delete card.dataset.dragging;
            if (changed) commit(node);
            else {
              refresh();
              if (!error) void flush();
            }
          };
          card.addEventListener("pointerup", finish);
          card.addEventListener("pointercancel", finish);
          card.addEventListener("lostpointercapture", finish);
        }
        cards.set(node.id, card);
        stage.append(card);
      }
      choose(cards.has(selected) ? selected : undefined);
      if (focused) cards.get(selected)?.focus({ preventScroll: true });
      draw();
    }

    function pruneEdits() {
      for (const id of edits.keys()) {
        if (!Object.hasOwn(state.devices?.trusted ?? {}, id.slice(5))) edits.delete(id);
      }
    }

    function refresh() {
      if (drag || nudge || section.hidden) return;
      pruneEdits();
      nodes = model(state);
      rebuild();
    }

    function commit(node) {
      edits.set(node.id, [...node.rect]);
      error = "";
      refresh();
      void flush();
    }

    async function flush() {
      if (saving || !edits.size || !state?.config?.schemaVersion) return;
      saving = true;
      error = "";
      let retries = 1;
      try {
        while (edits.size && state?.config?.schemaVersion) {
          pruneEdits();
          if (!edits.size) break;
          const { result } = topologyFor(model(state));
          if (result.error) break;
          const sent = new Map(edits);
          const revision = state.configRevision;
          if (!section.hidden) inspect();
          try {
            const next = await request(saveRequest(revision, result));
            // A newer edit of the same screen owns a different rect.
            for (const [id, rect] of sent) if (edits.get(id) === rect) edits.delete(id);
            applyState(next);
            refresh();
            retries = 1;
          } catch (failure) {
            try {
              const latest = await request({ action: "kvm.state" });
              applyState(latest);
            } catch { /* Keep the unsaved edits and report the save failure. */ }
            if (state?.configRevision !== revision && retries > 0) {
              retries--;
              continue;
            }
            error = failure?.message || "无法保存排布";
            break;
          }
        }
      } finally {
        saving = false;
        if (!section.hidden) inspect();
      }
    }

    retry.addEventListener("click", () => flush());
    new ResizeObserver(() => { if (!section.hidden && state) { fit(); draw(); } }).observe(viewport);

    return {
      closeReady: () => !saving,
      update(kvm, locale, visible = true) {
        const config = kvm?.config ?? {};
        if (kvm) state = kvm;
        if (!visible || !config.schemaVersion || kvm.role === "receiver" ||
            !Object.keys(kvm.devices?.trusted ?? {}).length) {
          const capture = drag && { id: drag.id, card: cards.get(drag.node.id) };
          drag = nudge = undefined;
          section.hidden = true;
          if (capture?.card?.hasPointerCapture?.(capture.id)) capture.card.releasePointerCapture(capture.id);
          refreshKey = "";
          return;
        }
        section.hidden = false;
        const key = JSON.stringify([kvm.configRevision, config.revision, config.topology, config.edge, config.devices, kvm.displays,
          kvm.devices?.trusted, Object.entries(kvm.deviceStates ?? {}).map(([id, state]) => [id, state.session, state.peerScreen]), locale]);
        if (key === refreshKey) return;
        refreshKey = key;
        refresh();
      },
    };
  }

  const api = { dimensions, dock, snap, buildLayout, saveRequest, create };
  if (typeof module === "object" && module.exports) module.exports = api;
  else root.keyArcLayout = api;
})(globalThis);
