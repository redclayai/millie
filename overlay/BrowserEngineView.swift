import AppKit

/// The imperative call surface that Millie's tab layer (`BrowserTab`,
/// `WebContainerView`, and the stores/controllers around them) invokes on a
/// tab's live engine view.
///
/// Today the only conformer is `MoriBrowserView` (vanilla Chromium). Extracting
/// this protocol lets the tab layer talk to "an engine view" instead of to
/// Chromium directly, which is the groundwork for a second engine (e.g. WebKit)
/// without rewiring ~40 call sites. This phase is a pure abstraction extraction:
/// Chromium remains the sole implementation and there is zero behavior change.
///
/// The protocol refines `NSView`, so conformers are guaranteed to be real views:
/// `.window`, `.isHidden`, frame/`autoresizingMask`, and reparenting
/// (`addSubview`/`removeFromSuperview`) all come for free and need not be
/// redeclared here. Chromium-specific machinery that is NOT part of this shared
/// imperative surface (DevTools/CDP internals, JavaScript evaluation, image
/// copy/save, `kickCompositor`, clipboard commands, sleep/discard) is
/// deliberately left off the protocol; the few Swift paths that need it keep a
/// concrete `MoriBrowserView` via an `as? MoriBrowserView` downcast at the site.
protocol BrowserEngineView: NSView {
    /// Navigation/display-state delegate. Uniform across engines so the tab's
    /// delegate contract doesn't depend on the concrete engine type.
    var navDelegate: (any MoriBrowserViewDelegate)? { get set }

    // MARK: Navigation
    func loadURL(_ url: String)
    func goBack()
    func goForward()
    func reload()
    func reloadIgnoringCache()
    func stopLoading()

    /// Live engine address (visible URL, else last committed); "" when none yet.
    func liveURL() -> String
    /// Convenience mirror of the current page URL.
    var currentURL: String { get }

    // MARK: Lifecycle / visibility
    /// Whether Chromium's discard policy permits suspending this tab.
    func canSafelySuspend() -> Bool
    func wakeBrowser()
    /// Show/hide the native engine child view (separate from `NSView.isHidden`).
    func setWebWindowVisible(_ visible: Bool)
    /// Drive the page's occlusion/`document.hidden` state.
    func setPageHidden(_ hidden: Bool)
    func closeBrowser()

    // MARK: Tab / audio state
    func setTabPinned(_ pinned: Bool)
    func setAudioMuted(_ muted: Bool)

    // MARK: Focus
    func focusBrowser()
    func takeKeyboardFocusPreservingPage()

    // MARK: Zoom
    func zoomIn()
    func zoomOut()
    func resetZoom()

    // MARK: Find-in-page
    func findText(_ text: String, forward: Bool)
    func stopFinding(_ clearSelection: Bool)

    // MARK: DevTools / print
    func showDevTools()
    func toggleDevTools()
    func printPage()

    // MARK: Media
    func sendMediaCommand(_ action: String, value: Double)

    // MARK: Engine identity / Peek plumbing
    /// Engine browser id (0 until the engine tab exists); attributes media
    /// updates broadcast from the engine to this tab.
    var browserIdentifier: Int32 { get }
    /// Adopt a waiting engine orphan (window.open / target=_blank) in place of
    /// this view's current contents; see `MoriBrowserView`.
    func readoptPeekOrphan(forURL url: String) -> Bool
    /// One-line engine URL diagnostics for the Peek promote tracer.
    func peekURLDiagnostics() -> String
}

/// Chromium is the only engine in this phase. `MoriBrowserView` already
/// implements every member above in its `.h`/`.mm`, so conformance is a pure
/// declaration.
extension MoriBrowserView: BrowserEngineView {}
