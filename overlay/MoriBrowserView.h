// Swift-facing wrapper around a single CEF browser, presented as an NSView.
//
// This header is intentionally free of any CEF/C++ types so it can be imported
// from Swift through the bridging header. All Chromium interaction lives in the
// .mm implementation.
#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@class MoriBrowserView;

typedef void (^MoriJavaScriptResultHandler)(id _Nullable result,
                                              NSString *_Nullable errorMessage);

/// Navigation/display state callbacks. All methods are delivered on the main
/// thread, so delegates may update UI directly.
@protocol MoriBrowserViewDelegate <NSObject>
@optional
- (void)browserView:(MoriBrowserView *)view didChangeTitle:(NSString *)title;
- (void)browserView:(MoriBrowserView *)view didChangeURL:(NSString *)url;
- (void)browserView:(MoriBrowserView *)view
    didChangeLoading:(BOOL)isLoading
           canGoBack:(BOOL)canGoBack
        canGoForward:(BOOL)canGoForward;
- (void)browserView:(MoriBrowserView *)view
    didChangeFaviconURLs:(NSArray<NSString *> *)urls;
/// The page's favicon, downloaded and decoded by Chromium. `image` is nil when
/// the download failed, so the delegate should fall back to its own rendering.
- (void)browserView:(MoriBrowserView *)view
    didLoadFaviconImage:(nullable NSImage *)image;
- (void)browserView:(MoriBrowserView *)view
    didStartNavigationToURL:(NSString *)url
                 isRedirect:(BOOL)isRedirect
                userGesture:(BOOL)userGesture;
- (void)browserView:(MoriBrowserView *)view
    didCommitNavigationToURL:(NSString *)url;
- (void)browserView:(MoriBrowserView *)view
    didFinishNavigationToURL:(NSString *)url
              httpStatusCode:(NSInteger)httpStatusCode;
- (void)browserView:(MoriBrowserView *)view
       didFailLoad:(NSString *)errorText
         failedURL:(NSString *)failedURL;
/// A popup / target=_blank navigation that should open in a brand new tab.
- (void)browserView:(MoriBrowserView *)view
    requestsNewTabWithURL:(NSString *)url;
/// Find-in-page match results: 1-based index of the active match and the total
/// number of matches for the current query (0 when there are none).
- (void)browserView:(MoriBrowserView *)view
    didUpdateFindMatchOrdinal:(int)ordinal
                     ofMatches:(int)count;
/// The page started or stopped producing audible sound.
- (void)browserView:(MoriBrowserView *)view
    didChangeAudioState:(BOOL)audible;
/// The underlying WebContents was destroyed by the ENGINE rather than by a
/// Millie-initiated close — e.g. the page called `window.close()` (common at the
/// end of OAuth popups: "you can close this tab"), or the renderer crashed.
/// Millie must drop its own reference to this view/tab: a peek should dismiss,
/// a normal tab should close. NOT called for closes Millie itself initiated
/// (those already remove the tab), so the delegate can act unconditionally.
- (void)browserViewDidCloseFromEngine:(MoriBrowserView *)view;
@end

@interface MoriBrowserView : NSView

@property(nonatomic, weak, nullable) id<MoriBrowserViewDelegate> navDelegate;

/// Millie profile id that isolates this tab's cookies/cache/storage. nil/empty
/// or "default" uses the primary profile; any other id gets its own persistent
/// Chromium profile. MUST be set before the view enters a window (the engine
/// tab is created lazily in viewDidMoveToWindow).
@property(nonatomic, copy, nullable) NSString *profileKey;

/// Live state, kept in sync for convenience (also pushed via the delegate).
@property(nonatomic, copy, readonly) NSString *currentURL;
/// The page's address as Chromium itself reports it (visible URL, else last
/// committed) — independent of whether our navigation callbacks ever fired.
/// Empty string if the page has no address yet.
- (NSString *)liveURL;
/// One-line engine URL diagnostics for the Peek "page still loading" path:
/// whether a WebContents is attached, its visible / committed / pending URLs and
/// navigation-entry count. Used only by the Peek promote tracer.
- (NSString *)peekURLDiagnostics;
/// Peek churn collapse: if an engine orphan (window.open / target=_blank) is
/// waiting at `url` for this view's profile, adopt it IN PLACE of the current
/// WebContents (reusing this one live Peek view) and return YES. Lets a
/// redirect/popup flow reuse a single Peek tab instead of stacking a new one per
/// window.open. Returns NO when there's no matching orphan (caller falls back to
/// its normal new-tab path).
- (BOOL)readoptPeekOrphanForURL:(NSString *)url;
@property(nonatomic, copy, readonly) NSString *currentTitle;
@property(nonatomic, readonly) BOOL isLoading;
@property(nonatomic, readonly) BOOL canGoBack;
@property(nonatomic, readonly) BOOL canGoForward;

/// Designated initializer. The CEF browser is created lazily once the view is
/// installed in a window with a non-empty size.
- (instancetype)initWithURL:(NSString *)url;

- (void)loadURL:(NSString *)url;
- (void)goBack;
- (void)goForward;
- (void)reload;
- (void)reloadIgnoringCache;
- (void)stopLoading;

/// Chromium's discard policy protects forms, capture, calls and active pages.
- (BOOL)canSafelySuspend;
- (BOOL)sleepBrowser;
- (void)wakeBrowser;

/// Page zoom. Steps are relative to the browser's current zoom; reset returns
/// to 100%.
- (void)zoomIn;
- (void)zoomOut;
- (void)resetZoom;
- (void)setZoomFactor:(double)factor;

/// Find-in-page. `findText:` highlights matches and scrolls to the next/prev
/// one; results arrive via the delegate. `stopFinding:` clears the highlights.
- (void)findText:(NSString *)text forward:(BOOL)forward;
- (void)stopFinding:(BOOL)clearSelection;

/// Developer tools for the underlying browser.
- (void)showDevTools;
- (void)closeDevTools;
- (void)toggleDevTools;

/// Open the system print dialog for the current page.
- (void)printPage;

/// Evaluate JavaScript in the main frame and return a JSON-serializable result
/// via Chromium's DevTools protocol. Used by Millie's local AI tools.
- (BOOL)evaluateJavaScript:(NSString *)source
                completion:(MoriJavaScriptResultHandler)completion;

/// Evaluate JavaScript in Millie's internal media-agent isolated world. Page
/// scripts cannot read or replace globals created in this world.
- (BOOL)evaluateMediaJavaScript:(NSString *)source
                      completion:(MoriJavaScriptResultHandler)completion;

/// Copy the image under a window-space point to the pasteboard using
/// Chromium's native image pipeline. Operates on the already-decoded bitmap, so
/// it works for cross-origin (CORS-restricted) images. Returns NO when there is
/// no live browser/view or no image at that point.
- (BOOL)copyImageAtWindowPoint:(NSPoint)point;

/// Save the image under a window-space point. http(s)/blob/file images download
/// by URL through Chromium's download UI; canvas and data-URL images route
/// through the renderer at the given point. Returns NO when unavailable.
- (BOOL)saveImageURL:(NSString *)url atWindowPoint:(NSPoint)point;

/// Open DevTools and inspect the element under a window-space point (Chrome's
/// "Inspect" context-menu action). Returns NO when unavailable.
- (BOOL)inspectElementAtWindowPoint:(NSPoint)point;

/// Make this browser the first responder / give it keyboard focus.
- (void)focusBrowser;

/// YES when this view has a live WebContents in a visible, unhidden window — i.e.
/// it's ready to be focused / painted. Used to gate the web-panel first-paint
/// nudge until the panel's WebContents has realized.
- (BOOL)canReceiveBrowserFocus;

/// Take key-window + first-responder for this browser WITHOUT calling
/// RenderWidgetHost::Focus()/WebContents::Focus(). Used when handing the
/// keyboard back to the main tab after a web panel had focus: it routes
/// ⌘C/⌘V/typing to this web content but leaves the renderer's focused element
/// (the field the user just clicked) untouched, so paste still has a caret to
/// target. focusBrowser's page-level Focus() calls blur that field.
- (void)takeKeyboardFocusPreservingPage;

/// Deterministic clipboard commands that act on THIS tab's web contents
/// regardless of which window/field holds OS focus (content::WebContents::
/// Copy/Cut/Paste/SelectAll operate on the tab's own focused frame). Used to
/// make ⌘C/⌘X/⌘V/⌘A always work from the main tab even while a panel is open.
- (void)copySelection;
- (void)cutSelection;
- (void)pasteClipboard;
- (void)selectAllContent;

/// Mirror Millie's pinned-tab state into Chrome's real TabStripModel so Chrome
/// APIs, extension APIs, and tab ordering agree with Millie's sidebar.
- (void)setTabPinned:(BOOL)pinned;

/// CEF browser identifier (0 until the browser exists). Used to attribute
/// media-player updates broadcast from the engine to this tab.
@property(nonatomic, readonly) int browserIdentifier;

/// Drive the injected media agent (play/pause/seek/skip/mute/pip).
- (void)sendMediaCommand:(NSString *)action value:(double)value;

/// Mute or unmute all audio from this tab's page.
- (void)setAudioMuted:(BOOL)muted;
/// Whether this tab's audio is currently muted.
@property(nonatomic, readonly) BOOL isAudioMuted;

/// Tell Chromium this page is (un)occluded — flips `document.hidden`, which
/// drives throttling and the auto-PiP-on-tab-switch behavior.
- (void)setPageHidden:(BOOL)hidden;
// Force the renderer to produce a fresh frame WITHOUT needing key focus (unlike
// focusBrowser, whose key-steal guard skips the paint nudge when Millie isn't
// the active app). Used by Peek so a peek opened from another app (e.g. Mail)
// doesn't render black until re-clicked.
- (void)kickCompositor;

/// Explicitly show/hide the native Chromium child view for this tab. This is
/// separate from NSView.hidden because CEF keeps its own visibility state.
- (void)setWebWindowVisible:(BOOL)visible;

/// Let chrome-owned auxiliary views (extension action popovers, etc.) remain
/// drawable while Millie hides normal tab web content behind full-window UI.
- (void)setIgnoresGlobalWebContentSuppression:(BOOL)ignores;

/// Push the auto-PiP preference into this (already-loaded) page.
- (void)applyAutoPiP:(BOOL)enabled;

/// Set the process-wide auto-PiP default applied to newly loaded pages.
+ (void)setAutoPiPEnabled:(BOOL)enabled;

/// Set the process-wide built-in ad blocker state. Applies to future requests.
+ (void)setAdBlockerEnabled:(BOOL)enabled;

/// Replace the ad blocker's per-site allowlist ("Don't block ads on this
/// site") with the given hosts. Applies to future requests.
+ (void)setAdBlockerAllowedHosts:(NSArray<NSString *> *)hosts;

/// Replace the ad blocker's user custom blocklist (resolved from custom filter
/// lists and the Strict-level built-in lists) with the given hosts. Applies to
/// future requests, in addition to the bundled table.
+ (void)setAdBlockerCustomHosts:(NSArray<NSString *> *)hosts;

/// Enable/disable Chromium HTTPS-Only mode across loaded profiles.
+ (void)setHttpsOnlyMode:(BOOL)enabled;

/// Cancel an active Chromium-owned download by id.
+ (BOOL)cancelDownloadWithID:(uint32_t)downloadID;

/// Hide every live web view at once while a full-window SwiftUI overlay (e.g.
/// the new-tab launcher or Settings) is presented.
+ (void)setWebContentSuppressed:(BOOL)suppressed;

/// Close the underlying CEF browser. Safe to call multiple times.
- (void)closeBrowser;

@end

NS_ASSUME_NONNULL_END
