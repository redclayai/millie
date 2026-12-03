# Fingerprinting noise ("Fingerprint Shield") — design & limitations

Branch: `cra-fp-noise`. Optional, **off by default** privacy feature that lightly
randomizes canvas / WebGL / AudioContext read-back so cross-site fingerprinting
is degraded, with a **per-site allowlist** to disable it where it breaks things.

## Injection path chosen: (b) bundled MV3 content script — and why not (a) CDP

A fingerprint defense MUST run at **`document_start`, in the page's MAIN world,
before any page script**. A document-END defense gives false assurance (the page
already fingerprinted) — worse than none — so it was not an option.

Prior research (`docs/research-drm-sidepanel.md`, "Findings 3") confirmed:
- All of Millie's overlay JS injection runs at `didFinishNavigation` (document
  END) via `ExecuteJavaScriptForTests` — **too late**, and there is **no
  `document_start` hook in the overlay**.
- **There is no CDP / devtools-protocol plumbing in the overlay at all** (grep
  for `addScriptToEvaluateOnNewDocument`, `DevToolsAgentHost`, `sendCommand`:
  nothing). Option **(a)** — a CDP `Page.addScriptToEvaluateOnNewDocument` hook —
  would require building a net-new `DevToolsAgentHostClient` attached to **every
  tab**. That attaches a debugging session to every page (automation-infobar
  risk, conflicts with the user opening real DevTools, and a heavyweight
  per-tab debugger is exactly the "risks the whole browser" infra the scope
  guard warns against). Rejected.
- Chromium's native **content-script machinery is compiled in** this build and
  supports `run_at: document_start` + `world: MAIN`. Option **(b)** rides it.

So the path is **(b)**, implemented with the **smallest, safest** surface:
**zero new C++ / navigation / CDP code.** The feature drives Chromium's own
content-script pipeline through the extension-loading bridge Millie *already*
exposes and already uses for user extensions:
`MoriChromeExtensions.loadUnpacked(atPath:)` (ExtensionStore.swift:345). All new
logic is Swift + a generated MV3 extension.

## How it works

`FingerprintNoiseStore` (overlay/FingerprintNoiseStore.swift):
1. Holds a per-session seed (in memory only → stable within a session, fresh
   next session) and the per-site allowlist (persisted in `UserDefaults`
   under `mori.fpNoiseAllowlist`, same normalization as `AdBlockStore`).
2. When enabled, **generates** a tiny MV3 extension into
   `~/Library/Application Support/Millie/FingerprintShield/`:
   - `manifest.json` — one `content_scripts` entry:
     `run_at: document_start`, `world: "MAIN"`, `all_frames: true`,
     `match_about_blank: true`, `matches: http/https`.
   - `inject.js` — a generated config header (`SEED`, `ALLOW`) prepended to a
     static farble body.
3. Loads it via `loadUnpacked(atPath:)`. Chromium injects the script at
   document-start in the page's main world, before page scripts run.

### Config delivery (the hard part of path b)
A MAIN-world document-start script can't read native config synchronously (no
`chrome.*`, no storage before page script). So **config is baked into the
generated script**: the session seed and the allowlist are written into
`inject.js` at generation time. Changing the allowlist or toggling the feature
regenerates the file and reloads the extension (seed is reused across reloads
within a session, so the fingerprint stays session-stable).

### The noise (farble body)
All noise is keyed by a per-index hash of `(sessionSeed ^ hash(registrable
domain))`, so the **same input read twice in one session on one site returns the
same farbled output** (stable fingerprint) regardless of call order, while
different sites diverge (unlinkable):
- **Canvas 2D**: `getImageData` returns sparse ±1-LSB RGB noise (~1/17 pixels,
  alpha untouched). `toDataURL` / `toBlob` farble via an offscreen 2D copy so
  the visible canvas isn't mutated. WebGL-backed canvases are skipped here
  (their read-back is covered by `readPixels`; `drawImage` on a WebGL canvas
  without a preserved drawing buffer could read a cleared buffer).
- **WebGL**: `readPixels` gets sparse ±1-LSB noise on byte buffers only.
  `UNMASKED_VENDOR_WEBGL` / `UNMASKED_RENDERER_WEBGL` are swapped to a
  seed-chosen plausible value so GPU strings diverge cross-site; all other
  params pass through unchanged.
- **Web Audio**: `AnalyserNode.getFloat*/getByte*` and `AudioBuffer.copyFromChannel`
  (read-back copies) get ~1e-6 multiplicative, magnitude-relative noise
  (~ -120 dB, sub-audible). `AudioBuffer.getChannelData` is deliberately **not**
  wrapped — it returns the live backing store, and perturbing it would corrupt
  playback and accumulate across re-reads.

### Default OFF + reversible per-site
The enable flag is `BrowserSettings.fingerprintNoise` (default `false`, key
`mori.fingerprintNoise`, synced across Macs). The allowlist editor lives in
Settings › Privacy (mirrors the ad custom-lists editor). Allowlisted sites get
**no** injection (the script early-returns before patching anything), so any
breakage is fixed per-site without turning the feature off globally.

## Breakage risk & mitigation
Canvas/WebGL noise can break pixel-exact use cases (image/photo editors, WebGL
games, map tile diffing) and some anti-fraud/bot checks (which may then *block*
the user). Audio noise perturbs WebAudio analysis. This is why the feature is
**off by default** and the noise is mild. The **per-site allowlist** is the
escape hatch; the Settings copy tells users to add any site the shield breaks.
Because injection is all-or-nothing per site, an allowlisted site behaves
exactly as if the feature were off.

## Known limitations (and the recommended upgrade)
The unpacked-extension path was chosen because it needs **no core-infra
changes**. Its warts, all cosmetic / scope — not browser-stability:
1. **Active-profile only.** `loadUnpacked` targets the active Space's profile.
   Multi-profile coverage needs a bridge method that loads into every profile
   (cf. `installCRXAtPath:…profileKey:`).
2. **User-visible / independently removable.** An unpacked extension shows in
   Millie's Extensions list ("Millie Fingerprint Shield") and can be toggled
   there, drifting from the Settings switch (which re-asserts on next apply).
3. **Developer-mode surface.** Unpacked extensions may raise Chromium's
   developer-mode warning; not suppressed in Millie's patches today.
4. **Allowlist not yet in cross-Mac sync.** The enable flag syncs; the allowlist
   (`mori.fpNoiseAllowlist`) does not. Add it to `MillieSync` like
   `mori.adblockAllowlist` for parity.
5. **MAIN-world = detectable.** A `world: MAIN` script is visible to the page
   like any site script (removable/detectable, `fn.toString()` reveals it).
   This is "good enough" privacy, not Brave-grade.

**Recommended upgrade (removes 1–3, 5):** register the generated extension as a
**component extension** (`extensions::ComponentLoader::Get(profile)->Add(manifest,
root)`) at profile init instead of loading it unpacked. Component extensions are
hidden from the UI (already filtered in `mori_chrome_extensions.mm:724`), raise
no dev-mode warning, load in every profile, and are trusted. Cost: a small, well-
contained C++ addition at profile init (does **not** touch navigation/CDP). The
Swift generation + farble body here are reused as-is. **Highest fidelity
(unremovable, every world) remains a Blink "farbling" patch (option B in the
research doc) at ongoing rebase cost — out of scope for this branch.**

## Files
New:
- `overlay/FingerprintNoiseStore.swift` — **must be registered** in the overlay
  Swift `sources` list (alongside `mori/AdBlockStore.swift`) in the build:
  `chromium-tree.patch` (~line 428) and `tree-edits-153-vanilla.patch`
  (~line 447). Not auto-registered — build tree / BUILD.gn is outside this
  worktree.
- `docs/fingerprint-noise.md` — this file (docs only; no registration).

Modified:
- `overlay/BrowserSettings.swift` — `fingerprintNoise` flag (default off), key,
  load, startup apply, sync key + reload.
- `overlay/SettingsView.swift` — Privacy toggle + `FingerprintAllowlistEditor`.

No BUILD.gn change is needed for the two generated runtime files (`manifest.json`,
`inject.js`) — they are written to Application Support at runtime, not bundled.
