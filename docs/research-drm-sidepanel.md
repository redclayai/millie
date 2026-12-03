# Millie research — DRM via WKWebView, extension side panels, fingerprint noise

Chromium 158.0.8127.18 (`millie/CHROMIUM_VERSION`). Overlay: `/Users/dannybaute/mori-browser-build/millie/overlay`.
Build tree: `/Users/dannybaute/mori-browser-build/build/src`. Read-only research — no code written, no build.

Note on terminology: although the task calls Millie "vanilla Chromium + overlay", the overlay source consistently calls the embedded engine **CEF** (`MoriBrowserView` = "a live CEF browser"). Either way, `MoriBrowserView` is an `NSView` wrapping one Chromium `WebContents`; that is the unit the analysis below treats.

---

## ADR 1 — DRM via WKWebView (Cra parity)

### How Cra does it (read from github.com/VictorKildahl/cra, README + docs/protected-media.md)

**Architecture.** Cra is Swift/AppKit/SwiftUI over Chromium (`CraCEF`). It adds a parallel WebKit engine: **`WebKitBrowser`** (`Sources/Cra/Services/WebKit/`), a `CraBrowser` subclass backed by a `WKWebView`. Both engines emit the *same* `CraBrowser` delegate callbacks, so the rest of the app is engine-agnostic.

**(a) Routing DRM sites to WebKit.**
- Static list: **`ProtectedMediaSites`** (CraCore) — Netflix, Spotify, Disney+, Max, Prime Video (`amazon.<store>/gp/video`); each host matches its subdomains.
- Pages Cra opens (restored/new/typed) pick WebKit for a listed host, Chromium otherwise.
- A Chromium navigation to a listed host is **stopped before the request leaves**, and the tab reopens in WebKit at that address. POST requests stay in Chromium.
- Unlisted sites: `PageScript`'s `drm` wrapper hooks `navigator.requestMediaKeySystemAccess` → fires **`WidevineSignal`**; the "Site Control Center" then offers a **Safari's Engine** switch. If Widevine playback fails, the site auto-moves (`ProtectedMediaSites.movesWhenWidevineFails`, `BrowserManager.moveSiteToSafariEngine`).
- Mixed sites (YouTube, Fandango at Home) are evaluated per page with a one-time **Once / Always** prompt.
- Opt-out: `defaults write dk.kildahl.cra webKitProtectedMedia -bool NO`.

**(b) Cookie / session sharing — the hard part.** There is **no live shared session**; Chromium and WebKit keep separate stores, and "the first visit to a service signs in again." The only transfer is a **one-time copy at move time**:
- `ProtectedVideoHandoff.cookies(forPageAt:)` copies the page's cookies into the profile's WebKit store.
- Mixed-site videos copy via CDP `Network.getAllCookies`, filtered by `ProtectedVideoHandoff.cookies`, with `google.com` cookies excluded.
- If the copy fails or exceeds **2 s**, the page moves anyway and the user signs in.
- WebKit storage = one persistent `WKWebsiteDataStore` per Cra profile + a throwaway store per incognito session (`WebKitStores`). No ongoing sync after the move.

**(c) Host surface / tab switching.** `WebKitBrowser`'s view lives in its `containerView`, placed by the split view into the pane (no separate `hostWindow`). Switching engines is a **reopen**, not a shared view: `BrowserManager.switchToSafariEngine` reopens the page in the other engine at the same URL, same pane, same focus. Each engine keeps its own history, so Back does not cross the move.

**(d) Widevine level reality.** The docs name no L1/L3 level. In **Chromium**, Widevine is present but the big services require **Verified Media Path (VMP)**, which Cra lacks → Spotify fails, Disney+ error 83, Netflix/Max refuse or play low-quality. In **WebKit**, playback uses Apple **FairPlay** ("macOS gives every app for free"); the only quality figure quoted is **720p on EZDRM's public FairPlay test stream** — not Netflix. Disney+/Prime are user-confirmed playing signed-in; **Netflix HD is explicitly an open/unverified item.**

### Widevine-level reality for Millie (state plainly, per project memory)

- Netflix HD/4K over **Widevine requires L1** (hardware-backed CDM with a provisioned device cert). **No self-built Chromium can reach L1** — a self-build gets **L3 (software) = SD only**, and without Google's VMP cert many services refuse outright. This is unchanged and unfixable on Millie.
- The WKWebView route **sidesteps Widevine entirely**: it uses FairPlay, the same CDM Safari uses, so sign-in and playback *work* where Chromium L3 is blocked. But an **embedded** `WKWebView` is not Safari.app: it gets software FairPlay by default, so expect **playback up to ~720p**, not guaranteed 1080p/4K. True Netflix 4K (hardware FairPlay / HDCP) is a Safari-app-class entitlement that an embedded surface does not guarantee. So: WKWebView buys **"Netflix/Disney+/Spotify play at all," not "Netflix in 4K."**

### Where a WKWebView surface slots into Millie

Current hosting model (verified):
- `BrowserTab` (`overlay/BrowserTab.swift`) owns a lazily-realized `var browserView: MoriBrowserView` (line 108) — the type is **hardcoded to the Chromium view**. Cookie isolation is by `profileKey` → a Chromium profile (`MoriBrowserView.h:67-71`).
- `WebContainerView` (`overlay/WebContainerView.swift`) mounts every realized, non-detached tab's `browserView` as an `NSView` subview; only the selected one is visible (lines 43-87). It already handles split panes, detached tabs, visibility, and page-hidden throttling — all via plain `NSView` operations.
- Arbitrary `NSView` reparenting is already proven: `DetachedTabWindowController` (WebContainerView.swift:216) and `PanelWindowController`/`PanelChildWindow` (Sidebar.swift:1692-1760) both reparent a web view into a separate window.

**Recommended host surface:** mount the `WKWebView` exactly where `MoriBrowserView` is mounted today — as another subview inside `WebContainerView`'s `ContainerView`, selected/hidden by the same code path. Do **not** invent a new side surface; a DRM tab should be a normal tab in the card. The blocker is that `BrowserTab.browserView` is a concrete type threaded through ~40 call sites (BrowserStore, media polling, Peek, Sidebar).

**Concrete option:** introduce a thin engine protocol (Cra's `CraBrowser` equivalent) that both `MoriBrowserView` and a new `MoriWebKitView: NSView` conform to — the navigation/visibility/focus subset actually used by `WebContainerView` + `BrowserTab` (loadURL, goBack/Forward, reload, setWebWindowVisible, setPageHidden, focusBrowser, title/url/loading callbacks). `BrowserTab` holds `engineView: BrowserEngineView`. Most of `BrowserTab`'s richer API (DevTools, find, zap/boost injection, media agent, CDP evaluateJavaScript) simply won't exist on the WebKit path and should degrade to no-ops.

**Cookie/session (the hard part), Millie-specific:** Millie already has the two ingredients Cra uses — a CDP-capable engine (`evaluateJavaScript:worldID:`, and the bridge already uses CDP-style calls) and per-profile isolation. Mirror Cra: on route-to-WebKit, do a one-time `Network.getAllCookies` for the host, filter, and seed a per-`profileKey` `WKWebsiteDataStore`; accept the "first visit signs in again" UX and a 2 s timeout. There is **no robust live bidirectional cookie bridge** — don't promise one.

### Feasibility verdict

**Feasible, medium effort, genuinely useful** — but scope it as "make blocked streaming play," not "4K Netflix." The hosting is easy (NSView reparenting already everywhere); the cost is (1) the engine-protocol refactor of `BrowserTab.browserView`, and (2) the same unavoidable cookie-handoff compromise Cra ships.

**Risks**
- Engine-protocol refactor touches many call sites; a leaky abstraction (DevTools/boosts/media agent/automation assume Chromium) risks regressions on normal tabs.
- WKWebView loses Millie's built-in ad blocker, Boosts, Safe Browsing interstitial, media agent/PiP, find-in-page, extensions, and `profileKey` cache isolation — a DRM tab becomes a feature-poor island.
- Login divergence (two cookie stores) will confuse users; expect "why am I logged out on Netflix" reports.
- Embedded FairPlay quality ceiling may disappoint users expecting Safari-grade 4K.
- Keyboard-focus theft: a `WKWebView` playing media mounted as a bare subview could repeat the "panel steals the main tab's keyboard" class of bug Millie already hit with Web Panels (memory: panels needed their own child `NSWindow`). Mount carefully.

**Phased spike plan**
1. *Spike (1–2 days):* standalone `MoriWebKitView` in a throwaway window loading Netflix with a persistent `WKWebsiteDataStore`; manually sign in; confirm FairPlay playback and observed max resolution. Kills/confirms the whole idea cheaply before any refactor.
2. *Engine protocol:* extract `BrowserEngineView` protocol; make `MoriBrowserView` conform; route `WebContainerView` + `BrowserTab` through it with Chromium still the only impl (no behavior change). Ship/validate this alone.
3. *WebKit tab:* add `MoriWebKitView`; a `ProtectedMediaSites`-style list routes listed hosts to it; reopen-on-navigate like Cra; per-profile `WKWebsiteDataStore`.
4. *Cookie handoff + opt-out:* one-time CDP `getAllCookies` seed, 2 s timeout, per-site toggle, global off switch.
5. *Polish:* `requestMediaKeySystemAccess` auto-detect + "open in Safari engine" affordance for unlisted sites.

**Recommendation:** worth a Phase-1 spike. Do not merge an engine refactor until the spike proves embedded-FairPlay playback quality is acceptable; if it tops out at SD/720p the value over Chromium L3 is marginal and the maintenance cost is not.

---

## Findings 2 — Extension side panels (chrome.sidePanel)

**Headline: Millie already implements extension side panels. This is not greenfield.**

### Is chrome.sidePanel present in 158? Yes, fully compiled.
- `build/src/chrome/common/extensions/api/side_panel.idl`, registered in `api_sources.gni:39` → the API is generated/compiled.
- `_manifest_features.json:802`: `"sidePanel"` depends on `permission:sidePanel`, context `privileged_extension`.
- `side_panel/side_panel_info.cc/.h`, and the Views host stack `chrome/browser/ui/views/side_panel/extensions/*` (`extension_side_panel_*`), plus `extensions::SidePanelService`.

### Millie's existing side-panel host
`overlay/mori_chrome_extensions.mm`:
- `#include ".../api/side_panel/side_panel_service.h"`, `".../api/side_panel.h"` (lines 22, 38).
- Class **`MoriExtensionSidePanel`** (line 564) — subclass of `extensions::ExtensionView` + `ExtensionHostObserver`, a process-wide singleton (`Shared()`). Holds a `std::unique_ptr<ExtensionViewHost>`; `view()` returns `host_->host_contents()->GetNativeView().GetNativeNSView()`.
- `+ toggleSidePanelForId:` (line 1140): resolves the extension, reads `SidePanelService::Get(profile)->GetOptions(ext, tabId)`, bails if no `path`/disabled, builds the host via `ExtensionViewHostFactory::CreateSidePanelHost(...)`, and `Show()`s it. `+ closeSidePanel`, `+ sidePanelView/sidePanelExtensionId/sidePanelTitle` expose it. The toolbar-action path handles `ExtensionAction::ShowAction::kToggleSidePanel` (line 834).

Swift side:
- `ExtensionStore.swift:98-143` publishes `sidePanelExtensionID`/`sidePanelTitle`, refreshed off the `MoriChromeExtensionSidePanelChanged` notification; `closeSidePanel()` at 263.
- `RootView.swift:479-546`: `ExtensionSidePanel` (a **fixed 360-pt** SwiftUI frame with title + close button) and `ExtensionSidePanelHost` (`NSViewRepresentable` that attaches `MoriChromeExtensions.sidePanelView()` as a subview).

### What's missing / integration gaps
1. **Single global panel.** `MoriExtensionSidePanel::Shared()` is one instance app-wide — one extension panel at a time, not per-window, and no stacking. Multi-window Millie shows the same panel everywhere.
2. **Hosted as a bare subview, not a child window.** `ExtensionSidePanelHost` adds the WebContents NSView directly (RootView.swift:534-544). Contrast Millie's **Web Panels**, which were deliberately moved into their own child `NSWindow` (`PanelChildWindow`/`PanelWindowController`, Sidebar.swift:1692) precisely because an in-window web panel **steals the main tab's keyboard** (confirmed in project memory). The extension side panel likely has the same latent focus-steal exposure; it's just less visible because side panels rarely play media or hold a caret.
3. **Options read once at toggle.** `GetOptions` is read when toggling; there's no observation of `sidePanel.setOptions`/`setPanelBehavior` while open, and `ResizeDueToAutoResize` is a no-op (line 619) → `sidePanel` size requests ignored, fixed 360-pt width, no user resize.
4. **No `setPanelBehavior({openPanelOnActionClick})`** support — toolbar click → panel auto-open contract isn't wired beyond the explicit `kToggleSidePanel` case.
5. **No contextual (per-tab) re-resolution.** `toggleSidePanelForId` uses the active tab's options, but the panel isn't re-resolved on tab switch, so a tab-specific panel path/enabled state can go stale when switching tabs while open.
6. **Global vs. default panel** (manifest `default_path` with no action) — only the toggle/action path is covered; always-available global panels from the manifest aren't surfaced in a side-panel picker.

### Effort / risk / recommendation
Core plumbing (API compiled + host + Swift chrome) is **done**, so this is finishing work, not a build-out. Effort is **low–medium**, concentrated in: moving the host into a child `NSWindow` (reuse `PanelWindowController`) to close the focus-steal gap; honoring `setOptions`/`setPanelBehavior`/auto-resize; and re-resolving on tab switch. **Recommendation:** treat as a polish/bug-hardening track. Highest-value first item is the child-window reparent (pre-empts a keyboard-steal regression identical to the one already fixed for Web Panels); auto-resize + `setPanelBehavior` second.

---

## Findings 3 — Fingerprinting-noise feasibility (quick)

### What Millie injects today, and when
All overlay JS injection is **browser-process `ExecuteJavaScript` at `didFinishNavigation` (document END)**:
- `BrowserTab.swift`: `applyBoosts` (commit/finish), `installContextMenuHook`, `installMediaAgent`, reader — all via `evaluateJavaScript(...)` after the page commits.
- Bridge `mori_chrome_bridge.mm:2356-2396` exposes `evaluateJavaScript:worldID:` with two worlds: `content::ISOLATED_WORLD_ID_GLOBAL` (main world) and `kMoriMediaWorldId` (Millie's media isolated world). The media agent runs in the isolated world; page scripts can't see its globals.

**This path is unsuitable for fingerprint defense:** it runs **too late** (page scripts read `canvas`/`WebGL`/`AudioContext` before/at DOMContentLoaded, before `didFinish`), and main-world injection is **page-detectable and overridable**. There is **no `document_start` hook in the overlay** at all — nothing injects before page script runs.

### Viable path in Millie's architecture
Chromium's native content-script machinery **is compiled** in this build: `build/src/extensions/renderer/script_injection.cc`, `script_injection_manager.cc`, and `extensions/common/mojom/run_location.mojom` (which defines `kDocumentStart`). So renderer-side, document-start injection exists at the engine level — the overlay just doesn't use it.

Two realistic approaches:
- **(A) Bundled MV3 extension, `world:"MAIN"`, `run_at:"document_start"`** content script that wraps `HTMLCanvasElement.toDataURL/getImageData`, `WebGLRenderingContext.readPixels`/param getters, and `AudioContext`/`AnalyserNode` outputs with seeded, per-session (+ per-eTLD+1) noise. Lowest effort — rides the extension pipeline Millie already hosts, runs before page script, and needs no Chromium patch. Caveat: a `world:"MAIN"` script is visible to the page like any site script (removable/detectable); it's "good enough" privacy, not Brave-grade.
- **(B) Renderer/Blink patch (tree-edits)** — perturb canvas readback, WebGL, and audio at the C++/Blink layer (Brave's "farbling": per-session × per-eTLD+1 seed). Highest fidelity, unremovable, applies in every world. Cost: ongoing rebase maintenance against the already-churny patch set (`chromium-tree.patch` etc., and memory notes the tree patch is prone to staleness across majors).

### Verdict
**Viable.** Fastest route: a bundled `document_start` `world:"MAIN"` MV3 content script (option A) — no engine fork, fits Millie's existing extension hosting. If stronger guarantees are wanted later, graduate to a Blink farbling patch (option B) at a maintenance cost.

**Risk of breakage (real):** canvas/WebGL noise breaks pixel-exact use cases — WebGL games, image/photo editors, map tile diffing, and some bot-detection/anti-fraud (which may then *block* the user). Audio noise perturbs WebAudio apps. Mitigate the Brave way: **off by default or a "standard" low-noise level**, plus a **per-site allowlist** — Millie already has the exact pattern (`setAdBlockerAllowedHosts`, Boosts per-site, Safe Browsing bypass hosts), so reuse it. Don't ship an always-on global canvas spoof.
