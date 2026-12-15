// Input bridge (page world). The host batches GameInputEvents once per frame and delivers them as one DOM event
// carrying a JSON array; this turns them into real KeyboardEvent / MouseEvent dispatches and feeds a
// navigator.getGamepads() polyfill (one standard-mapping pad) so engines poll a physical controller natively.
(() => {
  const BUTTON = { a: 0, b: 1, x: 2, y: 3, leftShoulder: 4, rightShoulder: 5, leftTrigger: 6, rightTrigger: 7, options: 8, menu: 9,
    leftThumbstickButton: 10, rightThumbstickButton: 11, dpadUp: 12, dpadDown: 13, dpadLeft: 14, dpadRight: 15, home: 16 };
  const AXIS = { leftX: 0, leftY: 1, rightX: 2, rightY: 3 };
  const MOUSE_BUTTON = { primary: 0, middle: 1, secondary: 2 };
  const pad = { id: "OmniPlay Controller (STANDARD GAMEPAD)", index: 0, connected: true, mapping: "standard", timestamp: 0,
    axes: [0, 0, 0, 0], buttons: Array.from({ length: 17 }, () => ({ pressed: false, touched: false, value: 0 })) };
  let padActive = false, errorLogged = false;
  const activatePad = () => {
    if (padActive) return;
    padActive = true;
    navigator.getGamepads = () => [pad];
    try { window.dispatchEvent(new Event("gamepadconnected")); } catch (_) {}
  };
  const keyTarget = () => {
    const ruffle = window.__omniplayRufflePlayer;
    if (ruffle && ruffle.isConnected) {
      if (document.activeElement !== ruffle) { try { ruffle.focus({ preventScroll: true }); } catch (_) {} }
      return ruffle;
    }
    return document;
  };
  const key = (e) => {
    const init = { key: e.key, code: e.code, keyCode: e.keyCode, which: e.keyCode, bubbles: true, cancelable: true, composed: true };
    const ev = new KeyboardEvent(e.down ? "keydown" : "keyup", init);
    for (const name of ["keyCode", "which"]) { try { Object.defineProperty(ev, name, { get: () => e.keyCode }); } catch (_) {} }
    keyTarget().dispatchEvent(ev);
  };
  const deepElementFromPoint = (x, y) => {
    let el = document.elementFromPoint(x, y);
    while (el && el.shadowRoot && typeof el.shadowRoot.elementFromPoint === "function") {
      const inner = el.shadowRoot.elementFromPoint(x, y);
      if (!inner || inner === el) break;
      el = inner;
    }
    return el || document.body || document;
  };
  const mouse = (type, e) => {
    const init = { clientX: e.x, clientY: e.y, screenX: e.x, screenY: e.y, button: MOUSE_BUTTON[e.button] ?? 0,
      buttons: type === "mouseup" ? 0 : (e.button === "secondary" ? 2 : e.button === "middle" ? 4 : 1),
      bubbles: true, cancelable: true, composed: true };
    const target = deepElementFromPoint(e.x, e.y);
    try { target.dispatchEvent(new PointerEvent(type.replace("mouse", "pointer"), { ...init, pointerId: 1, pointerType: "mouse", isPrimary: true })); } catch (_) {}
    target.dispatchEvent(new MouseEvent(type, init));
  };
  const apply = (e) => {
    switch (e.t) {
      case "key": key(e); break;
      case "pointer": mouse(e.phase === "move" ? "mousemove" : e.phase === "down" ? "mousedown" : "mouseup", e); break;
      case "pad": { activatePad(); const i = BUTTON[e.button]; if (i !== undefined) { pad.buttons[i] = { pressed: e.pressed, touched: e.pressed, value: e.pressed ? 1 : 0 }; pad.timestamp = performance.now(); } break; }
      case "axis": { activatePad(); const i = AXIS[e.axis]; if (i !== undefined) { pad.axes[i] = i === 1 || i === 3 ? -e.value : e.value; pad.timestamp = performance.now(); } break; }
      case "text": {
        const text = String(e.text);
        const el = document.activeElement;
        if (el && (el.tagName === "INPUT" || el.tagName === "TEXTAREA")) {
          const start = el.selectionStart ?? el.value.length;
          const end = el.selectionEnd ?? el.value.length;
          if (typeof el.setRangeText === "function") el.setRangeText(text, start, end, "end");
          else el.value = el.value.slice(0, start) + text + el.value.slice(end);
          el.dispatchEvent(new Event("input", { bubbles: true }));
        } else {
          for (const ch of text) {
            const code = ch.charCodeAt(0);
            document.dispatchEvent(new KeyboardEvent("keydown", { key: ch, keyCode: code, which: code, bubbles: true }));
            document.dispatchEvent(new KeyboardEvent("keypress", { key: ch, charCode: code, keyCode: code, which: code, bubbles: true }));
            document.dispatchEvent(new KeyboardEvent("keyup", { key: ch, keyCode: code, which: code, bubbles: true }));
          }
        }
        break;
      }
    }
  };
  const deliver = (batch) => {
    if (!Array.isArray(batch)) return;
    for (const e of batch) {
      try { apply(e); } catch (err) {
        if (!errorLogged) { errorLogged = true; console.error("OmniPlay input dispatch failed: " + err); }
      }
    }
  };
  window.__omniplayInput = deliver;
  document.addEventListener("omniplay:input", (ev) => {
    try { deliver(typeof ev.detail === "string" ? JSON.parse(ev.detail) : ev.detail); } catch (_) {}
  });
})();
