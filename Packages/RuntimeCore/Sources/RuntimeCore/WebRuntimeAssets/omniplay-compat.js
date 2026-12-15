// Engine compatibility patches (page world), applied once the engine's globals exist.
(() => {
  const profile = __OMNIPLAY_PROFILE__;
  // Tyrano cancels every touchmove so the page cannot scroll. WebKit then drops the click of any tap whose finger
  // moved at all, and buttons stop answering. The web view never scrolls here, so those cancels are ignored.
  if (profile.ignoreTouchMoveCancel && window.TouchEvent) {
    const cancel = Event.prototype.preventDefault;
    TouchEvent.prototype.preventDefault = function () { if (this.type !== "touchmove") cancel.call(this); };
  }
  if (profile.devicePixelRatio) {
    try { Object.defineProperty(window, "devicePixelRatio", { configurable: true, get: () => profile.devicePixelRatio }); } catch (_) {}
  }

  // Bound MZ's cache references, not live textures: sprites and plugins may still use an evicted bitmap.
  // ponytail: this estimate is not a process/GPU memory cap; profile live ownership before adding stronger eviction.
  const installImageCache = () => {
    const IM = window.ImageManager;
    if (!profile.imageCacheCapMB || !IM || IM.__omniplayLRU || typeof IM.loadBitmapFromUrl !== "function" || !IM._cache) return false;
    const cap = profile.imageCacheCapMB * 1024 * 1024;
    const order = new Map(); // url → estimated bytes, insertion order = recency
    let total = 0;
    const evict = (target) => {
      for (const [url, bytes] of order) {
        if (total <= target) break;
        if (/(^|\/)img\/system\//.test(url)) continue;
        order.delete(url); total -= bytes;
        delete IM._cache[url];
      }
    };
    const original = IM.loadBitmapFromUrl.bind(IM);
    IM.loadBitmapFromUrl = function (url) {
      try {
        if (order.has(url)) { const bytes = order.get(url); order.delete(url); order.set(url, bytes); }
        const bitmap = original(url);
        if (bitmap && !order.has(url)) {
          order.set(url, 0);
          const account = () => {
            const bytes = (bitmap.width || 0) * (bitmap.height || 0) * 4;
            if (order.has(url)) { total += bytes - order.get(url); order.set(url, bytes); }
            if (total > cap) evict(cap);
          };
          if (typeof bitmap.addLoadListener === "function") bitmap.addLoadListener(account); else account();
        }
        return bitmap;
      } catch (err) {
        console.error("OmniPlay image cache wrapper disabled: " + err);
        IM.loadBitmapFromUrl = original;
        return original(url);
      }
    };
    IM.__omniplayLRU = { size: () => total, trim: () => evict(cap / 4) };
    document.addEventListener("omniplay:trimcaches", () => IM.__omniplayLRU.trim());
    return true;
  };

  // RPG Maker MV (PixiJS 4): Community_Basic raises ImageCache.limit to 20 MPix (~240 MB with CPU + Metal textures),
  // ImageCache._truncateCache never disposes evicted WebGL BaseTextures (leaving renderer.textureGC._managedTextures
  // pinning both GPU textures and Image elements until the 600-frame sweep), and scene termination never zeroes
  // private <canvas> backing stores (Window.contents, HUD backdrops, Snapshots). On iOS WKWebView that kills
  // WebContent via Jetsam within minutes.
  const installMVMemory = () => {
    const IM = window.ImageManager, IC = window.ImageCache, B = window.Bitmap;
    if (!IM || !IC || !B || !IM._imageCache || IM.__omniplayMVMemory) return false;
    IM.__omniplayMVMemory = true;
    // Pixel cap: 8 MPix default (~32 MB RGBA, ~64–96 MB with GPU textures); explicit imageCacheCapMB scales it.
    const capPixels = profile.imageCacheCapMB ? Math.max(4000000, Math.round(profile.imageCacheCapMB * 40000)) : 8000000;
    const clampLimit = () => { if (IC.limit > capPixels) IC.limit = capPixels; };
    clampLimit();

    const disposeGPU = (bitmap) => {
      try { if (bitmap && bitmap.__baseTexture) bitmap.__baseTexture.dispose(); } catch (_) {}
    };
    const releasePrivateBitmap = (bitmap) => {
      if (!bitmap || bitmap._url || bitmap._image) return;
      if ((bitmap.width || 0) * (bitmap.height || 0) <= 4) return;
      try {
        const bt = bitmap.__baseTexture;
        if (bt) { bt.destroy(); bt.hasLoaded = false; }
      } catch (_) {}
      try { if (bitmap.__canvas) { bitmap.__canvas.width = 0; bitmap.__canvas.height = 0; } } catch (_) {}
      bitmap.__baseTexture = null;
      bitmap.__canvas = null;
      bitmap.__context = null;
    };

    // Dispose evicted GPU textures immediately on cache truncation so _managedTextures drops its strong ref.
    const origTruncate = IC.prototype._truncateCache;
    if (typeof origTruncate === "function") {
      IC.prototype._truncateCache = function () {
        clampLimit();
        const items = this._items || {};
        const before = Object.keys(items);
        const bitmaps = before.map((k) => items[k] && items[k].bitmap);
        origTruncate.call(this);
        const after = this._items || {};
        let evicted = 0;
        for (let i = 0; i < before.length; i++) {
          if (!after[before[i]] && bitmaps[i]) { disposeGPU(bitmaps[i]); evicted++; }
        }
        if (evicted > 0 && window.Graphics && typeof Graphics.callGC === "function") {
          try { Graphics.callGC(); } catch (_) {}
        }
      };
    }

    // Walk the outgoing scene before YEP_CoreEngine's clearChildren() detaches it, then release its private canvases
    // only after SceneManager.changeScene completes (after subclass terminate() / snapForBackground() and new scene create()).
    const collectPrivate = (root, out) => {
      const seen = new Set();
      const stack = [root];
      while (stack.length) {
        const node = stack.pop();
        if (!node || typeof node !== "object" || seen.has(node)) continue;
        seen.add(node);
        for (const prop of ["bitmap", "_bitmap", "contents"]) {
          const b = node[prop];
          if (b instanceof B && !b._url && !b._image) out.add(b);
        }
        if (Array.isArray(node.children)) {
          for (let i = 0; i < node.children.length; i++) stack.push(node.children[i]);
        }
      }
    };
    const hookScene = () => {
      const S = window.SceneManager;
      if (S && !S.__omniplayChange && typeof S.changeScene === "function") {
        S.__omniplayChange = true;
        const origChange = S.changeScene;
        S.changeScene = function () {
          const prev = this._scene;
          const willChange = Boolean(prev && this.isSceneChanging?.() && !this.isCurrentSceneBusy?.());
          const dead = new Set();
          if (willChange) {
            try { collectPrivate(prev, dead); } catch (_) {}
          }
          try {
            return origChange.call(this);
          } finally {
            if (willChange && this._scene !== prev && dead.size) {
              const keep = new Set();
              const items = IM._imageCache && IM._imageCache._items;
              if (items) for (const k of Object.keys(items)) if (items[k] && items[k].bitmap) keep.add(items[k].bitmap);
              if (this._backgroundBitmap) keep.add(this._backgroundBitmap);
              if (this._scene) {
                try { collectPrivate(this._scene, keep); } catch (_) {}
              }
              for (const b of dead) if (!keep.has(b)) releasePrivateBitmap(b);
              if (window.Graphics && typeof Graphics.callGC === "function") {
                try { Graphics.callGC(); } catch (_) {}
              }
            }
          }
        };
      }
      if (S && !S.__omniplaySnap && typeof S.snapForBackground === "function") {
        S.__omniplaySnap = true;
        const origSnap = S.snapForBackground;
        S.snapForBackground = function () {
          const prev = this._backgroundBitmap;
          origSnap.call(this);
          if (prev && prev !== this._backgroundBitmap) {
            const live = new Set();
            if (this._scene) {
              try { collectPrivate(this._scene, live); } catch (_) {}
            }
            if (!live.has(prev)) releasePrivateBitmap(prev);
          }
        };
      }
    };
    hookScene();
    window.addEventListener("load", () => { clampLimit(); hookScene(); });

    const trim = () => {
      const prev = IC.limit;
      IC.limit = Math.max(2000000, Math.floor(capPixels / 4));
      try { IM._imageCache._truncateCache(); } catch (_) {}
      IC.limit = Math.min(prev, capPixels);
      if (window.Graphics && typeof Graphics.callGC === "function") {
        try { Graphics.callGC(); } catch (_) {}
      }
    };
    document.addEventListener("omniplay:trimcaches", trim);
    return true;
  };

  // Sweep unused PixiJS 4 GPU textures every ~1 s (60 frames) instead of every 10 s (600 frames).
  const tuneTextureGC = () => {
    const G = window.Graphics;
    if (!G || G.__omniplayTextureGC || typeof G._createRenderer !== "function") return false;
    G.__omniplayTextureGC = true;
    const apply = () => {
      const gc = G._renderer && G._renderer.textureGC;
      if (gc) gc.checkCountMax = 60;
    };
    const orig = G._createRenderer;
    G._createRenderer = function () {
      const res = orig.apply(this, arguments);
      apply();
      return res;
    };
    apply();
    return true;
  };

  // TyranoScript desktop builds may save to files through Electron's studio_api (or NW.js fs), which WebKit lacks.
  // Those saves go to web storage instead, which the storage mirror already carries to the host.
  const patchTyrano = () => {
    const $ = window.jQuery;
    if (!$ || $.__omniplayStorage || typeof $.setStorageFile !== "function" || window.studio_api) return;
    $.__omniplayStorage = true;
    for (const [name, typeAt] of [["setStorage", 2], ["getStorage", 1], ["removeStorage", 1]]) {
      const original = $[name];
      if (typeof original !== "function") continue;
      $[name] = function (...args) {
        if (args[typeAt] === "file") args[typeAt] = "webstorage";
        return original.apply(this, args);
      };
    }
  };

  // Fill: MV/MZ scale to cover the screen instead of fitting it. The canvas is placed by pixel offsets, not a
  // transform, because the engines map touches through offsetLeft/offsetTop and _realScale.
  const installFill = () => {
    const G = window.Graphics;
    if (!profile.fill || !G || G.__omniplayFill || typeof G._updateRealScale !== "function" || typeof G._centerElement !== "function") return;
    G.__omniplayFill = true;
    const fit = G._updateRealScale, center = G._centerElement;
    G._updateRealScale = function () {
      fit.call(this);
      if (this._stretchEnabled) this._realScale = Math.max(window.innerWidth / this._width, window.innerHeight / this._height);
    };
    G._centerElement = function (el) {
      center.call(this, el);
      const w = this._width * this._realScale, h = this._height * this._realScale;
      Object.assign(el.style, { margin: "0", right: "auto", bottom: "auto",
        left: (window.innerWidth - w) / 2 + "px", top: (window.innerHeight - h) / 2 + "px" });
    };
    if (typeof G._updateAllElements === "function" && G._canvas) G._updateAllElements();
  };

  // On Mobile Safari MV reads input before each frame, and plugins that replace updateMain (YEP_FpsSynchOption) read
  // it again, which drops every tap and key press. The desktop loop reads it once per update at a fixed 60 Hz.
  const installDesktopLoop = () => {
    const S = window.SceneManager;
    if (typeof Utils === "undefined" || Utils.RPGMAKER_NAME !== "MV" || Utils.__omniplayLoop || !S ||
      typeof S._getTimeInMsWithoutMobileSafari !== "function") return;
    Utils.__omniplayLoop = true;
    Utils.isMobileSafari = () => false;
    // rpg_managers.js starts this clock at load only off Mobile Safari; without it the loop never runs.
    if (typeof S._currentTime !== "number") { S._currentTime = S._getTimeInMsWithoutMobileSafari(); S._accumulator = 0; }
  };

  const signalQuit = () => { try { document.dispatchEvent(new Event("omniplay:quit")); } catch (_) {} };
  try { window.close = signalQuit; } catch (_) {}

  const patch = () => {
    patchTyrano();
    if (typeof Utils !== "undefined") {
      if (Utils.canPlayWebm) Utils.canPlayWebm = () => false;
      if (Utils.isMobileDevice) Utils.isMobileDevice = () => true;
    }
    if (typeof Graphics !== "undefined" && Graphics.canPlayVideoType && !Graphics.__omniplayVideoType) {
      Graphics.__omniplayVideoType = true;
      const orig = Graphics.canPlayVideoType.bind(Graphics);
      Graphics.canPlayVideoType = (t) => !/webm/i.test(t) && orig(t);
    }
    if (typeof SceneManager !== "undefined") {
      if (profile.isGameActivePatch) SceneManager.isGameActive = () => true;
      if (!SceneManager.__omniplayQuit && typeof SceneManager.terminate === "function") {
        SceneManager.__omniplayQuit = true;
        const origTerminate = SceneManager.terminate;
        SceneManager.terminate = function () { try { origTerminate.call(this); } catch (_) {} signalQuit(); };
      }
    }
    if (profile.audioFileExtOgg && typeof AudioManager !== "undefined") AudioManager.audioFileExt = () => ".ogg";
    installImageCache();
    installMVMemory();
    tuneTextureGC();
    installFill();
    installDesktopLoop();
    if (typeof SceneManager !== "undefined" && SceneManager.run && !SceneManager.__omniplayBooted) {
      SceneManager.__omniplayBooted = true;
      try { document.dispatchEvent(new Event("omniplay:booted")); } catch (_) {}
    }
  };
  let tries = 0;
  const done = () => {
    const IM = window.ImageManager;
    const memReady = IM && (IM.__omniplayLRU || (IM.__omniplayMVMemory && window.Graphics?.__omniplayTextureGC));
    return Boolean(memReady && window.SceneManager?.__omniplayBooted);
  };
  const timer = setInterval(() => { patch(); if (done() || ++tries > 600) clearInterval(timer); }, 50);
  document.addEventListener("DOMContentLoaded", patch);
  window.addEventListener("load", () => { patch(); setTimeout(() => clearInterval(timer), 2000); });
  // An MV game that asks for the canvas renderer (Community_Basic's renderingMode) draws every sprite on the CPU and
  // crawls on a phone. Plugins set that choice while loading, so it is replaced once they all have, before MV boots.
  window.addEventListener("load", () => {
    const S = window.SceneManager;
    if (typeof Utils === "undefined" || Utils.RPGMAKER_NAME !== "MV" || !S || typeof S.preferableRendererType !== "function") return;
    const pick = S.preferableRendererType;
    S.preferableRendererType = function () { const r = pick.call(this); return r === "canvas" ? "auto" : r; };
  });
  patch();
})();
