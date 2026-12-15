// Ogg Vorbis for the page. WebKit on iOS decodes Opus, MP3, AAC, WAV and FLAC but not Vorbis in an Ogg file, which
// is how RPG Maker MV ships every sound. Vorbis bytes handed to decodeAudioData go to OmniPlay (POST
// /__omniplay/decode-audio), which answers with PCM WAV that WebKit decodes. MV reads its loop points from the
// original bytes before decoding, so loops survive. Media elements pointed at .ogg ask for the same file's decoded
// form (?omniplay=pcm); the host returns the file unchanged when it is not Vorbis.
(() => {
  // Everything a page plays reaches the speaker through one node in front of the real destination. Normally a
  // limiter: games stack music and several sound effects past full scale (more so at fast forward), and WebKit clips
  // the sum hard, which is heard as crackle. Scripted test runs get a silent gain instead.
  const muted = __OMNIPLAY_PROFILE__.muted;
  const Ctx = window.BaseAudioContext || window.AudioContext || window.webkitAudioContext;
  const real = Ctx && Object.getOwnPropertyDescriptor(Ctx.prototype, "destination");
  if (real && real.get) {
    Object.defineProperty(Ctx.prototype, "destination", { configurable: true, get() {
      const out = real.get.call(this);
      if (window.OfflineAudioContext && this instanceof OfflineAudioContext) return out;
      if (!this.__omniplayOut) {
        let node;
        if (muted) {
          node = this.createGain();
          node.gain.value = 0;
        } else {
          node = this.createDynamicsCompressor();
          node.threshold.value = -3;
          node.knee.value = 0;
          node.ratio.value = 20;
          node.attack.value = 0.003;
          node.release.value = 0.25;
        }
        node.connect(out);
        this.__omniplayOut = node;
      }
      return this.__omniplayOut;
    } });
  }
  if (muted) {
    const play = HTMLMediaElement.prototype.play;
    HTMLMediaElement.prototype.play = function (...args) { this.muted = true; return play.apply(this, args); };
    // After load: at document start the isolated world's console capture may not be listening yet.
    window.addEventListener("load", () => console.info("OmniPlay: sound muted for this run (--mute-audio)"));
  }
  const ENDPOINT = "/__omniplay/decode-audio";
  const isOggVorbis = (buffer) => {
    if (!(buffer instanceof ArrayBuffer) || buffer.byteLength < 28) return false;
    const b = new Uint8Array(buffer, 0, Math.min(buffer.byteLength, 300));
    if (b[0] !== 0x4f || b[1] !== 0x67 || b[2] !== 0x67 || b[3] !== 0x53) return false;
    const start = 27 + b[26];
    if (b.length < start + 7) return false;
    return b[start] === 0x01 &&
      String.fromCharCode(b[start + 1], b[start + 2], b[start + 3], b[start + 4], b[start + 5], b[start + 6]) === "vorbis";
  };

  // Small sound effects (battles, menus) are re-fetched and re-decoded by RPG Maker MV on every play. Cache their
  // immutable AudioBuffers per AudioContext up to 12 MB (skipping large BGMs) so rapid battle SEs don't churn RAM.
  const MAX_CACHE_BYTES = 12 * 1024 * 1024;
  const MAX_ENTRY_BYTES = 2 * 1024 * 1024;
  const MAX_OGG_BYTES = 256 * 1024;
  const audioCaches = new WeakMap();
  const clearableCaches = new Set();
  const hashBytes = (buffer) => {
    const bytes = new Uint8Array(buffer);
    let h = 2166136261;
    const step = Math.max(1, Math.floor(bytes.length / 4096));
    for (let i = 0; i < bytes.length; i += step) { h ^= bytes[i]; h = Math.imul(h, 16777619); }
    return bytes.length + ":" + (h >>> 0).toString(16);
  };
  const cacheFor = (ctx) => {
    let state = audioCaches.get(ctx);
    if (!state) {
      state = { map: new Map(), bytes: 0 };
      audioCaches.set(ctx, state);
      clearableCaches.add(new WeakRef(state));
    }
    return state;
  };
  document.addEventListener("omniplay:trimcaches", () => {
    for (const ref of clearableCaches) {
      const state = ref.deref();
      if (!state) { clearableCaches.delete(ref); continue; }
      state.map.clear();
      state.bytes = 0;
    }
  });

  const Base = window.BaseAudioContext || window.AudioContext || window.webkitAudioContext;
  const targets = [Base, window.webkitAudioContext, window.webkitOfflineAudioContext].filter((c) => c && c.prototype && c.prototype.decodeAudioData);
  for (const Ctx of new Set(targets)) {
    const original = Ctx.prototype.decodeAudioData;
    if (original.__omniplay) continue;
    const patched = function (buffer, success, failure) {
      if (!isOggVorbis(buffer)) return original.call(this, buffer, success, failure);
      const context = this;
      const cacheable = buffer.byteLength <= MAX_OGG_BYTES && !(window.OfflineAudioContext && context instanceof OfflineAudioContext);
      const key = cacheable ? hashBytes(buffer) : null;
      const state = cacheable ? cacheFor(context) : null;
      if (state && state.map.has(key)) {
        const entry = state.map.get(key);
        state.map.delete(key);
        state.map.set(key, entry);
        const hit = Promise.resolve(entry.audio);
        if (success || failure) hit.then(success, failure);
        return hit;
      }
      const promise = fetch(ENDPOINT, { method: "POST", body: buffer, headers: { "Content-Type": "application/ogg" } })
        .then((response) => { if (!response.ok) throw new DOMException("OmniPlay could not decode this audio", "EncodingError"); return response.arrayBuffer(); })
        .then((wav) => new Promise((resolve, reject) => original.call(context, wav, resolve, reject)))
        .then((audio) => {
          if (state && audio) {
            const bytes = (audio.length || 0) * (audio.numberOfChannels || 1) * 4;
            if (bytes > 0 && bytes <= MAX_ENTRY_BYTES) {
              if (state.map.has(key)) { state.bytes -= state.map.get(key).bytes; state.map.delete(key); }
              state.map.set(key, { audio, bytes });
              state.bytes += bytes;
              for (const [oldKey, old] of state.map) {
                if (state.bytes <= MAX_CACHE_BYTES) break;
                state.map.delete(oldKey);
                state.bytes -= old.bytes;
              }
            }
          }
          return audio;
        });
      if (success || failure) promise.then(success, failure);
      return promise;
    };
    patched.__omniplay = true;
    Ctx.prototype.decodeAudioData = patched;
  }

  const rewrite = (value) => {
    try {
      const url = new URL(String(value), location.href);
      if (url.origin !== location.origin || !/\.(ogg|oga)$/i.test(url.pathname) || url.searchParams.has("omniplay")) return value;
      url.searchParams.set("omniplay", "pcm");
      return url.href;
    } catch (_) { return value; }
  };
  // WebKit's Now Playing bookkeeping walks every live media element on each play, pause and end, and for each one
  // walks them all again. Twine games keep a preloaded <audio> per sound and clone one per play, so a long session
  // holds hundreds: the page then burns a whole core and a tap waits seconds. A detached <audio> that has ended, or
  // never started, moves after IDLE_MS into a document with no page, where WebKit forgets it; play() or cloneNode()
  // brings it back first (a clone made there could never play).
  const IDLE_MS = 3000;
  const inert = document.implementation.createHTMLDocument("");
  const tracked = new Set(), known = new WeakSet(), seen = new WeakMap();
  const track = (el) => {
    if (!(el instanceof HTMLAudioElement) || known.has(el)) return;
    known.add(el);
    seen.set(el, Date.now());
    tracked.add(new WeakRef(el));
  };
  const unpark = (el) => {
    seen.set(el, Date.now());
    if (el.ownerDocument === inert) document.adoptNode(el);
  };
  setInterval(() => {
    const now = Date.now();
    for (const ref of tracked) {
      const el = ref.deref();
      if (!el) { tracked.delete(ref); continue; }
      if (el.ownerDocument === inert) continue;
      if (!el.paused || el.networkState === HTMLMediaElement.NETWORK_LOADING) { seen.set(el, now); continue; }
      if (now - seen.get(el) >= IDLE_MS && (el.ended || el.currentTime === 0) && !el.isConnected) inert.adoptNode(el);
    }
  }, 2000);
  const media = window.HTMLMediaElement && HTMLMediaElement.prototype;
  const src = media && Object.getOwnPropertyDescriptor(media, "src");
  if (src && src.set) {
    Object.defineProperty(media, "src", { configurable: true, enumerable: src.enumerable, get: src.get,
      set(value) { track(this); unpark(this); src.set.call(this, rewrite(value)); } });
  }
  const sourceProto = window.HTMLSourceElement && HTMLSourceElement.prototype;
  const sourceSrc = sourceProto && Object.getOwnPropertyDescriptor(sourceProto, "src");
  if (sourceSrc && sourceSrc.set) {
    Object.defineProperty(sourceProto, "src", { configurable: true, enumerable: sourceSrc.enumerable, get: sourceSrc.get,
      set(value) { sourceSrc.set.call(this, rewrite(value)); } });
  }
  const setAttribute = Element.prototype.setAttribute;
  Element.prototype.setAttribute = function (name, value) {
    if (String(name).toLowerCase() === "src" && (this instanceof HTMLMediaElement || this instanceof HTMLSourceElement)) {
      value = rewrite(value);
      if (this instanceof HTMLMediaElement) {
        track(this);
        unpark(this);
      }
    }
    return setAttribute.call(this, name, value);
  };
  if (media) {
    const play = media.play, clone = media.cloneNode;
    media.play = function (...args) { track(this); unpark(this); return play.apply(this, args); };
    media.cloneNode = function (...args) { unpark(this); return clone.apply(this, args); };
  }
  const NativeAudio = window.Audio;
  if (NativeAudio) {
    const Audio = function (...args) { const el = new NativeAudio(...args); track(el); return el; };
    Audio.prototype = NativeAudio.prototype;
    window.Audio = Audio;
  }
})();
