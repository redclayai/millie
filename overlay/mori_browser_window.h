// Millie: presents the Millie SwiftUI chrome behind Chrome's BrowserWindow
// interface so Chrome's Browser/TabStripModel — and the real extension
// system — drive Millie's UI instead of Chrome's views UI.

#ifndef CHROME_BROWSER_UI_MORI_MORI_BROWSER_WINDOW_H_
#define CHROME_BROWSER_UI_MORI_MORI_BROWSER_WINDOW_H_

#include <memory>

#include "base/observer_list.h"
#include <string>
#include <vector>

#include "chrome/browser/ui/browser_window.h"
#include "chrome/browser/ui/unload_controller.h"  // UnloadController::DownloadCloseType (M152)
#include "chrome/browser/ui/exclusive_access/exclusive_access_context.h"
#include "chrome/browser/ui/find_bar/find_bar.h"
#include "chrome/browser/ui/location_bar/location_bar.h"
#include "components/web_modal/web_contents_modal_dialog_host.h"

class Browser;

// No-op FindBar: FindBarController derefs the FindBar unconditionally; the
// real find UI is Millie's SwiftUI FindBar driving FindTabHelper directly.
class MoriFindBar : public FindBar {
 public:
  MoriFindBar() = default;
  ~MoriFindBar() override = default;

  FindBarController* GetFindBarController() const override;
  void SetFindBarController(FindBarController* find_bar_controller) override;
  void Show(bool animate, bool focus) override;
  void Hide(bool animate) override;
  void SetFocusAndSelection() override;
  void ClearResults( const find_in_page::FindNotificationDetails& results) override;
  void StopAnimation() override;
  void MoveWindowIfNecessary() override;
  void SetFindTextAndSelectedRange( const std::u16string& find_text, const gfx::Range& selected_range) override;
  std::u16string_view GetFindText() const override;
  gfx::Range GetSelectedRange() const override;
  bool IsMatchCase() const override;
  void SetMatchCase(bool match_case) override;
  void UpdateUIForFindResult( const find_in_page::FindNotificationDetails& result, const std::u16string& find_text) override;
  void AudibleAlert() override;
  bool IsFindBarVisible() const override;
  void RestoreSavedFocus() override;
  bool HasGlobalFindPasteboard() const override;
  void UpdateFindBarForChangedWebContents() override;
  bool CanPopulateFromSelectedText() override;
  const FindBarTesting* GetFindBarTesting() const override;
  bool HasFocus() const override;
  void CloseOverlappingBubbles() override;
  views::Widget* GetHostWidget() override;
};

// No-op LocationBar: Browser dereferences GetLocationBar() unconditionally on
// tab switches (SaveStateToContents etc.); Millie's omnibox lives in SwiftUI.
class MoriLocationBar : public LocationBar {
 public:
  MoriLocationBar() : LocationBar(nullptr) {}
  ~MoriLocationBar() override = default;

  void FocusLocation(bool is_user_initiated, bool clear_focus_if_failed) override;
  void FocusSearch() override;
  void UpdateFocusBehavior(bool toolbar_visible) override;
  void UpdateContentSettingsIcons() override;
  void SaveStateToContents(content::WebContents* contents) override;
  void Revert() override;
  OmniboxView* GetOmniboxView() override;
  OmniboxController* GetOmniboxController() override;
  // 150 added GetOmniboxPopupView() as a pure virtual on LocationBar; the Mori
  // stub has no omnibox popup view, so return null (body in the .mm — an inline
  // virtual body trips chromium-style).
  OmniboxPopupView* GetOmniboxPopupView() override;
  // 153 added AnnounceAlert() as a pure virtual on LocationBar; no-op here.
  void AnnounceAlert(const std::u16string& announcement) override;
  bool ShouldCloseOmniboxPopup(ui::MouseEvent* event) override;
  content::WebContents* GetWebContents() override;
  LocationBarModel* GetLocationBarModel() override;
  std::optional<bubble_anchor_util::AnchorConfiguration> GetChipAnchor() override;
  ChipController* GetChipController() override;
  void OnChanged() override;
  void UpdateWithoutTabRestore() override;
  ui::TrackedElement* GetAnchorOrNull() override;
  // 155: LocationBar::GetBrowser() now returns BrowserWindowInterface* (was
  // Browser*). Match the base signature — the stub returns null regardless.
  BrowserWindowInterface* GetBrowser() override;
  Profile* GetProfile() override;
  bool IsInitialized() const override;
  bool IsVisible() const override;
  bool IsDrawn() const override;
  bool IsFullscreen() const override;
  bool IsEditingOrEmpty() const override;
  bool IsMouseHovered() const override;
  bool IsFocusWithin() const override;  // Added to LocationBar in M152.
  void InvalidateLayout() override;
  gfx::Rect Bounds() const override;
  gfx::Rect BoundsInScreen() const override;
  gfx::Size MinimumSize() const override;
  gfx::Size PreferredSize() const override;
  void Update(content::WebContents* contents) override;
  void ResetTabState(content::WebContents* contents) override;
  bool HasSecurityStateChanged() override;
  LocationBarTesting* GetLocationBarForTesting() override;
};

// Fullscreen / exclusive-access context for the Millie window. Every mouse and
// key event over web contents routes through ExclusiveAccessManager, which
// dereferences this — it must exist.
class MoriExclusiveAccessContext : public ExclusiveAccessContext {
 public:
  explicit MoriExclusiveAccessContext(Browser* browser);
  ~MoriExclusiveAccessContext() override;

  Profile* GetProfile() override;
  bool IsFullscreen() const override;
  void EnterFullscreen(const url::Origin& origin,
                       ExclusiveAccessBubbleType bubble_type,
                       FullscreenTabParams fullscreen_tab_params) override;
  void ExitFullscreen() override;
  void UpdateExclusiveAccessBubble(
      const ExclusiveAccessBubbleParams& params,
      ExclusiveAccessBubbleHideCallback first_hide_callback) override;
  bool IsExclusiveAccessBubbleDisplayed() const override;
  void OnExclusiveAccessUserInput() override;
  content::WebContents* GetWebContentsForExclusiveAccess() override;
  bool CanUserEnterFullscreen() const override;
  bool CanUserExitFullscreen() const override;

 private:
  void ShowFullscreenDisclosure(
      const url::Origin& origin,
      ExclusiveAccessBubbleHideCallback first_hide_callback = {});
  void HideFullscreenDisclosure(ExclusiveAccessBubbleHideReason reason);
  // Idempotently restore the window's saved (non-opaque) compositing state and
  // tear down the exit observer. Safe to call when nothing was saved.
  void RestoreWindowCompositing();

  Browser* browser_;
  void* fullscreen_disclosure_ = nullptr;
  ExclusiveAccessBubbleHideCallback fullscreen_disclosure_hide_callback_;
  bool exclusive_access_bubble_visible_ = false;
  // Saved window compositing state while in exclusive-access (video) fullscreen.
  // Millie's window is normally non-opaque (rounded corners + behind-window
  // vibrancy), which prevents macOS from promoting a fullscreen <video> to a
  // hardware overlay plane → the whole Retina screen is GPU-composited every
  // frame → choppy playback. We make the window opaque for the takeover and
  // restore these on exit.
  bool saved_window_opaque_ = false;
  void* saved_window_background_ = nullptr;  // __bridge_retained NSColor*
  void* fullscreen_exit_observer_ = nullptr;  // __bridge_retained id (NSNotif token)
};

// Hosts Chrome's constrained (tab-modal) dialogs — JS alerts, HTTP auth,
// payment/print sheets — over the shared Millie window. This single host is
// what makes Chrome's real dialog widgets work without a BrowserView.
class MoriModalDialogHost : public web_modal::WebContentsModalDialogHost {
 public:
  MoriModalDialogHost();
  ~MoriModalDialogHost() override;

  gfx::NativeView GetHostView() const override;
  gfx::Point GetDialogPosition(const gfx::Size& size) override;
  gfx::Size GetMaximumDialogSize() override;
  void AddObserver(web_modal::ModalDialogHostObserver* observer) override;
  void RemoveObserver(web_modal::ModalDialogHostObserver* observer) override;

 private:
  base::ObserverList<web_modal::ModalDialogHostObserver> observers_;
};

class MoriBrowserWindow : public BrowserWindow {
 public:
  explicit MoriBrowserWindow(Browser* browser);
  ~MoriBrowserWindow() override;

  Browser* browser() { return browser_; }

  // BrowserWindow / ui::BaseWindow:
  bool IsActive() const override;
  bool IsMaximized() const override;
  bool IsMinimized() const override;
  bool IsFullscreen() const override;
  gfx::NativeWindow GetNativeWindow() const override;
  gfx::Rect GetRestoredBounds() const override;
  ui::mojom::WindowShowState GetRestoredState() const override;
  gfx::Rect GetBounds() const override;
  void Show() override;
  void Hide() override;
  bool IsVisible() const override;
  void ShowInactive() override;
  void Close() override;
  void Activate() override;
  void Deactivate() override;
  void Maximize() override;
  void Minimize() override;
  void Restore() override;
  void SetBounds(const gfx::Rect& bounds) override;
  void FlashFrame(bool flash) override;
  ui::ZOrderLevel GetZOrderLevel() const override;
  void SetZOrderLevel(ui::ZOrderLevel order) override;
  bool IsOnCurrentWorkspace() const override;
  bool IsVisibleOnScreen() const override;
  void SetTopControlsShownRatio(content::WebContents* web_contents, float ratio) override;
  bool DoBrowserControlsShrinkRendererSize( const content::WebContents* contents) const override;
  ui::NativeTheme* GetNativeTheme() override;
  const ui::ThemeProvider* GetThemeProvider() const override;
  const ui::ColorProvider* GetColorProvider() const override;
  int GetTopControlsHeight() const override;
  void SetTopControlsGestureScrollInProgress(bool in_progress) override;
  std::vector<StatusBubble*> GetStatusBubbles() override;
  void UpdateTitleBar() override;
  void UpdateLoadingAnimations(bool is_visible) override;
  void SetStarredState(bool is_starred);
  bool IsTabModalPopupDeprecated() const;
  void SetIsTabModalPopupDeprecated( bool is_tab_modal_popup_deprecated);
  void OnActiveTabChanged(content::WebContents* old_contents, content::WebContents* new_contents, int index, int reason) override;
  void OnTabDetached(content::WebContents* contents, bool was_active) override;
  gfx::Size GetContentsSize() const override;
  void SetContentsSize(const gfx::Size& size) override;
  // 155 removed UpdatePageActionIcon / ExecutePageActionIconForTesting AND the
  // PageActionIconType enum itself from the tree, so the no-op stubs are gone.
  autofill::AutofillBubbleHandler* GetAutofillBubbleHandler() override;
  // 155 added GetAcceleratorProvider() as a pure virtual on BrowserWindow;
  // Millie has no Views accelerator provider, so return null (as
  // TestBrowserWindow does).
  ui::AcceleratorProvider* GetAcceleratorProvider() override;
  LocationBar* GetLocationBar() const override;
  void SetFocusToLocationBar(bool is_user_initiated) override;
  void UpdateReloadStopState(bool is_loading, bool force) override;
  void UpdateToolbar(content::WebContents* contents) override;
  bool UpdateToolbarSecurityState() override;
  void UpdateCustomTabBarVisibility(bool visible, bool animate) override;
  void ResetToolbarTabState(content::WebContents* contents) override;
  void FocusToolbar() override;
  void ToolbarSizeChanged(bool is_animating) override;
  void TabDraggingStatusChanged(bool is_dragging) override;
  void LinkOpeningFromGesture(WindowOpenDisposition disposition) override;
  void FocusAppMenu() override;
  // 150 removed these from the BrowserWindow interface; kept as no-op members
  // (definitions remain in the .mm) but no longer 'override'.
  void FocusInactivePopupForAccessibility();
  void RotatePaneFocus(bool forwards);
  void FocusWebContentsPane();
  bool IsTabStripEditable() const override;
  void DisableTabStripEditingForTesting() override;
  bool IsToolbarVisible() const override;
  bool IsToolbarShowing() const override;
  bool IsLocationBarVisible() const override;
  void ShowUpdateChromeDialog() override;
  void ShowIntentPickerBubble( std::vector<apps::IntentPickerAppInfo> app_info, bool show_stay_in_chrome, bool show_remember_selection, apps::IntentPickerBubbleType bubble_type, const std::optional<url::Origin>& initiating_origin, IntentPickerResponse callback) override;
  void ShowBookmarkBubble(const GURL& url, bool already_bookmarked) override;
  ShowTranslateBubbleResult ShowTranslateBubble( content::WebContents* contents, translate::TranslateStep step, const std::string& source_language, const std::string& target_language, translate::TranslateErrors error_type, bool is_user_gesture) override;
  void StartPartialTranslate(const std::string& source_language, const std::string& target_language, const std::u16string& text_selection);
  DownloadBubbleUIController* GetDownloadBubbleUIController() override;
  void ConfirmBrowserCloseWithPendingDownloads( int download_count, UnloadController::DownloadCloseType dialog_type, base::OnceCallback<void(bool)> callback) override;
  void ShowAppMenu() override;
  void PreHandleDragUpdate(const content::DropData& drop_data, const gfx::PointF& point) override;
  void PreHandleDragExit() override;
  void HandleDragEnded() override;
  content::KeyboardEventProcessingResult PreHandleKeyboardEvent( const input::NativeWebKeyboardEvent& event) override;
  bool HandleKeyboardEvent( const input::NativeWebKeyboardEvent& event) override;
  std::unique_ptr<FindBar> CreateFindBar() override;
  web_modal::WebContentsModalDialogHost* GetWebContentsModalDialogHost() override;
  web_modal::WebContentsModalDialogHost* GetWebContentsModalDialogHostFor(content::WebContents* web_contents) override;
  void ShowAvatarBubbleFromAvatarButton(bool is_source_accelerator) override;
  // Millie: these were removed from BrowserWindow in Chromium 158; keep the
  // (now dead) implementations but drop `override` so they still compile.
  void MaybeShowProfileSwitchIPH();
  void MaybeShowSupervisedUserProfileSignInIPH();
  // Millie: added as pure-virtual in Chromium 158. Millie's window is non-normal
  // (SwiftUI chrome, no Views pinned-toolbar), so return null per the interface.
  PinnedToolbarActions* GetPinnedToolbarActions() override;
  void ShowHatsDialog( const std::string& site_id, const std::optional<std::string>& hats_histogram_name, const std::optional<uint64_t> hats_survey_ukm_id, base::OnceClosure success_callback, base::OnceClosure failure_callback, const SurveyBitsData& product_specific_bits_data, const SurveyStringData& product_specific_string_data) override;
  ExclusiveAccessContext* GetExclusiveAccessContext() override;
  std::string GetWorkspace() const override;
  bool IsVisibleOnAllWorkspaces() const override;
  void ShowEmojiPanel() override;
  std::unique_ptr<content::EyeDropper> OpenEyeDropper( content::RenderFrameHost* frame, content::EyeDropperListener* listener) override;
  void ShowCaretBrowsingDialog() override;
  void CreateTabSearchBubble() override;
  void CloseTabSearchBubble() override;
  void ShowIncognitoClearBrowsingDataDialog() override;
  void ShowIncognitoHistoryDisclaimerDialog() override;
  bool IsUnframedModeEnabled() const override;
  bool GetCanResize() override;
  ui::mojom::WindowShowState GetWindowShowState() const override;
  void ShowChromeLabs() override;
  BrowserView* AsBrowserView() override;
  void DeleteBrowserWindow() override;

 private:
  Browser* browser_;  // Weak; the Browser owns this window.
  MoriModalDialogHost modal_dialog_host_;
  MoriExclusiveAccessContext exclusive_access_context_;
  MoriLocationBar location_bar_;
};

#endif  // CHROME_BROWSER_UI_MORI_MORI_BROWSER_WINDOW_H_
