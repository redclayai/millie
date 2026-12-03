import Foundation
import Combine

/// Swift-side state + plumbing for Millie's optional fingerprinting-noise
/// ("fingerprint shield") privacy feature.
///
/// ## Why this is an extension and not an `evaluateJavaScript` injection
/// A fingerprint defense MUST run at **`document_start`, in the page's MAIN
/// world, before any page script** — otherwise the page has already read
/// `canvas`/`WebGL`/`AudioContext` and the defense is theatre. Millie's overlay
/// has no `document_start` hook: every overlay JS injection
/// (`BrowserTab.applyBoosts`, media agent, context-menu hook) runs at
/// `didFinishNavigation` (document END), which is far too late.
///
/// The only document-start, MAIN-world path that does NOT require forking core
/// navigation/CDP infrastructure is Chromium's own **content-script pipeline**.
/// So this store generates a tiny MV3 extension whose single content script is
/// declared `run_at: document_start, world: MAIN` and loads it through the
/// extension-loading bridge Millie already exposes
/// (`MoriChromeExtensions.loadUnpacked(atPath:)`). No C++/navigation changes.
///
/// ## Config delivery (seed + allowlist)
/// A MAIN-world document-start script cannot read native config synchronously
/// (no `chrome.*`, no storage before page script). So the config is **baked
/// into the generated script**: the per-session seed and the per-site allowlist
/// are written into `inject.js` at generation time. Changing the allowlist (or
/// toggling the feature) regenerates the file and reloads the extension.
///
/// ## Defaults & reversibility
/// Off by default (the enable flag lives in `BrowserSettings.fingerprintNoise`,
/// default `false`). The per-site allowlist (same normalization + persistence
/// shape as `AdBlockStore`) names sites that get **no** noise, so breakage is
/// always reversible per-site without turning the feature off globally.
@MainActor
final class FingerprintNoiseStore: ObservableObject {
    static let shared = FingerprintNoiseStore()

    /// Manifest `name` of the generated shield extension. Used to find and
    /// remove any previously-loaded copy (robust against path-hash drift).
    static let shieldName = "Millie Fingerprint Shield"

    /// Hosts that get NO noise, normalized exactly like `AdBlockStore` /
    /// `SiteBrand.host` (lowercase, no trailing dot, no leading "www.").
    @Published private(set) var allowedHosts: Set<String>

    static let allowlistKey = "mori.fpNoiseAllowlist"

    /// Per-session seed: generated once per launch and held only in memory, so
    /// the same site sees a stable (but unique) fingerprint within a session and
    /// a fresh one next session. Reused across regenerations within the session.
    private let sessionSeed: UInt32

    /// Whether the feature is currently on. Mirrors
    /// `BrowserSettings.fingerprintNoise`; set via `setEnabled(_:)`.
    private var enabled = false

    /// Fixed on-disk location for the generated extension. A stable path keeps
    /// Chromium's path-derived extension id stable, so re-loading the same path
    /// replaces (rather than duplicates) the extension.
    private let extensionDir: URL

    /// Guards against overlapping retry chains when the extension system is not
    /// yet ready at launch.
    private var applyGeneration = 0

    private init() {
        let saved = UserDefaults.standard.stringArray(forKey: Self.allowlistKey) ?? []
        allowedHosts = Set(saved.compactMap(Self.normalize))
        sessionSeed = UInt32.random(in: 1...UInt32.max)

        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        extensionDir = base
            .appendingPathComponent("Millie", isDirectory: true)
            .appendingPathComponent("FingerprintShield", isDirectory: true)
    }

    // MARK: - Allowlist (mirrors AdBlockStore's shape)

    func isAllowed(host: String) -> Bool {
        guard let h = Self.normalize(host) else { return false }
        return allowedHosts.contains(h)
    }

    func setAllowed(_ allowed: Bool, host: String) {
        guard let h = Self.normalize(host) else { return }
        if allowed {
            allowedHosts.insert(h)
        } else {
            allowedHosts.remove(h)
        }
        persistAllowlist()
        apply()  // rebake the script so the allowlist takes effect now
    }

    /// Replace the whole allowlist (used by cross-Mac settings sync).
    func replaceAllowedHosts(_ hosts: [String]) {
        allowedHosts = Set(hosts.compactMap(Self.normalize))
        persistAllowlist()
        apply()
    }

    private func persistAllowlist() {
        UserDefaults.standard.set(allowedHosts.sorted(), forKey: Self.allowlistKey)
    }

    /// Must match `AdBlockStore.normalize` and `NormalizeHost` in
    /// mori_adblock.mm so the UI, the engine and the injected script agree.
    static func normalize(_ host: String) -> String? {
        var h = host.lowercased()
        if h.hasSuffix(".") { h.removeLast() }
        if h.hasPrefix("www.") { h.removeFirst(4) }
        return h.isEmpty ? nil : h
    }

    // MARK: - Enable / apply

    /// Called by `BrowserSettings.fingerprintNoise` (didSet) and once at
    /// startup so the persisted default is applied when the browser is ready.
    /// Always re-applies (even for no-op `false`) so a stale copy left by a
    /// previous session is cleaned up.
    func setEnabled(_ on: Bool) {
        enabled = on
        apply()
    }

    /// (Re)generate + (re)load, or unload, the shield extension to match the
    /// current enabled/allowlist/seed state. Safe to call repeatedly.
    ///
    /// Timing: `loadUnpacked` returns false until Chromium's extension system +
    /// active profile are ready, and Chromium re-loads a previously-persisted
    /// unpacked extension slightly AFTER startup too — so this self-retries with
    /// a short backoff both to land the load (when enabling) and to re-assert
    /// removal of a persisted copy (when disabling). A missed early attempt just
    /// means "not yet", never a browser-stability risk.
    func apply(retry: Int = 0) {
        if retry == 0 {
            applyGeneration += 1
        }
        let generation = applyGeneration

        removeExistingCopies()

        if enabled {
            if writeExtension(),
               MoriChromeExtensions.loadUnpacked(atPath: extensionDir.path) {
                return  // loaded; done
            }
        } else if retry >= 4 {
            return  // ~2s of re-assertion is enough to catch a persisted reload
        }

        guard retry < 20 else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)  // 0.5s backoff
            guard let self, self.applyGeneration == generation else { return }
            self.apply(retry: retry + 1)
        }
    }

    /// Remove any loaded copy of the shield (matched by manifest name, so it
    /// works regardless of the exact path-derived id). No-op before the
    /// extension system is ready (the list is simply empty then).
    private func removeExistingCopies() {
        for raw in MoriChromeExtensions.installedExtensions() {
            guard let dict = raw as? [String: Any],
                  (dict["name"] as? String) == Self.shieldName,
                  let id = dict["id"] as? String else { continue }
            _ = MoriChromeExtensions.uninstall(id: id)
        }
    }

    // MARK: - Extension generation

    /// Write manifest.json + inject.js (config baked in) to `extensionDir`.
    /// Returns false on any filesystem error (caller then skips loading).
    private func writeExtension() -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: extensionDir, withIntermediateDirectories: true)
            try Self.manifestJSON.write(
                to: extensionDir.appendingPathComponent("manifest.json"),
                atomically: true, encoding: .utf8)
            try injectJS().write(
                to: extensionDir.appendingPathComponent("inject.js"),
                atomically: true, encoding: .utf8)
            return true
        } catch {
            NSLog("MORI fp-shield: failed to write extension: %@",
                  error.localizedDescription)
            return false
        }
    }

    private static let manifestJSON = """
    {
      "manifest_version": 3,
      "name": "\(shieldName)",
      "version": "1.0",
      "description": "Adds mild, per-session noise to canvas, WebGL and audio readback to resist cross-site fingerprinting. Off by default; managed from Millie › Settings › Privacy. Allowlisted sites are untouched.",
      "content_scripts": [
        {
          "matches": ["http://*/*", "https://*/*"],
          "run_at": "document_start",
          "all_frames": true,
          "match_about_blank": true,
          "world": "MAIN",
          "js": ["inject.js"]
        }
      ]
    }
    """

    /// The generated MAIN-world payload: a config header (session seed +
    /// allowlist) followed by the static farble body.
    private func injectJS() -> String {
        let allowArray = allowedHosts.sorted()
            .map { "\"\(Self.escapeJS($0))\"" }
            .joined(separator: ",")
        let header = """
        (function(){
        "use strict";
        var SEED = \(sessionSeed);
        var ALLOW = [\(allowArray)];
        """
        return header + "\n" + Self.farbleBody + "\n})();\n"
    }

    private static func escapeJS(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
         .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// The MAIN-world farble logic. Pure function of `SEED` + `ALLOW` (defined
    /// by the generated header). All noise is keyed by a per-index hash so the
    /// same input read twice in one session yields the same farbled output
    /// (stable fingerprint) regardless of call order.
    ///
    /// Breakage is deliberately mild: canvas/WebGL get sparse ±1-LSB noise
    /// (sub-perceptual); audio read-back copies get ~1e-7 relative noise
    /// (sub-audible). Live audio buffers (`getChannelData`) and WebGL canvases
    /// without a preserved drawing buffer are left untouched to avoid
    /// corrupting playback / legitimate captures.
    private static let farbleBody = ##"""
    // Registrable-domain approximation (last two labels). No public-suffix list
    // is available in page world; good enough to group a site's subdomains.
    function regDomain(h){
      h = String(h||"").toLowerCase().replace(/\.$/,"");
      var p = h.split(".");
      return p.length <= 2 ? h : p.slice(-2).join(".");
    }
    var host = "";
    try { host = location.hostname || ""; } catch(e){}
    if (!host) return;
    var rd = regDomain(host);
    for (var ai=0; ai<ALLOW.length; ai++){
      var a = ALLOW[ai];
      if (a && (a === host || a === rd || host === "www."+a || host.endsWith("."+a))) return;
    }

    function strHash(s){
      var h = 2166136261 >>> 0;
      for (var i=0;i<s.length;i++){ h ^= s.charCodeAt(i); h = Math.imul(h,16777619) >>> 0; }
      return h >>> 0;
    }
    // Per-session x per-site base: same site+session -> identical noise stream.
    var BASE = (SEED ^ strHash(rd)) >>> 0;
    // Deterministic per-index hash. Stable across call order.
    function noiseAt(index){
      var x = (BASE + Math.imul(index >>> 0, 2654435761)) >>> 0;
      x ^= x >>> 15; x = Math.imul(x, 2246822519) >>> 0;
      x ^= x >>> 13; x = Math.imul(x, 3266489917) >>> 0;
      x ^= x >>> 16;
      return x >>> 0;
    }
    function define(obj,name,value){
      try { Object.defineProperty(obj,name,{value:value,writable:true,configurable:true}); }
      catch(e){ try { obj[name]=value; } catch(e2){} }
    }

    // ---- canvas 2D read-back ----
    function perturbImageData(data){
      var n = data.length; // RGBA
      for (var p=0, px=0; p<n; p+=4, px++){
        var r = noiseAt(px);
        if ((r % 17) !== 0) continue;       // sparse ~1/17 of pixels
        data[p]   ^= (r & 1);
        data[p+1] ^= ((r>>>1) & 1);
        data[p+2] ^= ((r>>>2) & 1);         // alpha untouched
      }
      return data;
    }
    var kindMap = (typeof WeakMap === "function") ? new WeakMap() : null;
    var CanvasProto = window.HTMLCanvasElement && HTMLCanvasElement.prototype;
    var CtxProto = window.CanvasRenderingContext2D && CanvasRenderingContext2D.prototype;

    if (CanvasProto && CanvasProto.getContext && kindMap){
      var origGetContext = CanvasProto.getContext;
      define(CanvasProto, "getContext", function(type){
        var ctx = origGetContext.apply(this, arguments);
        try {
          var k = kindMap.get(this);
          if (type === "2d") kindMap.set(this, "2d");
          else if (/webgl/i.test(String(type)) && k !== "2d") kindMap.set(this, "webgl");
        } catch(e){}
        return ctx;
      });
    }
    if (CtxProto && CtxProto.getImageData){
      var origGetImageData = CtxProto.getImageData;
      define(CtxProto, "getImageData", function(){
        var out = origGetImageData.apply(this, arguments);
        try { perturbImageData(out.data); } catch(e){}
        return out;
      });
    }
    // Copy a 2D canvas into an offscreen canvas, perturb, return it so
    // toDataURL/toBlob encode farbled bytes without mutating the visible canvas.
    // WebGL canvases are skipped (drawImage may read a cleared buffer) -- their
    // read-back is covered by readPixels below.
    function farbleTarget(canvas){
      try {
        if (kindMap && kindMap.get(canvas) === "webgl") return canvas;
        var w = canvas.width, h = canvas.height;
        if (!(w>0 && h>0)) return canvas;
        var off = document.createElement("canvas");
        off.width = w; off.height = h;
        var octx = off.getContext("2d");
        if (!octx) return canvas;
        octx.drawImage(canvas, 0, 0);
        var img = octx.getImageData(0,0,w,h);
        perturbImageData(img.data);
        octx.putImageData(img, 0, 0);
        return off;
      } catch(e){ return canvas; }
    }
    if (CanvasProto && CanvasProto.toDataURL){
      var origToDataURL = CanvasProto.toDataURL;
      define(CanvasProto, "toDataURL", function(){
        var t = farbleTarget(this);
        return origToDataURL.apply(t === this ? this : t, arguments);
      });
    }
    if (CanvasProto && CanvasProto.toBlob){
      var origToBlob = CanvasProto.toBlob;
      define(CanvasProto, "toBlob", function(cb){
        var t = farbleTarget(this);
        if (t === this) return origToBlob.apply(this, arguments);
        var rest = Array.prototype.slice.call(arguments, 1);
        return origToBlob.apply(t, [cb].concat(rest));
      });
    }

    // ---- WebGL ----
    function patchWebGL(proto){
      if (!proto) return;
      if (proto.readPixels){
        var origReadPixels = proto.readPixels;
        define(proto, "readPixels", function(x,y,w,h,fmt,type,pixels){
          origReadPixels.apply(this, arguments);
          try {
            if (pixels && pixels.length && pixels.BYTES_PER_ELEMENT === 1){
              for (var i=0;i<pixels.length;i++){
                var r = noiseAt(i);
                if ((r % 23) === 0) pixels[i] ^= (r & 1);
              }
            }
          } catch(e){}
        });
      }
      if (proto.getParameter){
        var origGetParameter = proto.getParameter;
        // 0x9245 UNMASKED_VENDOR_WEBGL, 0x9246 UNMASKED_RENDERER_WEBGL. Swap to
        // a plausible value chosen by the per-site seed so cross-site GPU
        // fingerprints diverge while staying a valid-looking string.
        var VENDORS = ["Google Inc. (Apple)","Google Inc. (Intel)","Google Inc. (AMD)","Apple"];
        var RENDERERS = [
          "ANGLE (Apple, ANGLE Metal Renderer: Apple M1, Unspecified Version)",
          "ANGLE (Apple, ANGLE Metal Renderer: Apple M2, Unspecified Version)",
          "ANGLE (Apple, ANGLE Metal Renderer: Apple M3, Unspecified Version)",
          "ANGLE (Intel, Intel(R) Iris(TM) Plus Graphics, OpenGL 4.1)"
        ];
        define(proto, "getParameter", function(p){
          if (p === 0x9245) return VENDORS[noiseAt(0x9245) % VENDORS.length];
          if (p === 0x9246) return RENDERERS[noiseAt(0x9246) % RENDERERS.length];
          return origGetParameter.apply(this, arguments);
        });
      }
    }
    patchWebGL(window.WebGLRenderingContext && WebGLRenderingContext.prototype);
    patchWebGL(window.WebGL2RenderingContext && WebGL2RenderingContext.prototype);

    // ---- Web Audio (read-back copies only; live buffers untouched) ----
    function perturbFloat(arr){
      // Multiplicative (magnitude-relative) so it survives float32 quantization
      // at large-magnitude dB values AND stays sub-audible (~1e-6 ~ -120 dB).
      for (var i=0;i<arr.length;i++){
        var r = noiseAt(i);
        var rel = ((((r & 0xffff)/0xffff) - 0.5) * 2) * 1e-6; // +/-1e-6 relative
        arr[i] = arr[i] * (1 + rel);
      }
    }
    var AnalyserProto = window.AnalyserNode && AnalyserNode.prototype;
    if (AnalyserProto){
      ["getFloatFrequencyData","getFloatTimeDomainData"].forEach(function(m){
        if (!AnalyserProto[m]) return;
        var orig = AnalyserProto[m];
        define(AnalyserProto, m, function(arr){
          orig.apply(this, arguments);
          try { perturbFloat(arr); } catch(e){}
        });
      });
      ["getByteFrequencyData","getByteTimeDomainData"].forEach(function(m){
        if (!AnalyserProto[m]) return;
        var orig = AnalyserProto[m];
        define(AnalyserProto, m, function(arr){
          orig.apply(this, arguments);
          try {
            for (var i=0;i<arr.length;i++){
              var r = noiseAt(i);
              if ((r % 29) === 0){
                var v = arr[i] + ((r & 1) ? 1 : -1);
                if (v >= 0 && v <= 255) arr[i] = v;
              }
            }
          } catch(e){}
        });
      });
    }
    // copyFromChannel hands back a caller-owned copy -> safe to perturb.
    // getChannelData returns the LIVE backing store and is deliberately NOT
    // wrapped (perturbing it would corrupt playback / accumulate on re-reads).
    var BufferProto = window.AudioBuffer && AudioBuffer.prototype;
    if (BufferProto && BufferProto.copyFromChannel){
      var origCopyFromChannel = BufferProto.copyFromChannel;
      define(BufferProto, "copyFromChannel", function(dest){
        origCopyFromChannel.apply(this, arguments);
        try { perturbFloat(dest); } catch(e){}
      });
    }
    """##
}
