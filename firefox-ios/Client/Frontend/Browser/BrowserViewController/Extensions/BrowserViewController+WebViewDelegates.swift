// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at http://mozilla.org/MPL/2.0/

import Foundation
import CryptoKit
import Common
@preconcurrency import WebKit
import Shared
import UIKit
import Photos
import SafariServices
import WebEngine

// MARK: - WKUIDelegate
extension BrowserViewController: WKUIDelegate {
    static let telURLAllowedCharacters = CharacterSet(charactersIn: "0123456789+-.()#*,;")

    // Characters left unescaped when rebuilding the URL; everything else is percent-encoded.
    static let callingSchemeTargetAllowedCharacters = CharacterSet.alphanumerics
        .union(CharacterSet(charactersIn: "-._~@+"))

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard let parentTab = tabManager[webView] else { return nil }
        guard parentTab.popupThrottler.canShowAlert(type: .popupWindow) else {
            logger.log("Popup window disallowed for exceeding threshold for tab.", level: .info, category: .webview)
            return nil
        }
        parentTab.popupThrottler.willShowAlert(type: .popupWindow)

        guard !navigationAction.isInternalUnprivileged,
              shouldRequestBeOpenedAsPopup(navigationAction.request)
        else {
            guard let url = navigationAction.request.url else { return nil }

            if url.scheme == "whatsapp" && UIApplication.shared.canOpenURL(url) {
                UIApplication.shared.open(url, options: [:])
            } else if url.scheme == "mailto" {
                handleMailToNavigation(url: url)
            } else if ["sms", "tel", "facetime", "facetime-audio"].contains(url.scheme) {
                handleSpecialSchemeNavigation(url: url, tab: parentTab)
            }

            return nil
        }

        let shouldBlockExternalApps = profile.prefs.boolForKey(PrefsKeys.BlockOpeningExternalApps) ?? false
        if !shouldBlockExternalApps, navigationAction.canOpenExternalApp, let url = navigationAction.request.url {
            UIApplication.shared.open(url)
            return nil
        }

        let navigationUrl = navigationAction.request.url

        // Check for "data" scheme using WebViewNavigationHandlerImplementation
        let navigationHandler = WebViewNavigationHandlerImplementation { _ in }
        var shouldAllowDataScheme = true
        if navigationHandler.shouldFilterDataScheme(url: navigationUrl) {
            shouldAllowDataScheme = navigationHandler.shouldAllowDataScheme(for: navigationUrl)
        }

        guard shouldAllowDataScheme else { return nil }

        // If the page uses `window.open()` or `[target="_blank"]`, open the page in a new tab.
        // IMPORTANT!!: WebKit will perform the `URLRequest` automatically!! Attempting to do
        // the request here manually leads to incorrect results!!
        let newTab = tabManager.addPopupForParentTab(
            profile: profile,
            parentTab: parentTab,
            configuration: configuration
        )

        // Set new tab url to about:blank because webViews created through this callback are always popups
        newTab.url = URL(string: "about:blank")

        // Select the new tab immediately
        tabManager.selectTab(newTab)

        return newTab.webView
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo
    ) async {
        var messageAlert = MessageAlert(message: message,
                                        frame: frame)

        if jsAlertExceedsSpamLimits(webView) {
            await handleSpammedJSAlert()
        } else if shouldDisplayJSAlertForWebView(webView) {
            logger.log("JavaScript \(messageAlert.type.rawValue) panel will be presented.", level: .info, category: .webview)
            await withCheckedContinuation { (continuation: CheckedContinuation<Void?, Never>) in
                messageAlert.continuation = continuation

                let alertController = messageAlert.alertController()
                alertController.delegate = self
                present(alertController, animated: true)
            }
        } else if let promptingTab = tabManager[webView], !alertCouldFreezeSelectedTab(webView) {
            logger.log("JavaScript \(messageAlert.type.rawValue) panel is queued.", level: .info, category: .webview)

            await withCheckedContinuation { (continuation: CheckedContinuation<Void?, Never>) in
                messageAlert.continuation = continuation
                promptingTab.queueJavascriptAlertPrompt(messageAlert)
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo
    ) async -> Bool {
        var confirmAlert = ConfirmPanelAlert(message: message, frame: frame)

        if jsAlertExceedsSpamLimits(webView) {
            await handleSpammedJSAlert()
            return false
        } else if shouldDisplayJSAlertForWebView(webView) {
            logger.log("JavaScript \(confirmAlert.type.rawValue) panel will be presented.", level: .info, category: .webview)
            return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                confirmAlert.continuation = continuation

                let alertController = confirmAlert.alertController()
                alertController.delegate = self
                present(alertController, animated: true)
            }
        } else if let promptingTab = tabManager[webView], !alertCouldFreezeSelectedTab(webView) {
            logger.log("JavaScript \(confirmAlert.type.rawValue) panel is queued.", level: .info, category: .webview)

            return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                confirmAlert.continuation = continuation
                promptingTab.queueJavascriptAlertPrompt(confirmAlert)
            }
        } else {
            if alertCouldFreezeSelectedTab(webView) {
                // Alert is from tab sharing the visible tab's WebContent process (window.open
                // popup); we drop it rather than block, which would freeze the visible tab
                // and allow for potential spoofing.
            } else {
                logger.log("JavaScript \(confirmAlert.type.rawValue) not shown. This shouldn't happen.",
                           level: .warning,
                           category: .webview)
            }
            return false
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo
    ) async -> String? {
        var textInputAlert = TextInputAlert(message: prompt, frame: frame, defaultText: defaultText)

        if jsAlertExceedsSpamLimits(webView) {
            await handleSpammedJSAlert()
            return nil
        } else if shouldDisplayJSAlertForWebView(webView) {
            logger.log("JavaScript \(textInputAlert.type.rawValue) panel will be presented.", level: .info, category: .webview)
            return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                textInputAlert.continuation = continuation

                let alertController = textInputAlert.alertController()
                alertController.delegate = self
                present(alertController, animated: true)
            }
        } else if let promptingTab = tabManager[webView], !alertCouldFreezeSelectedTab(webView) {
            logger.log("JavaScript \(textInputAlert.type.rawValue) panel is queued.", level: .info, category: .webview)

            return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                textInputAlert.continuation = continuation
                promptingTab.queueJavascriptAlertPrompt(textInputAlert)
            }
        } else {
            if alertCouldFreezeSelectedTab(webView) {
                // Alert is from tab sharing the visible tab's WebContent process (window.open
                // popup); we drop it rather than block, which would freeze the visible tab
                // and allow for potential spoofing.
            } else {
                logger.log("JavaScript \(textInputAlert.type.rawValue) not shown. This shouldn't happen.",
                           level: .warning,
                           category: .webview)
            }
            return nil
        }
    }

    func webViewDidClose(_ webView: WKWebView) {
        Task { @MainActor in
            if let tab = tabManager[webView] {
                // Need to wait here in case we're waiting for a pending `window.open()`.
                try? await Task.sleep(nanoseconds: NSEC_PER_MSEC * 100)
                tabsPanelTelemetry.tabClosed(mode: tab.isPrivate ? .private : .normal)
                tabManager.removeTab(tab.tabUUID)
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
        completionHandler: @escaping @MainActor (UIContextMenuConfiguration?) -> Void
    ) {
        guard let url = elementInfo.linkURL, let currentTab = tabManager.selectedTab else {
            pendingContextMenuTelemetry = nil
            completionHandler(nil)
            return
        }
        let contextHelper = currentTab.getContentScript(name: ContextMenuHelper.name()) as? ContextMenuHelper
        let elements = Self.resolveContextMenuElements(for: url, from: contextHelper)

        completionHandler(contextMenuConfiguration(for: url, webView: webView, elements: elements))

        let origin: ContextMenuTelemetry.OriginExtra = elements.image != nil ? .imageLink : .webLink
        pendingContextMenuTelemetry = (url: url, origin: origin)
        contextMenuTelemetry.shown(origin: origin)
    }

    func webView(_ webView: WKWebView, contextMenuDidEndForElement elementInfo: WKContextMenuElementInfo) {
        guard let url = elementInfo.linkURL else { return }
        contextMenuDidEnd(for: url)
    }

    /// Split out from the delegate method above because `WKContextMenuElementInfo` declares its
    /// initializer unavailable, so it can't be constructed to unit test the delegate method directly.
    func contextMenuDidEnd(for url: URL) {
        // Both sides come straight from WebKit's own `elementInfo.linkURL`, so a stale slot left by a
        // long press whose dismiss never fired is only ever consumed by the matching gesture's dismiss.
        if let pending = pendingContextMenuTelemetry, pending.url == url {
            contextMenuTelemetry.dismissed(origin: pending.origin)
        }
        pendingContextMenuTelemetry = nil

        guard let currentTab = tabManager.selectedTab else { return }
        let contextHelper = currentTab.getContentScript(name: ContextMenuHelper.name()) as? ContextMenuHelper
        if Self.shouldResetContextMenuElements(afterDismissing: url, contextHelper: contextHelper) {
            contextHelper?.reset()
        }
    }

    /// WebKit's native long-press gesture that triggers this delegate isn't synchronized with the page's
    /// `touchstart`/`mousedown` listener that reports link/image details across the JS bridge, so that data
    /// can still be missing, or belong to a previous long press, once WebKit asks for a menu. `elementInfo.linkURL`
    /// comes straight from WebKit and is always current, so it's used as-is; the JS-sourced data is only trusted
    /// when its link matches, and otherwise a native-only fallback keeps the custom menu (and its actions like
    /// "Open in Private Tab") from being replaced with WebKit's default one. See FXIOS-14918.
    ///
    /// The fallback title uses `normalizedHost`, not `normalizedHostWithLRI`: this title can flow into
    /// "Bookmark Link" as the saved bookmark's title, and `normalizedHostWithLRI`'s bidi isolate marks
    /// are only meant for on-screen display, not for persisting into stored data.
    static func resolveContextMenuElements(
        for url: URL,
        from contextHelper: ContextMenuHelper?
    ) -> ContextMenuHelper.Elements {
        matchingContextHelperElements(contextHelper, url)
            ?? ContextMenuHelper.Elements(link: url, image: nil, title: url.normalizedHost, alt: nil)
    }

    /// Whether `contextHelper.elements` still belongs to the long press that's being dismissed. WebKit's
    /// dismiss callback for an earlier long press can fire after a later long press has already reported
    /// its own elements over the JS bridge; resetting unconditionally would discard that newer data. See FXIOS-14918.
    static func shouldResetContextMenuElements(afterDismissing url: URL, contextHelper: ContextMenuHelper?) -> Bool {
        matchingContextHelperElements(contextHelper, url) != nil
    }

    /// The JS bridge builds its link by percent-encoding the raw string it reads from the page, while WebKit
    /// builds `elementInfo.linkURL` natively; for an internationalized domain the two land on different but
    /// equivalent encodings (Unicode vs. Punycode host), so a raw `URL` equality check treats them as a mismatch.
    /// Round-tripping the host through `URLComponents` normalizes both to the same Punycode form before comparing.
    private static func matchingContextHelperElements(
        _ contextHelper: ContextMenuHelper?,
        _ url: URL
    ) -> ContextMenuHelper.Elements? {
        guard let elements = contextHelper?.elements,
              let jsLink = elements.link,
              normalizedForHostComparison(jsLink) == normalizedForHostComparison(url)
        else { return nil }
        return elements
    }

    private static func normalizedForHostComparison(_ url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        guard let host = components.host else { return components.url }
        var hostOnly = URLComponents()
        hostOnly.host = host
        components.host = hostOnly.url?.host ?? host
        return components.url
    }

    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
    ) {
        // If the tab isn't the selected one or we're on the homepage, do not show the media capture prompt
        guard tabManager.selectedTab?.webView === webView, !contentContainer.hasAnyHomepage else {
            decisionHandler(.deny)
            return
        }

        decisionHandler(.prompt)
    }

    // MARK: - Helpers

    private func handleSpammedJSAlert() async {
        // User is being spammed. Squelch alert. Note that we have to do this after
        // a delay to avoid JS that could spin the CPU endlessly.
        try? await Task.sleep(nanoseconds: 5_000_000_000)
    }

    private func contextMenuConfiguration(for url: URL,
                                          webView: WKWebView,
                                          elements: ContextMenuHelper.Elements) -> UIContextMenuConfiguration {
        return UIContextMenuConfiguration(identifier: nil,
                                          previewProvider: contextMenuPreviewProvider(for: url, webView: webView),
                                          actionProvider: contextMenuActionProvider(for: url,
                                                                                    webView: webView,
                                                                                    elements: elements))
    }

    private func contextMenuActionProvider(for url: URL,
                                           webView: WKWebView,
                                           elements: ContextMenuHelper.Elements) -> UIContextMenuActionProvider {
        return { [self] (suggested) -> UIMenu? in
            guard let currentTab = tabManager.selectedTab else { return nil }

            let isPrivate = currentTab.isPrivate

            let actions = createActions(isPrivate: isPrivate,
                                        url: url,
                                        addTab: self.addTab,
                                        title: elements.title,
                                        image: elements.image,
                                        currentTab: currentTab,
                                        webView: webView)
            return UIMenu(title: url.normalizedHostWithLRI ?? url.absoluteString, children: actions)
        }
    }

    private func contextMenuPreviewProvider(for url: URL, webView: WKWebView) -> UIContextMenuContentPreviewProvider? {
        let provider: UIContextMenuContentPreviewProvider = {
            guard self.profile.prefs.boolForKey(PrefsKeys.ContextMenuShowLinkPreviews) ?? true else { return nil }

            let previewViewController = ContextMenuPreviewViewController()
            previewViewController.view.isUserInteractionEnabled = false

            let configuration = webView.configuration
            // Ensures the preview doesn't autoplay media [FXIOS-15375]
            configuration.allowsInlineMediaPlayback = false
            configuration.allowsPictureInPictureMediaPlayback = false
            configuration.mediaTypesRequiringUserActionForPlayback = .all
            configuration.allowsAirPlayForMediaPlayback = false
            let clonedWebView = WKWebView(frame: webView.frame, configuration: configuration)

            previewViewController.view.addSubview(clonedWebView)
            clonedWebView.pinToSuperview()

            clonedWebView.load(URLRequest(url: url))

            return previewViewController
        }
        return provider
    }

    func addTab(rURL: URL, isPrivate: Bool, currentTab: Tab) {
        var setAddTabAdSearchParam = false
        let adUrl = rURL.absoluteString
        if canTrackAds(tab: currentTab, adUrl: adUrl) {
            AdsTelemetryHelper.trackAdsClickedOnPage(providerName: currentTab.adsProviderName)
            currentTab.adsTelemetryUrlList.removeAll()
            currentTab.adsTelemetryRedirectUrlList.removeAll()
            currentTab.adsProviderName = ""

            // Set the tab search param from current tab considering we need
            // the values in order to cope with ad redirects
        } else if !currentTab.adsProviderName.isEmpty {
            setAddTabAdSearchParam = true
        }

        let tab = tabManager.addTab(
            URLRequest(url: rURL as URL),
            afterTab: currentTab,
            isPrivate: isPrivate
        )

        if setAddTabAdSearchParam {
            tab.adsProviderName = currentTab.adsProviderName
            tab.adsTelemetryUrlList = currentTab.adsTelemetryUrlList
            tab.adsTelemetryRedirectUrlList = currentTab.adsTelemetryRedirectUrlList
        }

        // We are showing the toast always now
        showToastBy(isPrivate: isPrivate, tab: tab)
    }

    func canTrackAds(tab: Tab, adUrl: String) -> Bool {
        return tab == self.tabManager.selectedTab &&
               !tab.adsTelemetryUrlList.isEmpty &&
               tab.adsTelemetryUrlList.contains(adUrl) &&
               !tab.adsProviderName.isEmpty
    }

    func showToastBy(isPrivate: Bool, tab: Tab) {
        var toastLabelText: String

        if isPrivate {
            toastLabelText = .ContextMenuButtonToastNewPrivateTabOpenedLabelText
        } else {
            toastLabelText = .ContextMenuButtonToastNewTabOpenedLabelText
        }

        let viewModel = ButtonToastViewModel(labelText: toastLabelText,
                                             buttonText: .ContextMenuButtonToastNewTabOpenedButtonText)
        let toast = ButtonToast(viewModel: viewModel,
                                theme: self.currentTheme(),
                                completion: { [weak self, weak tab] buttonPressed in
            if buttonPressed, let tab {
                self?.tabManager.selectTab(tab)
                self?.overlayManager.switchTab(shouldCancelLoading: true)
            }
        })
        show(toast: toast)
    }

    func createActions(isPrivate: Bool,
                       url: URL,
                       addTab: @escaping @MainActor (URL, Bool, Tab) -> Void,
                       title: String?,
                       image: URL?,
                       currentTab: Tab,
                       webView: WKWebView) -> [UIAction] {
        let actionBuilder = WebContextMenuActionsProvider(menuType: image != nil ? .image : .web)
        let isJavascriptScheme = (url.scheme?.caseInsensitiveCompare("javascript") == .orderedSame)

        if !isPrivate && !isJavascriptScheme {
            actionBuilder.addOpenInNewTab(url: url, currentTab: currentTab, addTab: addTab)
        }

        if !isJavascriptScheme {
            actionBuilder.addOpenInNewPrivateTab(url: url, currentTab: currentTab, addTab: addTab)
        }

        // The context menu is built synchronously on the main thread, so we cap the bookmark
        // lookup with a short timeout instead of blocking indefinitely on a contended Places
        // DB (which could trip the watchdog). On timeout we default to "not bookmarked".
        let isBookmarkedSite = profile.places.isBookmarked(url: url.absoluteString)
                               .value(timeout: .milliseconds(100))?.successValue ?? false
        if isBookmarkedSite {
            actionBuilder.addRemoveBookmarkLink(urlString: url.absoluteString,
                                                title: title,
                                                removeBookmark: self.removeBookmark)
        } else {
            actionBuilder.addBookmarkLink(url: url, title: title, addBookmark: self.addBookmark)
        }

        if !isJavascriptScheme {
            actionBuilder.addDownload(url: url, currentTab: currentTab, assignWebView: assignWebView)
        }

        actionBuilder.addCopyLink(url: url)

        actionBuilder.addShare(url: url,
                               tabManager: tabManager,
                               webView: webView,
                               view: view,
                               navigationHandler: navigationHandler,
                               contentContainer: contentContainer)

        if let url = image {
            if isGoogleLensActionAvailable() {
                actionBuilder.addSearchWithGoogleLens(url: url, searchGoogleLens: searchGoogleLens(forImageURL:))
            }

            actionBuilder.addSaveImage(url: url,
                                       getImageData: getImageData,
                                       writeToPhotoAlbum: writeToPhotoAlbum)

            actionBuilder.addCopyImage(url: url)

            actionBuilder.addCopyImageLink(url: url)
        }

        return actionBuilder.build()
    }

    private func isGoogleLensActionAvailable() -> Bool {
        guard featureFlagsProvider.isEnabled(.googleLens),
              userPreferences.getPreferenceFor(.googleLens),
              let defaultEngine = searchEnginesManager.defaultEngine,
              !defaultEngine.isCustomEngine
        else { return false }

        return defaultEngine.isGoogleEngine
    }

    private func searchGoogleLens(forImageURL url: URL) {
        let telemetry = googleLensTelemetry
        let source: GoogleLensTelemetry.Source = .contextMenu
        let timerId = telemetry.startSearchTimer(source: source)
        getImageData(url,
                     success: { [weak self] data in
            guard let image = UIImage(data: data), let navigationHandler = self?.navigationHandler else {
                telemetry.cancelSearchTimer(source: source, timerId: timerId)
                return
            }
            navigationHandler.searchGoogleLens(with: image,
                                               source: source,
                                               searchTimerId: timerId)
        }, failure: {
            telemetry.cancelSearchTimer(source: source, timerId: timerId)
        })
    }

    /// Reports the completion of an in-flight Google Lens image search (see `googleLensSearches`)
    /// once its results page finishes loading or fails, then clears the tracked state.
    private func recordGoogleLensSearchCompletedIfNeeded(for tab: Tab?, succeeded: Bool) {
        guard let tab, let search = googleLensSearches.removeValue(forKey: tab.tabUUID) else { return }
        if let timerId = search.searchTimerId {
            googleLensTelemetry.stopSearchTimer(source: search.source, timerId: timerId)
        }
        googleLensTelemetry.searchCompleted(source: search.source,
                                            succeeded: succeeded,
                                            httpStatusCode: search.httpStatusCode)
    }

    func assignWebView(_ webView: WKWebView?) {
        pendingDownloadWebView = webView
    }

    func writeToPhotoAlbum(image: UIImage) {
        UIImageWriteToSavedPhotosAlbum(image, self, #selector(saveError), nil)
    }

    @objc
    func saveError(_ image: UIImage, didFinishSavingWithError error: Error?, contextInfo: UnsafeRawPointer) {
        guard error != nil else { return }
        DispatchQueue.main.async {
            let accessDenied = UIAlertController(
                title: .PhotoLibraryFirefoxWouldLikeAccessTitle,
                message: .PhotoLibraryFirefoxWouldLikeAccessMessage,
                preferredStyle: .alert
            )
            let dismissAction = UIAlertAction(title: .CancelString, style: .default, handler: nil)
            accessDenied.addAction(dismissAction)
            let settingsAction = UIAlertAction(title: .OpenSettingsString, style: .default ) { _ in
                DefaultApplicationHelper().openSettings()
            }
            accessDenied.addAction(settingsAction)
            self.present(accessDenied, animated: true, completion: nil)
        }
    }
}

// MARK: - WKNavigationDelegate
extension BrowserViewController: WKNavigationDelegate {
    /// Called when the WKWebView's content process has gone away. If this happens for the currently selected tab
    /// then we immediately reload it.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if let tab = tabManager.selectedTab, tab.webView == webView {
            tab.consecutiveCrashes += 1

            // Only automatically attempt to reload the crashed
            // tab three times before giving up.
            if tab.consecutiveCrashes < 3 {
                logger.log("The webview has crashed, trying to reload. Attempt number: \(tab.consecutiveCrashes)",
                           level: .warning,
                           category: .webview)

                tabsTelemetry.trackConsecutiveCrashTelemetry(attemptNumber: tab.consecutiveCrashes)

                webView.reload()
            } else {
                tab.consecutiveCrashes = 0
            }
        }
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation?) {
        guard let tab = tabManager[webView] else { return }

        if !tab.adsTelemetryUrlList.isEmpty,
           !tab.adsProviderName.isEmpty,
           let webUrl = webView.url {
            tab.adsTelemetryRedirectUrlList.append(webUrl)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation?) {
        if tabManager.selectedTab?.webView !== webView { return }

        // Note the main frame JSContext (i.e. document, window) is not available yet.
        if let tab = tabManager[webView], let blocker = tab.contentBlocker {
            blocker.clearPageStats()
        }

        updateFindInPageVisibility(isVisible: false)
        updateZoomPageBarVisibility(visible: false)

        // If we are going to navigate to a new page, hide the reader mode button. Unless we
        // are going to a about:reader page. Then we keep it on screen: it will change status
        // (orange color) as soon as the page has loaded.
        if let url = webView.url {
            guard !url.isReaderModeURL else { return }
            hideReaderModeBar(animated: false)
        }
    }

    // This is the place where we decide what to do with a new navigation action. There are a number of special schemes
    // and http(s) urls that need to be handled in a different way. All the logic for that is inside this delegate
    // method.
    @MainActor
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url,
              let tab = tabManager[webView]
        else {
            decisionHandler(.cancel)
            return
        }

        if navigationAction.targetFrame?.isMainFrame != false {
            NanokPilotPolicy.shared.updateNetworkRules(for: webView)
        }
        if handleNanokNavigation(webView, url: url, action: navigationAction, tab: tab,
                                 decisionHandler: decisionHandler) { return }

        if tab == tabManager.selectedTab,
           navigationAction.navigationType == .linkActivated,
           !tab.adsTelemetryUrlList.isEmpty {
            handleAdsTelemetryForNavigation(url: url, tab: tab)
        }

        if InternalURL.isValid(url: url) {
            handleInternalURLNavigation(url: url, navigationAction: navigationAction, decisionHandler: decisionHandler)
            return
        }

        // Bugzilla #1979499
        if (url.scheme ?? "").lowercased() == "fido" {
            decisionHandler(.cancel)
            return
        }

        // First special case are some schemes that are about Calling. We prompt the user to confirm this action. This
        // gives us the exact same behaviour as Safari.
        if ["sms", "tel", "facetime", "facetime-audio"].contains(url.scheme) {
            handleSpecialSchemeNavigation(url: url, tab: tab)
            decisionHandler(.cancel)
            return
        }

        if url.scheme == "about" {
            decisionHandler(.allow)
            return
        }

        let shouldBlockExternalApps = profile.prefs.boolForKey(PrefsKeys.BlockOpeningExternalApps) ?? false

        if isStoreURL(url) {
            decisionHandler(.cancel)
            if !shouldBlockExternalApps {
                handleStoreURLNavigation(url: url)
            }
            return
        }

        // Handles custom mailto URL schemes.
        if url.scheme == "mailto" {
            handleMailToNavigation(url: url)
            decisionHandler(.cancel)
            return
        }

        // Handle Universal link for Firefox wallpaper setting
        if isFirefoxUniversalWallpaperSetting(url) {
            navigationHandler?.show(settings: .wallpaper)
            decisionHandler(.cancel)
            return
        }

        // Handle MarketplaceKit URL
        if url.scheme == "marketplace-kit" {
            handleMarketplaceKitNavigation(navigationAction: navigationAction, decisionHandler: decisionHandler)
            return
        }

        let navigationHandler = WebViewNavigationHandlerImplementation(decisionHandler: decisionHandler)
        if navigationHandler.shouldFilterDataScheme(url: url) {
            navigationHandler.filterDataScheme(url: url, navigationAction: navigationAction)
            return
        }

        // Handle keyboard shortcuts on link presses from webpage navigation (ex: Cmd + Tap on Link)
        if navigationAction.navigationType == .linkActivated, navigateLinkShortcutIfNeeded(url: url) {
            decisionHandler(.cancel)
            return
        }

        // This is the normal case, opening a http or https url, which we handle by loading them in this WKWebView.
        // We always allow this. Additionally, data URIs are also handled just like normal web pages.
        if let scheme = url.scheme, ["http", "https", "blob", "file"].contains(scheme) {
            handleWebURLNavigation(
                webView: webView,
                url: url,
                tab: tab,
                navigationAction: navigationAction,
                shouldBlockExternalApps: shouldBlockExternalApps,
                decisionHandler: decisionHandler
            )
            return
        }

        if let scheme = url.scheme, !scheme.contains("firefox"), !shouldBlockExternalApps, !tab.isPrivate {
            handleCustomSchemeURLNavigation(url: url, navigationAction: navigationAction)
        }

        if url.scheme == ReaderModeSchemeHandler.scheme {
            decisionHandler(.allow)
            return
        }

        decisionHandler(.cancel)
    }

    private func handleAdsTelemetryForNavigation(url: URL, tab: Tab) {
        let adUrl = url.absoluteString
        if tab.adsTelemetryUrlList.contains(adUrl) {
            if !tab.adsProviderName.isEmpty {
                AdsTelemetryHelper.trackAdsClickedOnPage(providerName: tab.adsProviderName)
            }

            tab.adsTelemetryUrlList.removeAll()
            tab.adsTelemetryRedirectUrlList.removeAll()
            tab.adsProviderName = ""
        }
    }

    private func handleInternalURLNavigation(
        url: URL,
        navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        if navigationAction.navigationType != .backForward,
           navigationAction.isInternalUnprivileged {
            logger.log("Denying unprivileged request: \(navigationAction.request)",
                       level: .warning,
                       category: .webview)
            decisionHandler(.cancel)
            return
        }

        decisionHandler(.allow)
    }

    private func handleSpecialSchemeNavigation(url: URL, tab: Tab) {
        guard tab.popupThrottler.canShowAlert(type: .externalScheme) else { return }
        tab.popupThrottler.willShowAlert(type: .externalScheme)

        // When the scheme is opened from a window.open() popup, we move to its opener. Otherwise we
        // move to the tab that initiated it. tab.requiredPopupConfiguration is only set if it
        // was opened with window.open()
        let originatingTab = (tab.requiredPopupConfiguration != nil ? tab.parent : nil) ?? tab
        if tabManager.selectedTab !== originatingTab {
            tabManager.selectTab(originatingTab)
        }

        if url.scheme == "sms" { // All the other types show a native prompt
            showExternalAlert(withText: .ExternalSmsLinkConfirmation) { _ in
                UIApplication.shared.open(url, options: [:])
            }
        } else {
            // tel, facetime, and facetime-audio open a native prompt. Strip the url down to a
            // valid phone number (or email for FaceTime) first. We do this
            // to avoid phishing scams or other modifications to the system prompt,
            // see https://bugzilla.mozilla.org/show_bug.cgi?id=1328815
            guard let sanitizedURL = sanitizedCallingSchemeURL(url) else {
                logger.log("Blocked calling-scheme URL with no valid target after sanitization",
                           level: .warning,
                           category: .webview)
                return
            }
            UIApplication.shared.open(sanitizedURL, options: [:])
        }
    }

    private func sanitizedCallingSchemeURL(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(),
              ["tel", "facetime", "facetime-audio"].contains(scheme)
        else { return nil }

        // strips the scheme, colon, and any leading slashes
        var rawTarget = String(url.absoluteString.dropFirst(scheme.count + 1))
        for _ in 0...1 where rawTarget.hasPrefix("/") {
            rawTarget = String(rawTarget.dropFirst(1))
        }
        let decodedTarget = rawTarget.removingPercentEncoding ?? rawTarget

        // Prefer an email for FaceTime targets containing an "@". If there's an "@" but no valid email,
        // fall back to a phone number. Everything else is treated as a phone number.
        // We rebuild the url from whatever we find
        let matches = TextContentDetector.getTextContent(decodedTarget)
        let email = (scheme != "tel" && decodedTarget.contains("@")) ? firstEmail(in: matches) : nil
        let target = email ?? firstPhoneNumber(in: matches, fallback: decodedTarget)

        guard let target,
              let encodedTarget = target.addingPercentEncoding(
                withAllowedCharacters: Self.callingSchemeTargetAllowedCharacters),
              let sanitizedURL = URL(string: "\(scheme):\(encodedTarget)")
        else { return nil }

        return sanitizedURL
    }

    // Returns the first email address in the detected matches, or nil if none
    private func firstEmail(in matches: [NSTextCheckingResult]?) -> String? {
        guard let mailtoURL = matches?.first(where: { $0.url?.scheme?.lowercased() == "mailto" })?.url
        else { return nil }
        return String(mailtoURL.absoluteString.dropFirst("mailto:".count))
    }

    // Returns the first detected phone number. If no phone numbers are detected, we strip <fallback>
    // of all non-phonenumber characters, returns nil if nothing remains
    private func firstPhoneNumber(in matches: [NSTextCheckingResult]?, fallback: String) -> String? {
        if let detected = matches?.first(where: { $0.resultType == .phoneNumber })?.phoneNumber {
            return detected
        }

        let stripped = String(String.UnicodeScalarView(
            fallback.unicodeScalars.filter { Self.telURLAllowedCharacters.contains($0) }
        ))
        return stripped.isEmpty ? nil : stripped
    }

    private func handleStoreURLNavigation(url: URL) {
        // Make sure to wait longer than delaySelectingNewPopupTab to ensure selectedTab is correct
        // Otherwise the AppStoreAlert is shown on the wrong tab
        // TODO: FXIOS-14796 - Investigate if we can remove the handleStoreURLNavigation delay
        let delaySelectingNewPopupTab: TimeInterval = 0.2
        let delay: DispatchTime = .now() + delaySelectingNewPopupTab
        DispatchQueue.main.asyncAfter(deadline: delay) { [weak self] in
            self?.showAppStoreAlert { isOpened in
                if isOpened {
                    UIApplication.shared.open(url, options: [:])
                }
                // If a new window was opened for this URL, close it
                if let currentTab = self?.tabManager.selectedTab,
                   currentTab.historyList.count == 1,
                   self?.isStoreURL(currentTab.historyList[0]) ?? false {
                    self?.tabsPanelTelemetry.tabClosed(mode: currentTab.isPrivate ? .private : .normal)
                    self?.tabManager.removeTab(currentTab.tabUUID)
                }
            }
        }
    }

    private func handleMailToNavigation(url: URL) {
        showExternalAlert(withText: .ExternalMailLinkConfirmation) { _ in
            if let mailToMetadata = url.mailToMetadata(),
               let mailScheme = self.profile.prefs.stringForKey(PrefsKeys.KeyMailToOption),
               mailScheme != "mailto" {
                self.mailtoLinkHandler.launchMailClientForScheme(
                    mailScheme,
                    metadata: mailToMetadata,
                    defaultMailtoURL: url
                )
            } else {
                UIApplication.shared.open(url, options: [:])
            }
        }
    }

    private func handleMarketplaceKitNavigation(
        navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        let isMainFrame = isMainFrameNavigation(navigationAction)
        let shouldAllowNavigation = shouldAllowMarketplaceKitNavigation(
            navigationType: navigationAction.navigationType,
            isMainFrame: isMainFrame
        )
        decisionHandler(shouldAllowNavigation ? .allow : .cancel)
    }

    private func handleWebURLNavigation(
        webView: WKWebView,
        url: URL,
        tab: Tab,
        navigationAction: WKNavigationAction,
        shouldBlockExternalApps: Bool,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        // prevent the App from opening universal links
        // https://stackoverflow.com/questions/38450586/prevent-universal-links-from-opening-in-wkwebview-uiwebview
        let allowPolicy = WKNavigationActionPolicy(rawValue: WKNavigationActionPolicy.allow.rawValue + 2) ?? .allow

        if navigationAction.targetFrame?.isMainFrame ?? false {
            tab.changedUserAgent = Tab.ChangeUserAgent.contains(url: url, isPrivate: tab.isPrivate)
        }

        pendingRequests[url.absoluteString] = navigationAction.request

        if tab.changedUserAgent {
            let platformSpecificUserAgent = UserAgent.oppositeUserAgent(domain: url.baseDomain ?? "")
            webView.customUserAgent = platformSpecificUserAgent
        } else {
            webView.customUserAgent = UserAgent.getUserAgent(domain: url.baseDomain ?? "")
        }

        if url.isFileURL,
           tab.shouldDownloadDocument(navigationAction.request),
           let sourceURL = tab.getTemporaryDocumentsSession()[url] {
            let request = URLRequest(url: sourceURL)
            let filename = url.lastPathComponent
            handlePDFDownloadRequest(request: request, tab: tab, filename: filename)
            decisionHandler(.cancel)
            return
        }

        // Read blob data in the web view, including passes opened by JavaScript navigation.
        if url.scheme == "blob" {
            _ = DownloadContentScript.requestBlobDownload(url: url, tab: tab)
            decisionHandler(.cancel)
            return
        }

        let isGoogleDomain = url.host?.contains("google") ?? false
        let isPrivate = tab.isPrivate

        if isPrivate || isGoogleDomain || shouldBlockExternalApps {
            decisionHandler(allowPolicy)
            return
        }

        decisionHandler(.allow)
    }

    private func handleCustomSchemeURLNavigation(url: URL, navigationAction: WKNavigationAction) {
        // Try to open the custom scheme URL, if it doesn't work we show an error alert
        UIApplication.shared.open(url, options: [:]) { openedURL in
            // Do not show error message for JS navigated links or
            // redirect as it's not the result of a user action.
            if !openedURL, navigationAction.navigationType == .linkActivated {
                let alert = UIAlertController(
                    title: nil,
                    message: .ExternalInvalidLinkMessage,
                    preferredStyle: .alert
                )
                alert.addAction(UIAlertAction(title: .OKString, style: .default, handler: nil))
                self.present(alert, animated: true, completion: nil)
            }
        }
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        guard let downloadHelper else {
            logger.log("Unable to access downloadHelper, it is nil", level: .warning, category: .webview)
            return
        }
        handleDownloadFiles(downloadHelper: downloadHelper)
    }

    @MainActor
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let response = navigationResponse.response
        let responseURL = response.url

        if navigationResponse.isForMainFrame {
            tabManager[webView]?.mimeType = response.mimeType
            notificationCenter.post(name: .TabMimeTypeDidSet, withUserInfo: windowUUID.userInfo)
        }

        // Check for google lens web navigation response to record http status code extra
        if let tab = tabManager[webView],
           googleLensSearches[tab.tabUUID] != nil,
           navigationResponse.isForMainFrame,
           let httpResponse = response as? HTTPURLResponse,
           responseURL?.host?.contains("google.com") == true {
            googleLensSearches[tab.tabUUID]?.httpStatusCode = httpResponse.statusCode
        }

        var request: URLRequest?
        if let url = responseURL {
            request = pendingRequests.removeValue(forKey: url.absoluteString)
        }

        // We can only show this content in the web view if this web view is not pending
        // download via the context menu.
        let canShowInWebView = navigationResponse.canShowMIMEType && (webView != pendingDownloadWebView)
        let forceDownload = webView == pendingDownloadWebView
        let cookieStore = webView.configuration.websiteDataStore.httpCookieStore

        if let mimeType = response.mimeType, OpenPassBookHelper.shouldOpenWithPassBook(
            mimeType: mimeType,
            forceDownload: forceDownload) {
            // Open our helper and nullifies the helper when done with it
            let passBookHelper = OpenPassBookHelper(presenter: self)
            await passBookHelper.open(response: response, cookieStore: cookieStore)

            // Cancel this response from the webview.
            return .cancel
        }

        // For USDZ / Reality 3D model files, we can cancel this response from the webView and open the QL previewer instead
        if OpenQLPreviewHelper.shouldOpenPreviewHelper(response: response, forceDownload: forceDownload),
           let tab = tabManager[webView],
           let request = request {
            let temporaryDocument = DefaultTemporaryDocument(preflightResponse: response, request: request)
            let url = await temporaryDocument.download()

            let previewHelper = OpenQLPreviewHelper(presenter: self, withTemporaryDocument: temporaryDocument)
            if previewHelper.canOpen(url: url) {
                // Open our helper and cancel this response from the webview
                tab.quickLookPreviewHelper = previewHelper
                previewHelper.open {
                    // Once the preview is closed, we can safely release this object
                    // and let the temporary document be deleted
                    tab.quickLookPreviewHelper = nil
                }
                return .cancel
            }

            // We don't have a temporary document, fallthrough
        }

        // FIXME(FXIOS-11543): Before FXIOS-11256 all calendar type requests were forwarded to SFSafariViewController.
        // This, however, led to the app crashing sometimes since SFSafariViewController only expects http(s) urls.
        // In order to handle blob urls as well we need to use EventKitUI and parse the calendars ourselves.
        if let url = responseURL,
           ["http", "https"].contains(url.scheme),
           response.mimeType == MIMEType.Calendar {
            let alertMessage: String
            if let baseDomain = url.baseDomain {
                alertMessage = String(format: .Alerts.AddToCalendar.Body, baseDomain)
            } else {
                alertMessage = .Alerts.AddToCalendar.BodyDefault
            }

            let alert = UIAlertController(title: .Alerts.AddToCalendar.Title,
                                          message: alertMessage,
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: .Alerts.AddToCalendar.CancelButton, style: .default))
            alert.addAction(UIAlertAction(title: .Alerts.AddToCalendar.AddButton,
                                          style: .default,
                                          handler: { _ in
                let safariVC = SFSafariViewController(url: url)
                safariVC.modalPresentationStyle = .fullScreen
                self.present(safariVC, animated: true, completion: nil)
            }))
            present(alert, animated: true)
            return .cancel
        }

        if presentConfigurationProfileAlertIfNeeded(for: response) {
            return .cancel
        }

        // Check if this response should be downloaded
        if let downloadHelper = DownloadHelper(request: request, response: response, cookieStore: cookieStore),
            downloadHelper.shouldDownloadFile(canShowInWebView: canShowInWebView,
                                              forceDownload: forceDownload,
                                              isForMainFrame: navigationResponse.isForMainFrame) {
            /// FXIOS-12201: Need to hold reference to downloadHelper,
            /// so we can use this later in `webView(_:navigationResponse:didBecome:)`
            self.downloadHelper = downloadHelper
            return .download
        }

        // If the content type is not HTML, create a temporary document so it can be downloaded and
        // shared to external applications later. Otherwise, clear the old temporary document.
        // NOTE: This should only happen if the request/response came from the main frame, otherwise
        // we may end up overriding the "Share Page With..." action to share a temp file that is not
        // representative of the contents of the web view.
        if navigationResponse.isForMainFrame, let tab = tabManager[webView] {
            let webViewDocFetchEnabled = featureFlagsProvider.isEnabled(.webViewDocumentFetchRefactor)
            if response.mimeType == MIMEType.PDF, let request, !webViewDocFetchEnabled {
                if !tab.shouldDownloadDocument(request) {
                    return .allow
                }
                handlePDFDownloadRequest(request: request, tab: tab, filename: response.suggestedFilename)
                return .cancel
            }
            if response.mimeType != MIMEType.HTML {
                if webViewDocFetchEnabled {
                    // WebView fetch reads the document directly from the view, so no request is required.
                    tab.temporaryDocument = DefaultTemporaryDocument(preflightResponse: response)
                } else if let request {
                    tab.temporaryDocument = DefaultTemporaryDocument(preflightResponse: response,
                                                                     request: request)
                } else {
                    tab.temporaryDocument = nil
                }
            } else {
                tab.temporaryDocument = nil
            }

            tab.mimeType = response.mimeType
        }

        // If none of our helpers are responsible for handling this response,
        // just let the webview handle it as normal.
        return .allow
    }

    /// iOS can only install configuration profiles downloaded by Safari, so for http(s) profile responses this shows
    /// an alert offering to open the profile URL in `SFSafariViewController`, which hands the profile to the system.
    /// Returns `true` if the response is a configuration profile and the alert was shown.
    func presentConfigurationProfileAlertIfNeeded(for response: URLResponse) -> Bool {
        guard featureFlagsProvider.isEnabled(.configurationProfile),
              response.mimeType == MIMEType.ConfigurationProfile,
              let url = response.url,
              url.isWebPage(includeDataURIs: false)
        else { return false }

        let alertMessage: String
        if let baseDomain = url.baseDomain {
            alertMessage = String(format: .Alerts.ConfigurationProfile.Body, baseDomain)
        } else {
            alertMessage = .Alerts.ConfigurationProfile.BodyDefault
        }

        let alert = UIAlertController(title: .Alerts.ConfigurationProfile.Title,
                                      message: alertMessage,
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: .Alerts.ConfigurationProfile.CancelButton, style: .default))
        alert.addAction(UIAlertAction(title: .Alerts.ConfigurationProfile.ContinueButton,
                                      style: .default,
                                      handler: { _ in
            let safariVC = SFSafariViewController(url: url)
            safariVC.modalPresentationStyle = .fullScreen
            self.present(safariVC, animated: true, completion: nil)
        }))
        present(alert, animated: true)
        return true
    }

    /// Handle a PDF download request by forwarding it to the provided `Tab`.
    func handlePDFDownloadRequest(request: URLRequest,
                                  tab: Tab,
                                  filename: String?) {
        let shouldUpdateUI = tab === tabManager.selectedTab

        if shouldUpdateUI {
            navigationHandler?.showDocumentLoading()
            scrollController.showToolbars(animated: false)
        }

        tab.getSessionCookies { [weak tab, weak self] cookies in
            let credential: URLCredential? = {
                // Avoid passing a stale credential from a previously-authenticated host
                guard let stored = tab?.httpAuthCredential, stored.host == request.url?.host else { return nil }
                return stored.credential
            }()
            let tempPDF = DefaultTemporaryDocument(
                filename: filename,
                request: request,
                mimeType: MIMEType.PDF,
                cookies: cookies,
                credential: credential
            )
            tempPDF.onDownloadProgressUpdate = { progress in
                self?.handleDownloadProgressUpdate(progress: progress, tab: tab)
            }
            tempPDF.onDownloadStarted = {
                self?.handleDownloadStarted(tab: tab, request: request)
            }
            tempPDF.onDownloadError = { error in
                self?.handleDownloadError(tab: tab, request: request, error: error)
            }
            tab?.enqueueDocument(tempPDF)
            if let url = request.url {
                self?.observeValue(
                    forKeyPath: KVOConstants.URL.rawValue,
                    of: tab?.webView,
                    change: [.newKey: url],
                    context: nil
                )
            }
        }
    }

    private func handleDownloadProgressUpdate(progress: Double, tab: Tab?) {
        observeValue(forKeyPath: KVOConstants.estimatedProgress.rawValue,
                     of: tab?.webView,
                     change: [.newKey: progress],
                     context: nil)
    }

    private func handleDownloadStarted(tab: Tab?, request: URLRequest) {
        observeValue(forKeyPath: KVOConstants.loading.rawValue,
                     of: tab?.webView,
                     change: [.newKey: true],
                     context: nil)
        if let url = request.url {
            documentLogger.registerDownloadStart(url: url)
        }
    }

    private func handleDownloadError(tab: Tab?, request: URLRequest, error: (any Error)?) {
        navigationHandler?.removeDocumentLoading()
        logger.log("Failed to download Document: \(error?.localizedDescription ?? "Unknown error")",
                   level: .warning,
                   category: .webview)
        guard let error, let webView = tab?.webView else { return }
        showErrorPage(webView: webView, error: error)
    }

    private func showErrorPage(webView: WKWebView, error: Error) {
        guard let url = webView.url else { return }
        let nsError = error as NSError
        if featureFlagsProvider.isEnabled(.nativeErrorPage),
           let errorPage = nativeErrorPage(for: nsError, url: url) {
            webView.load(PrivilegedRequest(url: errorPage.url) as URLRequest)
        } else {
            ErrorPageHelper(certStore: profile.certStore).loadPage(nsError, forUrl: url, inWebView: webView)
        }
    }

    func handleDownloadFiles(downloadHelper: DownloadHelper) {
        // Clear the pending download web view so that subsequent navigations from the same
        // web view don't invoke another download.
        pendingDownloadWebView = nil

        let downloadAction: @MainActor (HTTPDownload) -> Void = { [weak self] download in
            self?.downloadQueue.enqueue(download)
        }

        // Open our helper and cancel this response from the webview.
        if let downloadViewModel = downloadHelper.downloadViewModel(windowUUID: windowUUID,
                                                                    okAction: downloadAction) {
            presentSheetWith(viewModel: downloadViewModel, from: addressToolbarContainer)
        }
    }

    private func presentSheetWith(viewModel: PhotonActionSheetViewModel, from view: UIView) {
        guard let uuid = view.currentWindowUUID else { return }

        let sheet = PhotonActionSheet(viewModel: viewModel, windowUUID: uuid)
        sheet.modalPresentationStyle = viewModel.modalStyle
        sheet.photonTransitionDelegate = PhotonActionSheetAnimator()

        if let popover = sheet.popoverPresentationController, sheet.modalPresentationStyle == .popover {
            popover.delegate = self
            popover.sourceView = view
            popover.sourceRect = view.bounds
            popover.permittedArrowDirections = viewModel.getPossibleArrowDirections(trait: traitCollection)
        }
        present(sheet, animated: true)
    }

    /// Tells the delegate that an error occurred during navigation.
    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation?,
        withError error: Error
    ) {
        // The navigation won't present; make sure content hidden on a cross-origin popup commit is
        // not left stuck hidden.
        webView.isHidden = false
        logger.log("Error occurred during navigation.",
                   level: .warning,
                   category: .webview)

        TelemetryWrapper.shared.recordEvent(category: .information,
                                            method: .error,
                                            object: .webview,
                                            value: .webviewFail)

        webviewTelemetry.cancel()
        recordGoogleLensSearchCompletedIfNeeded(for: tabManager[webView], succeeded: false)
    }

    /// Invoked when an error occurs while starting to load data for the main frame.
    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation?,
        withError error: Error
    ) {
        // The navigation won't present; make sure content hidden on a cross-origin popup commit is
        // not left stuck hidden.
        webView.isHidden = false
        logger.log("Error occurred during the early navigation process.",
                   level: .warning,
                   category: .webview)

        TelemetryWrapper.shared.recordEvent(category: .information,
                                            method: .error,
                                            object: .webview,
                                            value: .webviewFailProvisional)

        webviewTelemetry.cancel()
        recordGoogleLensSearchCompletedIfNeeded(for: tabManager[webView], succeeded: false)

        // Ignore the "Frame load interrupted" error that is triggered when we cancel a request
        // to open an external application and hand it over to UIApplication.openURL(). The result
        // will be that we switch to the external app, for example the app store, while keeping the
        // original web page in the tab instead of replacing it with an error page.
        let error = error as NSError
        if error.domain == "WebKitErrorDomain" && error.code == 102 {
            return
        }

        guard !checkIfWebContentProcessHasCrashed(webView, error: error as NSError) else { return }

        if error.code == Int(CFNetworkErrors.cfurlErrorCancelled.rawValue) {
            if let tab = tabManager[webView], tab === tabManager.selectedTab {
                let action = ToolbarAction(
                    url: tab.url?.displayURL,
                    isPrivate: tab.isPrivate,
                    canGoBack: tab.canGoBack,
                    canGoForward: tab.canGoForward,
                    windowUUID: windowUUID,
                    actionType: ToolbarActionType.urlDidChange
                )
                store.dispatch(action)
                let middlewareAction = ToolbarMiddlewareAction(
                    scrollOffset: scrollController.contentOffset,
                    windowUUID: windowUUID,
                    actionType: ToolbarMiddlewareActionType.urlDidChange
                )
                store.dispatch(middlewareAction)
            }
            return
        }

        guard let url = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL else { return }

        if featureFlagsProvider.isEnabled(.nativeErrorPage),
           let errorPage = nativeErrorPage(for: error, url: url) {
            webView.load(PrivilegedRequest(url: errorPage.url) as URLRequest)
        } else {
            ErrorPageHelper(certStore: profile.certStore).loadPage(error, forUrl: url, inWebView: webView)
        }
    }

    private func nativeErrorPage(for error: NSError, url: URL) -> NativeErrorPageURL? {
        let classifier = NativeErrorPageClassifier(
            isWaybackEnabled: featureFlagsProvider.isEnabled(.waybackMachine),
            isVPNEnabled: userPreferences.getPreferenceFor(.vpnFeature)
        )

        let type = classifier.type(for: error, host: url.host)

        // Proceed and View certificate need the site's certificate
        var certificateData: Data?
        if let certificateChain = error.userInfo["NSErrorPeerCertificateChainKey"] as? [SecCertificate],
           let certificate = certificateChain.first {
            certificateData = SecCertificateCopyData(certificate) as Data
        }

        return NativeErrorPageURL(
            type: type,
            originalURL: url,
            errorCode: error.code,
            certificateData: certificateData
        )
    }

    func webView(
        _ webView: WKWebView,
        respondTo challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let authenticationMethod = challenge.protectionSpace.authenticationMethod
        let defaultHandling: (URLSession.AuthChallengeDisposition, URLCredential?) = (.performDefaultHandling, nil)

        if authenticationMethod == NSURLAuthenticationMethodServerTrust {
            guard let serverTrust = challenge.protectionSpace.serverTrust else {
                return defaultHandling
            }

            return await handleServerTrust(
                serverTrust: serverTrust,
                challengeHost: challenge.protectionSpace.host,
                challengePort: challenge.protectionSpace.port
            )
        } else if authenticationMethod == NSURLAuthenticationMethodHTTPBasic
                    || authenticationMethod == NSURLAuthenticationMethodHTTPDigest
                    || authenticationMethod == NSURLAuthenticationMethodNTLM {
            guard let tab = tabManager[webView] else {
                return defaultHandling
            }

            // If this is a request to our local web server, use our private credentials.
            if challenge.protectionSpace.host == "localhost",
                challenge.protectionSpace.port == Int(WebServer.sharedInstance.server.port) {
                return (.useCredential, WebServer.sharedInstance.credentials)
            }

            let loginsHelper = tab.getContentScript(name: LoginsHelper.name()) as? LoginsHelper

            do {
                // Show authentication alert forms
                let loginEntry = try await Authenticator.handleAuthRequestAsync(
                    self,
                    challenge: challenge,
                    loginsHelper: loginsHelper,
                )

                tab.httpAuthCredential = (challenge.protectionSpace.host, loginEntry.credentials)
                return (.useCredential, loginEntry.credentials)
            } catch {
                // For example, an error is thrown when the user taps "Cancel" on the authentication prompt
                return (.rejectProtectionSpace, nil)
            }
        } else {
            return defaultHandling
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation?) {
        guard let tab = tabManager[webView] else { return }

        if let url = webView.url, let mediaPolicy = NanokPilotPolicy.shared.mediaSettings(for: url) {
            if mediaPolicy["youtubeTextOnly"] as? Bool == true {
                webView.evaluateJavaScript(NanokPilotPolicy.youtubePlayer, in: nil, in: .page, completionHandler: nil)
            }
            webView.callAsyncJavaScript(
                NanokPilotPolicy.mediaFilter,
                arguments: ["mediaPolicy": mediaPolicy],
                in: nil,
                in: .world(name: "NanokPilotFilter"),
                completionHandler: nil
            )
        }

        if let url = webView.url, let entries = NanokPilotPolicy.shared.textDecisionEntries(for: url) {
            webView.callAsyncJavaScript(
                NanokPilotPolicy.textFilter,
                arguments: [
                    "decisionEntries": entries,
                    "browserRules": NanokPilotPolicy.shared.rulesForPage
                ],
                in: nil,
                in: .world(name: "NanokPilotFilter"),
                completionHandler: nil
            )
        }

        // The main frame JSContext is available, and DOM parsing has begun.
        // Do not execute JS at this point that requires running prior to DOM parsing.
        if let tpHelper = tab.contentBlocker, !tpHelper.isEnabled {
            let js = "window.__firefox__.TrackingProtectionStats.setEnabled(false, \(UserScriptManager.appIdToken))"
            webView.evaluateJavascriptInDefaultContentWorld(js)
        }

        searchTelemetry.trackTabAndTopSiteSAP(tab, webView: webView)
        webviewTelemetry.start()
        let previousURL = tab.url
        tab.url = webView.url
        hideStaleContentOnCrossOriginPopupCommit(for: tab, previousURL: previousURL)
        if let contextHelper = tab.getContentScript(name: ContextMenuHelper.name()) as? ContextMenuHelper {
            contextHelper.reset()
        }
        if let handler = tab.onNextCommit {
            tab.onNextCommit = nil
            handler()
        } else {
            tab.translationConfiguration = nil
        }

        if !tab.adsTelemetryRedirectUrlList.isEmpty,
           !tab.adsProviderName.isEmpty,
           !tab.adsTelemetryUrlList.isEmpty,
           !tab.adsProviderName.isEmpty,
           let startingRedirectHost = tab.startingSearchUrlWithAds?.host,
           let lastRedirectHost = tab.adsTelemetryRedirectUrlList.last?.host,
           lastRedirectHost != startingRedirectHost {
            AdsTelemetryHelper.trackAdsClickedOnPage(providerName: tab.adsProviderName)
            tab.adsTelemetryUrlList.removeAll()
            tab.adsTelemetryRedirectUrlList.removeAll()
            tab.adsProviderName = ""
        }

        // When tab url changes after web content starts loading on the page
        // We notify the content blocker change so that content blocker status
        // can be correctly shown on beside the URL bar
        // TODO: content blocking hasn't really changed, can we improve code clarity here? [FXIOS-10091]
        tab.contentBlocker?.notifyContentBlockingChanged()

        if let scrollController = scrollController as? LegacyTabScrollProvider {
            scrollController.resetZoomState()
        }

        if tabManager.selectedTab === tab {
            updateUIForReaderHomeStateForTab(tab, focusUrlBar: true)
            // Because we are not calling updateInContentHomePanel in updateUIForReaderHomeStateForTab we need to
            // call it here so that we can load the webpage from tapping a link on the homepage
            // TODO: FXIOS-14355 Remove this call in favor of newState update
            updateInContentHomePanel(tab.url, focusUrlBar: true)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
        // Reveal content hidden on a cross-origin popup commit now that the page has presented.
        webView.isHidden = false
        webviewTelemetry.stop()
        recordGoogleLensSearchCompletedIfNeeded(for: tabManager[webView], succeeded: true)

        if let url = webView.url, InternalURL(url) == nil {
            if let title = webView.title,
               tabManager.selectedTab?.webView == webView {
                tabManager.selectedTab?.lastTitle = title
                tabManager.notifyCurrentTabDidFinishLoading()
            }

            tabManager.commitChanges()
        }

        scrollController.configureRefreshControl()
        navigationHandler?.removeDocumentLoading()

        if let tab = tabManager[webView] {
            if tab == tabManager.selectedTab {
                screenshotHelper.takeScreenshot(
                    tab,
                    windowUUID: windowUUID,
                    screenshotBounds: CGRect(
                        x: contentContainer.frame.origin.x,
                        y: -contentContainer.frame.origin.y,
                        width: view.frame.width,
                        height: view.frame.height
                    )
                )
            }
            navigateInTab(tab: tab, to: navigation, webViewStatus: .finishedNavigation)

            // If this tab had previously crashed, wait 5 seconds before resetting
            // the consecutive crash counter. This allows a successful webpage load
            // without a crash to reset the consecutive crash counter in the event
            // that the tab begins crashing again in the future.
            if tab.consecutiveCrashes > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(5)) {
                    if tab.consecutiveCrashes > 0 {
                        tab.consecutiveCrashes = 0
                    }
                }
            }
        }
    }
}

// MARK: - Javascript alert utilities
extension BrowserViewController {
    /// Whether blocking a JS dialog from `webView`'s tab could freeze the visible tab's
    /// rendering. An enqueued alert suspends its tab's JS thread; if that process is shared
    /// with the selected tab, the visible page stops updating while a committed URL is
    /// already shown, which can lead to spoofing. Independent tabs run separately and so
    /// their alerts can still be queued safely.
    func alertCouldFreezeSelectedTab(_ webView: WKWebView) -> Bool {
        guard let requestingTab = tabManager[webView],
              let selectedTab = tabManager.selectedTab,
              requestingTab !== selectedTab
        else { return false }

        return sharesPopupProcessGroup(requestingTab, selectedTab)
            || sharesPopupProcessGroup(selectedTab, requestingTab)
    }

    private func sharesPopupProcessGroup(_ ancestor: Tab, _ descendant: Tab) -> Bool {
        var current: Tab? = descendant
        while let tab = current, tab.requiredPopupConfiguration != nil, let parent = tab.parent {
            if parent === ancestor { return true }
            current = parent
        }
        return false
    }
}

// MARK: - Private
private extension BrowserViewController {
    /// Makes sure a popup never shows one page while the address bar says a different site.
    /// When a `window.open` popup switches to another site, we hide its content and show it again only
    /// after the new page has actually loaded (see `didFinish`, `didFail`, `didFailProvisionalNavigation`).
    /// Limited to `window.open` popups via `requiredPopupConfiguration` (which is only set for those, not
    /// for "open in new tab"), so normal browsing and user-opened tabs are unaffected.
    func hideStaleContentOnCrossOriginPopupCommit(for tab: Tab, previousURL: URL?) {
        guard tab.requiredPopupConfiguration != nil, let committedURL = tab.url, let previousURL,
              committedURL.origin != previousURL.origin else { return }
        tab.webView?.isHidden = true
    }

    // Handle Universal link for Firefox wallpaper setting
    func isFirefoxUniversalWallpaperSetting(_ url: URL) -> Bool {
        guard let scheme = url.scheme,
              [URL.mozPublicScheme, URL.mozInternalScheme].contains(scheme)
        else { return false }

        let deeplinkUrl = "\(scheme)://deep-link?url=/settings/wallpaper"
        if url.absoluteString == deeplinkUrl { return true }

        return false
    }

    // Handle MarketPlaceKitNavigation
    private func shouldAllowMarketplaceKitNavigation(navigationType: WKNavigationType,
                                                     isMainFrame: Bool,
                                                     url: URL? = nil) -> Bool {
        guard isMainFrame else { return false }
        // .linkActivated = real tap; .other = JS-initiated / redirect (altstore.io uses this).
        return navigationType == .linkActivated || navigationType == .other
    }

    // Recognize a iTunes Store URL. These all trigger the native apps. Note that appstore.com and phobos.apple.com
    // used to be in this list. I have removed them because they now redirect to itunes.apple.com. If we special case
    // them then iOS will actually first open Safari, which then redirects to the app store. This works but it will
    // leave a 'Back to Safari' button in the status bar, which we do not want.
    func isStoreURL(_ url: URL) -> Bool {
      let isAppStoreScheme = ["itms-apps", "itms-appss"].contains(url.scheme)
      if isAppStoreScheme {
        return true
      }

      let isHttpScheme = ["http", "https"].contains(url.scheme)
      let isAppStoreHost = ["itunes.apple.com", "apps.apple.com", "appsto.re"].contains(url.host)
      return isHttpScheme && isAppStoreHost
    }

    // Use for sms and mailto, which do not show a confirmation before opening.
    func showExternalAlert(withText text: String,
                           completion: @escaping @MainActor (UIAlertAction) -> Void) {
        let alert = UIAlertController(title: nil,
                                      message: text,
                                      preferredStyle: .alert)

        let okOption = UIAlertAction(
            title: .ExternalOpenMessage,
            style: .default,
            handler: completion
        )

        let cancelOption = UIAlertAction(
            title: .CancelString,
            style: .cancel
        )

        alert.addAction(okOption)
        alert.addAction(cancelOption)

        present(alert, animated: true, completion: nil)
    }

    func showAppStoreAlert(completion: @escaping (Bool) -> Void) {
        let alert = UIAlertController(title: nil,
                                      message: .ExternalLinkAppStoreConfirmationTitle,
                                      preferredStyle: .alert)

        let okOption = UIAlertAction(
            title: .AppStoreString,
            style: .default,
            handler: { _ in completion(true) }
        )

        let cancelOption = UIAlertAction(
            title: .NotNowString,
            style: .cancel,
            handler: { _ in completion(false) }
        )

        alert.addAction(okOption)
        alert.addAction(cancelOption)

        present(alert, animated: true, completion: nil)
    }

    func shouldRequestBeOpenedAsPopup(_ request: URLRequest) -> Bool {
        // Treat `window.open("")` the same as `window.open("about:blank")`.
        if request.url?.absoluteString.isEmpty ?? false {
            return true
        }

        /// List of schemes that are allowed to be opened in new tabs.
        let schemesAllowedToBeOpenedAsPopups = ["http", "https", "javascript", "data", "about"]

        if let scheme = request.url?.scheme?.lowercased(), schemesAllowedToBeOpenedAsPopups.contains(scheme) {
            return true
        }

        return false
    }

    func shouldDisplayJSAlertForWebView(_ webView: WKWebView) -> Bool {
        guard let tab = tabManager.selectedTab else { return false }
        // Only display a JS Alert if we are selected and there isn't anything being shown
        return (tab.webView === webView && self.presentedViewController == nil)
    }

    func jsAlertExceedsSpamLimits(_ webView: WKWebView) -> Bool {
        guard let tab = tabManager.selectedTab, tab.webView === webView else { return false }
        let canShow = tab.popupThrottler.canShowAlert(type: .alert)
        if canShow { tab.popupThrottler.willShowAlert(type: .alert) }
        return !canShow
    }

     func checkIfWebContentProcessHasCrashed(_ webView: WKWebView, error: NSError) -> Bool {
        if error.code == WKError.webContentProcessTerminated.rawValue && error.domain == "WebKitErrorDomain" {
            logger.log("WebContent process has crashed. Trying to reload to restart it.",
                       level: .warning,
                       category: .webview)
            webView.reload()
            return true
        }

        return false
    }

    /// Handles a certificate challenge. Checks if the certificate has previously been accepted by the user. If not,
    /// perform the default handling.
    /// Note: This path can be tested with incorrect certificates on badssl.com.
    func handleServerTrust(
        serverTrust: sending SecTrust,
        challengeHost: String,
        challengePort: Int,
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let origin = "\(challengeHost):\(challengePort)"

        /// FXIOS-8697: Do not call `SecTrustCopyCertificateChain` on the main thread, as it may perform network operations
        /// to evaluate the trust (via SecTrustEvaluateIfNecessary), which can block the current thread.
        let backgroundTask: Task<(URLSession.AuthChallengeDisposition, URLCredential?), Never>
        = Task.detached(priority: .userInitiated) {
            guard let certChain = SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate],
                  let firstCert = certChain.first,
                  self.profile.certStore.containsCertificate(firstCert, forOrigin: origin) else {
                return (.performDefaultHandling, nil)
            }

            // Note: Temporary credentials are added when a user has tapped the "visit anyway" button on one of our error
            // pages (i.e. "This Connection is Untrusted"). The CertStore credentials are not persisted between runs.
            let credential = URLCredential(trust: serverTrust)
            return (.useCredential, credential)
        }

        return await backgroundTask.value
    }
}

extension WKNavigationAction {
    /// Allow local requests only if the request is privileged.
    var isInternalUnprivileged: Bool {
        guard let url = request.url else { return true }

        if let url = InternalURL(url) {
            return !url.isAuthorized
        } else {
            return false
        }
    }

    var canOpenExternalApp: Bool {
        guard let urlShortDomain = request.url?.shortDomain else { return false }

        if let url = URL(string: "\(urlShortDomain)://"), UIApplication.shared.canOpenURL(url) {
            return true
        }

        return false
    }
}

extension BrowserViewController {
    private func handleNanokNavigation(
        _ webView: WKWebView, url: URL, action navigationAction: WKNavigationAction, tab: Tab,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) -> Bool {
        if url.absoluteString == "about:nanok-home" {
            decisionHandler(.cancel)
            openBlankNewTab(focusLocationField: true, isPrivate: tab.isPrivate)
            return true
        }

        if url.scheme == "nanok-frame-review" {
            decisionHandler(.cancel)
            guard let source = navigationAction.sourceFrame.request.url,
                  let address = URLComponents(url: url, resolvingAgainstBaseURL: false)?.fragment,
                  let blocked = URL(string: address),
                  let reason = NanokPilotPolicy.shared.blockReason(for: blocked, allowTextOnly: false) else { return true }
            showNanokBlockPage(in: webView, url: blocked, reason: reason, returnURL: source)
            return true
        }

        if url.scheme == "nanok-review" {
            decisionHandler(.cancel)
            guard let source = navigationAction.sourceFrame.request.url,
                  let details = NanokPilotPolicy.reviewDetails(from: url) else { return true }
            showNanokBlockPage(
                in: webView, url: source, reason: details.reason, excerpt: details.excerpt, itemURL: details.itemURL
            )
            return true
        }

        let isChildFrame = navigationAction.targetFrame?.isMainFrame == false
        if let reason = NanokPilotPolicy.shared.blockReason(for: url, allowTextOnly: !isChildFrame) {
            decisionHandler(.cancel)
            if navigationAction.targetFrame?.isMainFrame == false {
                showNanokFrameNotice(
                    in: webView, blockedURL: url, previousURL: navigationAction.targetFrame?.request.url, reason: reason
                )
                return true
            }
            showNanokBlockPage(in: webView, url: url, reason: reason)
            return true
        }
        return false
    }

    private func showNanokFrameNotice(in webView: WKWebView, blockedURL: URL, previousURL: URL?, reason: String) {
        let previousAddress = previousURL.flatMap { ["http", "https"].contains($0.scheme ?? "") ? $0 : nil }

        webView.callAsyncJavaScript(
            NanokPilotPolicy.frameNotice,
            arguments: [
                "blockedURL": blockedURL.absoluteString,
                "previousURL": previousAddress?.absoluteString ?? "",
                "reason": reason
            ],
            in: nil,
            in: .world(name: "NanokPilotFilter"),
            completionHandler: nil
        )
    }

    private func showNanokBlockPage(
        in webView: WKWebView, url: URL, reason: String, excerpt: String? = nil,
        returnURL: URL? = nil, itemURL: URL? = nil
    ) {
        let returnURL = returnURL ?? (excerpt == nil ? webView.backForwardList.currentItem?.url : url)
        let html = NanokPilotPolicy.shared.blockPage(
            for: url, reason: reason, excerpt: excerpt, returnURL: returnURL, itemURL: itemURL
        )
        Task { @MainActor [weak webView] in
            webView?.loadHTMLString(html, baseURL: URL(string: "about:blank"))
        }
    }

    func showNanokPilotStatus() {
        guard Bundle.main.bundleIdentifier == "net.kfilter.nanok.browser" else { return }
        NanokPilotPolicy.shared.showInitialStatus(in: self)
    }
}

@MainActor
private final class NanokPilotPolicy {
    static let shared = NanokPilotPolicy()
    private static let origin = "https://mdm-console.kfilter.net"
    private static let cacheKey = "nanok.pilot.policy"

    private struct Decision: Decodable {
        let key: String
        let status: String
    }

    private struct Policy: Decodable {
        let domains: Set<String>
        let decisions: [Decision]
        let paths: [String: Set<String>]
        let textOnlyDomains: [String]
        let blockAds: Bool
        let youtubeTextOnly: Bool
        let youtubeVideos: [String]

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            domains = try container.decode(Set<String>.self, forKey: .domains)
            decisions = try container.decode([Decision].self, forKey: .decisions)
            textOnlyDomains = try container.decodeIfPresent([String].self, forKey: .textOnlyDomains) ?? []
            blockAds = try container.decodeIfPresent(Bool.self, forKey: .blockAds) ?? false
            youtubeTextOnly = try container.decodeIfPresent(Bool.self, forKey: .youtubeTextOnly) ?? false
            youtubeVideos = try container.decodeIfPresent([String].self, forKey: .youtubeVideos) ?? []
            var entries = try container.nestedUnkeyedContainer(forKey: .paths)
            var buckets: [String: Set<String>] = [:]
            while !entries.isAtEnd {
                var entry = try entries.nestedUnkeyedContainer()
                let key = try entry.decode(String.self)
                buckets[key] = try entry.decode(Set<String>.self)
            }
            paths = buckets
        }

        private enum Keys: String, CodingKey {
            case domains, decisions, paths, textOnlyDomains, blockAds, youtubeTextOnly, youtubeVideos
        }
    }

    private struct BrowserRules: Decodable {
        let schema: Int
        let revision: Int
        let blockedDomains: [String: String]
        let blockedPhrases: [String]
        let editorialSections: [String: String]
        let editorialOverrides: [EditorialOverride]

        struct EditorialOverride: Decodable {
            let category: String
            let titleAny: [String]
            let contextAny: [String]
        }

        var isValid: Bool {
            guard schema == 1, revision > 0, !blockedDomains.isEmpty,
                  blockedDomains.count <= 5000, blockedPhrases.count <= 500,
                  editorialSections.count <= 100, editorialOverrides.count <= 200 else { return false }
            return blockedDomains.allSatisfy { !$0.key.isEmpty && $0.key.count <= 253 && !$0.value.isEmpty }
                && blockedPhrases.allSatisfy { !$0.isEmpty && $0.count <= 100 }
                && editorialSections.values.allSatisfy { $0.hasPrefix("/") && $0.count <= 90 }
                && editorialOverrides.allSatisfy {
                    ["רכילות", "בידור"].contains($0.category) && !$0.titleAny.isEmpty
                        && ($0.titleAny + $0.contextAny).allSatisfy { !$0.isEmpty && $0.count <= 100 }
                }
        }
    }

    private static let browserRulesKey = "nanok.browser.rules.v1"
    private var browserRules: BrowserRules?

    var rulesForPage: [String: Any] {
        [
            "blockedPhrases": browserRules?.blockedPhrases ?? Self.defaultPhrases,
            "editorialSections": browserRules?.editorialSections ?? ["ynet.co.il": "/fashion"],
            "editorialOverrides": browserRules?.editorialOverrides.map {
                ["category": $0.category, "titleAny": $0.titleAny, "contextAny": $0.contextAny]
            } ?? []
        ]
    }

    private var policy: Policy?
    private var mediaNetworkRules: WKContentRuleList?
    private let installedMediaRules = NSMapTable<WKUserContentController, WKContentRuleList>.weakToStrongObjects()
    private var compiledMediaSource: String?

    func mediaSettings(for url: URL) -> [String: Any]? {
        guard let policy, let page = Self.canonical(url), page.origin != Self.origin else { return nil }
        let youtube = ["youtube.com", "youtube-nocookie.com"].contains {
            page.host == $0 || page.host.hasSuffix("." + $0)
        }
        let textOnly = policy.textOnlyDomains.contains { rule in
            guard rule.hasPrefix("*.") else { return page.host == rule }
            let domain = String(rule.dropFirst(2))
            return page.host == domain || page.host.hasSuffix("." + domain)
        }
        let youtubeTextOnly = youtube && policy.youtubeTextOnly
        guard textOnly || youtubeTextOnly || policy.blockAds else { return nil }
        return [
            "textOnly": textOnly,
            "youtubeTextOnly": youtubeTextOnly,
            "youtubeVideos": policy.youtubeVideos,
            "blockAds": policy.blockAds
        ]
    }

    func updateNetworkRules(for webView: WKWebView) {
        let controller = webView.configuration.userContentController
        if let previous = installedMediaRules.object(forKey: controller) {
            controller.remove(previous)
        }
        installedMediaRules.removeObject(forKey: controller)
        if let mediaNetworkRules {
            controller.add(mediaNetworkRules)
            installedMediaRules.setObject(mediaNetworkRules, forKey: controller)
        }
    }

    private func updateMediaNetworkRules(_ policy: Policy) async {
        var rules: [[String: Any]] = []
        if policy.blockAds {
            let hosts = ["googleads.g.doubleclick.net", "pagead2.googlesyndication.com", "www.googletagservices.com"]
            for host in hosts {
                let pattern = "^https?://" + host.replacingOccurrences(of: ".", with: "[.]") + "/"
                rules.append([
                    "trigger": [
                        "url-filter": pattern,
                        "resource-type": ["script", "image", "fetch", "ping"]
                    ],
                    "action": ["type": "block"]
                ])
                rules.append([
                    "trigger": [
                        "url-filter": pattern,
                        "resource-type": ["document"],
                        "load-context": ["child-frame"]
                    ],
                    "action": ["type": "block"]
                ])
            }
        }
        let wildcards = policy.textOnlyDomains.filter {
            $0.hasPrefix("*.") && $0.dropFirst(2).range(of: "^[a-z0-9.-]+$", options: .regularExpression) != nil
        }
        if !wildcards.isEmpty {
            let trigger: [String: Any] = ["url-filter": ".*", "if-domain": wildcards]
            var mediaTrigger = trigger
            mediaTrigger["resource-type"] = ["image", "media"]
            rules.append(["trigger": mediaTrigger, "action": ["type": "block"]])
            var frameTrigger = trigger
            frameTrigger["resource-type"] = ["document"]
            frameTrigger["load-context"] = ["child-frame"]
            rules.append(["trigger": frameTrigger, "action": ["type": "block"]])
        }
        guard !rules.isEmpty else {
            compiledMediaSource = nil
            mediaNetworkRules = nil
            return
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys]),
              let source = String(data: data, encoding: .utf8), source != compiledMediaSource else { return }
        if let list = try? await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "net.kfilter.nanok.media", encodedContentRuleList: source
        ) {
            mediaNetworkRules = list
            compiledMediaSource = source
        }
    }
    private var lastSync = UserDefaults.standard.object(forKey: "nanok.pilot.lastSync") as? Date
    private var initialStatusShown = false
    private var refreshTask: Task<Void, Never>?

    var hasPolicy: Bool { policy != nil }

    func showInitialStatus(in controller: BrowserViewController) {
        guard !initialStatusShown, controller.presentedViewController == nil else { return }
        initialStatusShown = true
        Task { [weak controller] in
            await refresh()
            guard let controller, controller.viewIfLoaded?.window != nil else {
                initialStatusShown = false
                return
            }
            let label = hasPolicy ? "סינון Nanok פעיל" : "ממתינים למדיניות הסינון של Nanok"
            let model = ButtonToastViewModel(labelText: label, buttonText: "פרטים")
            let toast = ButtonToast(viewModel: model, theme: controller.currentTheme()) { [weak controller] tapped in
                guard tapped, let controller else { return }
                self.showStatus(in: controller)
            }
            controller.show(toast: toast)
        }
    }

    private func showStatus(in controller: UIViewController) {
        Task { [weak controller] in
            await refresh()
            guard let controller, controller.viewIfLoaded?.window != nil else {
                initialStatusShown = false
                return
            }
            guard controller.presentedViewController == nil else {
                initialStatusShown = false
                return
            }
            let message: String
            if let policy, let lastSync {
                let time = DateFormatter.localizedString(from: lastSync, dateStyle: .short, timeStyle: .short)
                message = "מדיניות פעילה מ־mdm-console.kfilter.net\nעדכון אחרון: \(time)"
                    + "\n\(policy.domains.count) כללי דומיין · \(policy.paths.count) קבוצות נתיבים"
                    + "\n\(policy.decisions.count) החלטות פתיחה וחסימה"
                    + "\nגרסת כללים: \(browserRules?.revision ?? 0)"
            } else {
                message = "ממתינים למדיניות מ־mdm-console.kfilter.net. הגלישה תתאפשר לאחר קבלת המדיניות."
            }
            let alert = UIAlertController(title: "סינון Nanok", message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "סגור", style: .cancel))
            alert.addAction(UIAlertAction(title: "רענן מהשרת", style: .default) { [weak controller] _ in
                guard let controller else { return }
                self.showStatus(in: controller)
            })
            controller.present(alert, animated: true)
        }
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.browserRulesKey),
           let rules = try? JSONDecoder().decode(BrowserRules.self, from: data), rules.isValid {
            browserRules = rules
        }
        if let data = UserDefaults.standard.data(forKey: Self.cacheKey) {
            policy = try? JSONDecoder().decode(Policy.self, from: data)
        }
        Task { [weak self] in
            if let self, let policy = self.policy { await self.updateMediaNetworkRules(policy) }
            while let self {
                await self.refresh()
                try? await Task.sleep(nanoseconds: 300_000_000_000)
            }
        }
    }

    private func refresh() async {
        if let refreshTask {
            await refreshTask.value
            return
        }
        let task = Task {
            async let filterPolicy: Void = fetchPolicy()
            async let rulePackage: Void = fetchBrowserRules()
            _ = await (filterPolicy, rulePackage)
        }
        refreshTask = task
        await task.value
        refreshTask = nil
    }

    private func fetchPolicy() async {
        guard let url = URL(string: Self.origin + "/api/protected-chrome/universal") else { return }
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        do {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
            request.setValue("NanokBrowser/2", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200, response.url == url else { return }
            let policy = try JSONDecoder().decode(Policy.self, from: data)
            await updateMediaNetworkRules(policy)
            self.policy = policy
            lastSync = Date()
            UserDefaults.standard.set(lastSync, forKey: "nanok.pilot.lastSync")
            UserDefaults.standard.set(data, forKey: Self.cacheKey)
        } catch {
            return
        }
    }

    private func fetchBrowserRules() async {
        guard let url = URL(string: Self.origin + "/nanok/browser-rules.json") else { return }
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        guard let (data, response) = try? await session.data(for: request),
              response.url == url, (response as? HTTPURLResponse)?.statusCode == 200,
              data.count <= 262_144,
              let rules = try? JSONDecoder().decode(BrowserRules.self, from: data),
              rules.isValid, rules.revision >= (browserRules?.revision ?? 0) else { return }
        browserRules = rules
        UserDefaults.standard.set(data, forKey: Self.browserRulesKey)
    }

    private enum PageMode {
        case approved, internalFilter, unknown, blocked(String)
    }

    func blockReason(for url: URL, allowTextOnly: Bool = true) -> String? {
        if case let .blocked(reason) = pageMode(for: url, allowTextOnly: allowTextOnly) { return reason }
        return nil
    }

    func textDecisionEntries(for url: URL) -> [[String]]? {
        switch pageMode(for: url) {
        case .unknown, .internalFilter:
            return policy?.decisions.filter { !$0.key.hasPrefix("image:") }.map { [$0.key, $0.status] } ?? []
        case .approved, .blocked:
            return nil
        }
    }

    private func pageMode(for url: URL, allowTextOnly: Bool = true) -> PageMode {
        guard let page = Self.canonical(url), page.origin != Self.origin else { return .approved }
        guard policy != nil else { return .blocked("ממתינים למדיניות הסינון של Nanok") }
        let parts = page.host.split(separator: ".")
        let suffixes = (0..<max(1, parts.count - 1)).map { parts.dropFirst($0).joined(separator: ".") }

        if let policy {
            let key = Self.hash(page.origin + page.path)
            if let decision = policy.decisions.first(where: { $0.key == key }) {
                if decision.status == "approved" { return .approved }
                if decision.status == "internal" { return .internalFilter }
                if decision.status == "blocked" || decision.status == "denied" { return .blocked("נחסם במדיניות Nanok") }
            }

            for (index, suffix) in suffixes.enumerated() {
                let host = page.scheme + "://" + suffix
                if page.port.isEmpty,
                   policy.domains.contains(Self.hash("domain:" + host)) ||
                    (index > 0 && policy.domains.contains(Self.hash("wildcard:" + host))) {
                    return .internalFilter
                }
                let entries = policy.paths[Self.hash("path:" + host + page.port)] ?? []
                for entry in entries {
                    guard let length = Int(entry.prefix(while: { $0 != ":" })),
                          length > 0, length <= page.path.utf16.count else { continue }
                    let prefix = String(decoding: page.path.utf16.prefix(length), as: UTF16.self)
                    if entry == String(length) + ":" + Self.hash(prefix) { return .internalFilter }
                }
            }
        }

        if let media = mediaSettings(for: url) {
            let youtubeTextOnly = media["youtubeTextOnly"] as? Bool == true
            let textOnly = media["textOnly"] as? Bool == true
            if allowTextOnly && (youtubeTextOnly || textOnly) { return .internalFilter }
            if !allowTextOnly && youtubeTextOnly { return .blocked("מדיה הוסתרה לפי מדיניות Nanok") }
        }

        for suffix in suffixes {
            if let category = (browserRules?.blockedDomains ?? Self.categories)[suffix] { return .blocked(category) }
        }
        return .unknown
    }

    struct ReviewDetails {
        let reason: String
        let excerpt: String?
        let itemURL: URL?
    }

    static func reviewDetails(from url: URL) -> ReviewDetails? {
        guard url.host == "section",
              let fragment = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedFragment
        else { return nil }
        var payload = URLComponents()
        payload.percentEncodedQuery = fragment.replacingOccurrences(of: "+", with: "%20")
        let excerpt = payload.queryItems?.first(where: { $0.name == "excerpt" })?.value
        let category = payload.queryItems?.first(where: { $0.name == "category" })?.value
        let reason: String = category == "רכילות" || category == "בידור"
            ? category ?? "קטע טקסט סומן לסינון" : "קטע טקסט סומן לסינון"
        let itemAddress = payload.queryItems?.first(where: { $0.name == "source" })?.value
        let itemURL = itemAddress.flatMap { URL(string: $0) }
        if let excerpt, !excerpt.isEmpty, excerpt.utf16.count <= 400 {
            return ReviewDetails(reason: reason, excerpt: excerpt, itemURL: itemURL)
        }
        guard ["רכילות", "בידור"].contains(reason) else { return nil }
        return ReviewDetails(reason: reason, excerpt: nil, itemURL: nil)
    }

    func blockPage(
        for url: URL, reason: String, excerpt: String?, returnURL: URL? = nil, itemURL: URL? = nil
    ) -> String {
        let destination = returnURL.flatMap { Self.canonical($0) == nil ? nil : $0.absoluteString }
            ?? "about:nanok-home"
        let title = !hasPolicy ? "ממתינים למדיניות הסינון" : (excerpt == nil ? "העמוד חסום" : "הקטע הוסתר")
        let action: String
        if hasPolicy, let form = Self.requestForm(for: url, reason: reason, excerpt: excerpt, itemURL: itemURL) {
            action = "<a class=button href=\"\(Self.escapeHTML(form.absoluteString))\">בקש בדיקה</a>"
        } else {
            action = "<p>כשהמדיניות תתקבל, אפשר לנסות שוב באמצעות שורת הכתובת.</p>"
        }
        return """
        <!doctype html>
        <html lang="he" dir="rtl"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(title) | Nanok</title>
        <style>
          :root { color-scheme: light dark; font-family: system-ui, sans-serif; }
          body { margin: 0; padding: 3rem 1.5rem; background: Canvas; color: CanvasText; }
          main { max-width: 32rem; margin: 0 auto; }
          h1 { font-size: 2rem; margin-block: .5rem 1rem; }
          p { line-height: 1.65; overflow-wrap: anywhere; }
          .button { display: inline-block; border-radius: .65rem; padding: .8rem 1.1rem;
                    background: #174b9b; color: white; font-weight: 700; text-decoration: none; }
        </style></head><body><main>
        <p>סינון Nanok</p><h1>\(title)</h1>
        <p><bdi>\(Self.escapeHTML(url.host ?? ""))</bdi> · \(Self.escapeHTML(reason))</p>
        \(action)
        <p><a href="\(Self.escapeHTML(destination))">חזרה לגלישה</a></p>
        </main></body></html>
        """
    }

    private static func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func requestForm(
        for url: URL, reason: String, excerpt: String? = nil, itemURL: URL? = nil
    ) -> URL? {
        guard let page = canonical(url), var form = URLComponents(string: origin + "/filter-request") else {
            return nil
        }
        var payload = URLComponents()
        payload.queryItems = [
            URLQueryItem(name: "url", value: page.origin + page.path),
            URLQueryItem(name: "reason", value: reason)
        ]
        if let excerpt { payload.queryItems?.append(URLQueryItem(name: "excerpt", value: excerpt)) }
        if let itemURL, let item = canonical(itemURL), item.origin + item.path != page.origin + page.path {
            payload.queryItems?.append(URLQueryItem(name: "source", value: item.origin + item.path))
        }
        form.percentEncodedFragment = payload.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return form.url
    }

    private struct CanonicalPage {
        let origin: String
        let scheme: String
        let host: String
        let port: String
        let path: String
    }

    private static func canonical(_ url: URL) -> CanonicalPage? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = components.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let defaultPort = scheme == "https" ? 443 : 80
        let port = components.port.flatMap { $0 == defaultPort ? nil : ":\($0)" } ?? ""
        let path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        return CanonicalPage(
            origin: scheme + "://" + host + port,
            scheme: scheme,
            host: host,
            port: port,
            path: path
        )
    }

    private static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static let youtubePlayer = #"""
    (() => {
      if (self !== top) return;
      let previous;
      function publish() {
        let id = "";
        try {
          const current = document.getElementById("movie_player")?.getVideoData?.()?.video_id;
          if (/^[A-Za-z0-9_-]{11}$/.test(current ?? "")) id = current;
        } catch { /* Wait for YouTube to initialize its player. */ }
        const root = document.documentElement;
        if (!root || (previous === id && root.hasAttribute("data-nanok-playing-id"))) return;
        previous = id;
        root.setAttribute("data-nanok-playing-id", id);
      }
      document.addEventListener("yt-navigate-start", () => {
        document.documentElement?.removeAttribute("data-nanok-playing-id");
      });
      document.addEventListener("yt-navigate-finish", publish);
      for (const event of ["play", "playing", "loadstart", "loadedmetadata", "emptied", "seeking", "timeupdate"]) {
        document.addEventListener(event, publish, true);
      }
      setInterval(publish, 250);
    })();
    """#

    static let mediaFilter = #"""
    (() => {
      const key = "nanokMediaCleanup";
      globalThis[key]?.();
      const root = document.documentElement;
      if (!root) return;
      const youtube = mediaPolicy.youtubeTextOnly;
      const textOnly = mediaPolicy.textOnly || youtube;
      const allowed = new Set(mediaPolicy.youtubeVideos);
      const sheet = new CSSStyleSheet();
      sheet.replaceSync(`
        html[data-nanok-text-only] :is(img,svg,picture,video,audio,iframe,embed,object,canvas) {
          display: none !important;
        }
        html[data-nanok-text-only] :is(body,body *) { background-image: none !important; }
        html[data-nanok-text-only] :is(body,body *)::before,
        html[data-nanok-text-only] :is(body,body *)::after { background-image: none !important; }
        html[data-nanok-approved-video] #movie_player:not(.ad-showing) video { display: block !important; }
        html[data-nanok-hide-ads] :is(ins.adsbygoogle, iframe[id^="google_ads_iframe"],
          iframe[src^="https://googleads.g.doubleclick.net/"],
          iframe[src^="https://tpc.googlesyndication.com/"], div[id^="div-gpt-ad"],
          ytd-ad-slot-renderer,ytd-promoted-sparkles-web-renderer,ytd-display-ad-renderer,
          .ytp-ad-overlay-container) { display: none !important; }
      `);
      document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
      root.toggleAttribute("data-nanok-text-only", textOnly);
      root.toggleAttribute("data-nanok-hide-ads", mediaPolicy.blockAds);
      let banner;
      let canPlay = false;
      const muted = new WeakSet();
      function enforce(media) {
        if (!textOnly || (canPlay && media.matches("#movie_player video"))) {
          if (muted.delete(media)) media.muted = false;
          return;
        }
        if (!media.muted) {
          muted.add(media);
          media.muted = true;
        }
        if (!media.paused) media.pause();
      }
      function update() {
        const watchId = self === top && location.pathname === "/watch"
          ? new URLSearchParams(location.search).get("v") : null;
        const player = document.getElementById("movie_player");
        canPlay = youtube && !!watchId && allowed.has(watchId) &&
          watchId === root.getAttribute("data-nanok-playing-id") && !!player &&
          !player.classList.contains("ad-showing");
        root.toggleAttribute("data-nanok-approved-video", canPlay);
        if (textOnly) for (const media of document.querySelectorAll("video,audio")) enforce(media);
        if (textOnly && self === top && document.body) {
          if (!banner) {
            banner = document.createElement("div");
            banner.dir = "rtl";
            banner.setAttribute("role", "status");
            banner.style.cssText = "position:fixed;inset:auto 12px 12px auto;z-index:2147483647;"
              + "max-width:80vw;padding:8px 12px;border-radius:8px;background:#174b9b;color:white;"
              + "font:14px system-ui;pointer-events:none";
            document.body.append(banner);
          }
          const message = canPlay ? "YouTube · הסרטון אושר לצפייה" : "Nanok · גלישה טקסטואלית";
          if (banner.textContent !== message) banner.textContent = message;
        }
      }
      function onMedia(event) {
        if (event.target instanceof HTMLMediaElement) {
          update();
          enforce(event.target);
        }
      }
      const events = ["play", "playing", "loadstart", "loadedmetadata", "emptied", "volumechange"];
      for (const event of events) document.addEventListener(event, onMedia, true);
      const observer = new MutationObserver(update);
      observer.observe(root, {attributes: true, attributeFilter: ["data-nanok-playing-id"]});
      const timer = textOnly ? setInterval(update, 250) : undefined;
      update();
      globalThis[key] = () => {
        observer.disconnect();
        clearInterval(timer);
        for (const event of events) document.removeEventListener(event, onMedia, true);
        for (const media of document.querySelectorAll("video,audio")) {
          if (muted.delete(media)) media.muted = false;
        }
        root.removeAttribute("data-nanok-text-only");
        root.removeAttribute("data-nanok-approved-video");
        root.removeAttribute("data-nanok-hide-ads");
        document.adoptedStyleSheets = document.adoptedStyleSheets.filter(item => item !== sheet);
        banner?.remove();
      };
    })();
    """#

    static let frameNotice = #"""
    const matches = Array.from(document.querySelectorAll("iframe[src]"))
      .filter(frame => frame.src === blockedURL || frame.src === previousURL);
    for (const frame of matches) {
      const notice = document.createElement("div");
      notice.dir = "rtl";
      notice.style.cssText = "margin:8px;padding:10px;border:1px solid #174b9b;border-radius:8px;"
        + "background:white;color:#142544;font:16px system-ui;";
      const button = document.createElement("button");
      button.type = "button";
      button.textContent = "תוכן חסום · פרטים ובקשת בדיקה";
      button.title = reason;
      button.style.cssText = "padding:8px 12px;border:0;border-radius:6px;background:#174b9b;color:white;";
      button.addEventListener("click", event => {
        if (!event.isTrusted) return;
        const details = new URL("nanok-frame-review://section");
        details.hash = blockedURL;
        location.assign(details.href);
      });
      notice.append(button);
      const slot = frame.closest("#maavaron-container");
      frame.replaceWith(notice);
      if (slot && /(^|\.)n12\.co\.il$/.test(location.hostname)) {
        slot.style.setProperty("height", "auto", "important");
        slot.style.setProperty("min-height", "0", "important");
        slot.style.setProperty("aspect-ratio", "auto", "important");
      }
    }
    """#

    static let textFilter = #"""
    // Shared by page-level and item-level filtering. Never includes the site's URL.
    globalThis.nanokEditorialCategory ??= (() => {
      const clean = (value, max) => String(value ?? "").normalize("NFKC").replace(/\p{Cf}/gu, "")
        .replace(/\s+/gu, " ").trim().slice(0, max);
      const word = alternatives => new RegExp(
        "(?:^|[^\\p{L}\\p{N}])(?:" + alternatives + ")(?=$|[^\\p{L}\\p{N}])", "iu"
      );
      const section = {
        gossip: /^(?:סלבס|רכילות[+]?|ריחול|עולם הזוהר|celebs?|celebrity gossip)$/iu,
        entertainment: /^(?:בידור|חדשות בידור|ריאליטי|טלויזיה|טלוויזיה|entertainment|reality tv)$/iu,
        culture: /^(?:תרבות|מוזיקה|מוסיקה|קולנוע|culture|music)$/iu
      };
      const civic = word("[והבלכמ]{0,2}(?:כנסת|קואליציה|ועדת הכנסת|משרד הבריאות|משטרת ישראל|פסק דין|הסכם מדיני|חקיקה|מתכון|מצרכים|מחקר|אבטחת מידע|תחבורה ציבורית)");
      const performer = word("[והבלכמ]{0,2}(?:זמר(?:ת|ים|ות)?|להקה|כוכב(?:ת|ים|ות)? ה?(?:פופ|קולנוע|ריאליטי)|סלבריטא(?:י|ית|ים|יות)|ידוענ(?:ים|יות)?)|pop star|singer|celebrity");
      const work = word("[והבלכמ]{0,2}(?:להיט(?:ים)?|אלבום|סינגל|פסקול|בילבורד|מצעד השמעות|קליפ)|album|soundtrack|single release");
      const celebrityAppearance = word("[והבלכמ]{0,2}(?:מראה|לוק|לבוש|סטייל|הופעה|מלתחה|גוף|רזון|משקל|רז(?:ה|ים|ות))|red carpet|outfit|look|weight");
      const revealing = word("[והבלכמ]{0,2}(?:חשו[ףפ](?:ה|ים|ות)?|פרובוקטיבי(?:ת|ים|ות)?|הלבשה תחתונה|לבוש מינימלי|חזייה שקופה|שמלה שקופה)|revealing|sheer (?:dress|outfit)|lingerie");
      const celebrityProfile = word("[והבלכמ]{0,2}(?:כוכב(?:ת|ים|ות)?|שחקנ(?:ית|ים|יות)|דוגמנית[ -]העל|מפורסמ(?:ת|ים|ות))|movie star|supermodel");
      const publicFigure = word("[והבלכמ]{0,2}(?:ספורטא(?:י|ית|ים|יות)|טניס(?:אית|אי|איות)|כדורגלנ(?:ית|ים|יות)?|כדורסלנ(?:ית|ים|יות)?|דוגמנ(?:ית|ים|יות)?|משפיענ(?:ית|ים|יות)?|כוכב(?:ת)? (?:הטניס|הכדורגל|הכדורסל))|athlete|tennis star|footballer|model|influencer");
      const profileTone = word("בלי פילטרים|בלי חשבון|מחוץ למגרש|חיים אישיים|חיים פרטיים|הסעיר(?:ה|ו)? את הרשת|ריסק(?:ה|ו)? את תדמית(?:ה|ו)|off the court|off the pitch|private life");
      const celebrityLifestyle = word("לבוש נועז|על שער|שער (?:המגזין|ווג)|הפקת אופנה|שטיח אדום|בחופשה|בילוי לילי|זוגיות|פפראצי|red carpet|magazine cover");
      const intimateGossip = word("קלטת סקס(?: שדלפה)?|sex tape");
      const bodyFocus = word("[והבלכמ]{0,2}(?:משקל|מידות|רזון|גוף שדוף|חושפ(?:ת|ים|ות) את הגוף|להתפשט|חוטיני|ביריות)|weight loss|body transformation");
      const privateLife = word("[והבלכמ]{0,2}(?:זוגיות|גירושים|גירושין|אירוסים|פפראצי|נפרדו|בן זוג חדש|בת זוג חדשה)|paparazzi|celebrity divorce");
      const tv = word("[והבלכמ]{0,2}ריאליטי|תוכני(?:ת|ות) (?:בידור|ריאליטי)|תכני(?:ת|ות) (?:בידור|ריאליטי)|reality (?:show|tv)");
      const episode = word("[והבלכמ]{0,2}מתמודד(?:ת|ים|ות)?|[והבלכמ]{0,2}גמר|מודח(?:ת|ים|ות)?|פרק(?:ים)? מלא(?:ים)?|הצבעה|finale|full episodes?");
      const gossipDestination = /^\/(?:celebs|celebrity-gossip|gossip)\/(?:[^/]+\/)*[^/]+\/?$/i;
      const entertainmentDestination = /^\/entertainment\/(?:music|tv|movies|cinema|reality)\//i;
      const culturalDestination = /^(?:\/(?:news-entertainment|entertainment-news)(?:\/|$))/i;

      return ({title, summary, label, sectionLabel, href}) => {
        const headline = clean(title, 220);
        if (headline.length < 6) return null;
        const tag = clean(label, 70);
        const parentTag = clean(sectionLabel, 70);
        const details = clean(summary, 550);
        if (section.gossip.test(tag)) return "רכילות";
        if (section.entertainment.test(tag)) return "בידור";
        if (civic.test(headline)) return null;
        const sample = headline + " " + details;

        const celebrity = performer.test(sample) || celebrityProfile.test(sample);
        // Home-page teasers can omit the subtitle and retain only the headline and photo caption.
        const redCarpet = /שטיח האדום|red carpet/i.test(details);
        const ageAppearance = /להיראות (?:ב[ןת] )?ב?ת?\s*\d{2}|look(?:s|ing)? like (?:she|he) is \d{2}/iu;
        if (redCarpet && (celebrityAppearance.test(headline) && revealing.test(headline) ||
            ageAppearance.test(headline))) return "בידור";
        const figure = celebrity || publicFigure.test(sample);
        if (figure && (privateLife.test(headline) ||
            profileTone.test(headline) && (publicFigure.test(headline) || celebrityLifestyle.test(sample)) ||
            celebrityAppearance.test(headline) && celebrityLifestyle.test(sample))) return "רכילות";
        if (figure && intimateGossip.test(sample)) return "רכילות";
        if (celebrity && celebrityAppearance.test(headline) &&
            (revealing.test(sample) || bodyFocus.test(details) && /שטיח האדום|red carpet/i.test(details))) return "בידור";
        if (celebrity && bodyFocus.test(headline) && (bodyFocus.test(details) || revealing.test(details))) return "בידור";
        const cultural = section.culture.test(tag) || section.culture.test(parentTag);
        const framing = cultural || performer.test(headline) || work.test(headline) || tv.test(headline);
        if (framing && performer.test(sample) && privateLife.test(sample)) return "רכילות";
        if (framing && performer.test(sample) && work.test(sample)) return "בידור";
        if ((cultural || tv.test(headline)) && tv.test(sample) && episode.test(sample)) return "בידור";
        // Short quote-only cards sometimes inherit their subject exclusively from the section.
        if (section.gossip.test(parentTag)) return "רכילות";
        if (gossipDestination.test(href ?? "")) return "רכילות";
        if (entertainmentDestination.test(href ?? "") || cultural && culturalDestination.test(href ?? "")) return "בידור";
        return null;
      };
    })();
    const classifyManagedPage = (() => {
      const gossip = /(?:^|[^\p{L}\p{N}])(?:רכילות|ריחול|סלבס|פפראצי|celebs?|celebrity gossip|paparazzi)(?=$|[^\p{L}\p{N}])/iu;
      const entertainment = /(?:^|[^\p{L}\p{N}])(?:בידור|ריאליטי|תוכניות טלוויזיה|תכניות טלוויזיה|entertainment|reality tv)(?=$|[^\p{L}\p{N}])/iu;
      const strongTopic = /(?:^|[^\p{L}\p{N}])(?:חדשות כלליות|חדשות פוליטיקה|פוליטיקה|ביטחון|מתכונים|מסעדות|בנקאות|טכנולוגיה|recipes|banking)(?=$|[^\p{L}\p{N}])/iu;
      const entertainmentSection = /^[^/]+\/(?:news-entertainment|entertainment-news)(?:\/|$)/i;
      const types = [
        {name: "רכילות", pattern: gossip, paths: /(?:^|[/.])(?:celebs?|gossip|entertainment)(?=$|[/.])/i},
        {name: "בידור", pattern: entertainment, paths: /(?:^|[/.])(?:entertainment|reality|tv-shows)(?=$|[/.])/i}
      ];
      const normalize = value => (value ?? "").normalize("NFKC").replace(/\p{Cf}/gu, "").slice(0, 600);

      return ({title, description, section, activeHeading, path, lead, labels = []}) => {
        if (entertainmentSection.test(path ?? "")) {
          return {category: "בידור", reason: "כתובת במדור חדשות בידור"};
        }
        const headline = normalize(title);
        const summary = normalize(description);
        const topic = normalize(section || activeHeading);
        const sample = labels.slice(0, 16).map(normalize);
        for (const {name, pattern, paths} of types) {
          const named = pattern.test(topic) || pattern.test(headline);
          const competing = strongTopic.test(topic) || strongTopic.test(headline);
          const tagged = sample.filter(label => pattern.test(label)).length;
          if (competing) continue;
          if (named && (pattern.test(summary) || paths.test(path) || tagged >= 2)) {
            return {category: name, reason: "כותרת או שם מדור וסימן נוסף"};
          }
          if (tagged >= 3 && tagged * 2 >= sample.length) {
            return {category: name, reason: "תגיות עקביות בכמה כתבות בתוכן הראשי"};
          }
        }
        const editorial = globalThis.nanokEditorialCategory?.({
          title: headline, summary: summary + " " + normalize(lead), label: normalize(section)
        });
        return editorial ? {category: editorial, reason: "סיווג תוכן הכתבה לפי הכותרת, המדור והפתיח"} : null;
      };
    })();
    (() => {
      const escapePattern = value => value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
      const phrases = browserRules.blockedPhrases.map(escapePattern);
      const terms = phrases.length ? new RegExp(
        "(?:^|[^\\p{L}\\p{N}])(?:" + phrases.join("|") + ")(?=$|[^\\p{L}\\p{N}])", "iu"
      ) : null;
      const blocks = "p,li,blockquote,figcaption,h1,h2,h3,h4,td,a,span,div";
      const excluded = "script,style,textarea,input,select,option,button,[contenteditable]:not([contenteditable=false])";
      const hostname = location.hostname.replace(/^www\./i, "");
      const section = browserRules.editorialSections[hostname];
      const sectionPattern = section && escapePattern(section);
      const ynetCards = hostname === "ynet.co.il"
        && /^\/(?:$|home(?:\/|$)|(?:fashion|sport|laisha)(?:\/|$))/i.test(location.pathname);
      const ynetHome = ynetCards && /^\/(?:home(?:\/.*)?)?$/.test(location.pathname);
      const sectionCards = sectionPattern && new RegExp("^" + sectionPattern
        + "(?:/(?:category|articles)/[^/]+)?/?$", "i").test(location.pathname);
      const ynetArticle = sectionPattern && new RegExp("^" + sectionPattern
        + "/article/[^/]+/?$", "i").test(location.pathname);
      const cardScope = 'article,[role="article"],[data-testid*="card" i],[class*="articleItem" i],[class*="teaserItem" i]';
      const titleScope = 'h2,h3,h4,[itemprop="headline"],[class*="teaserTitle" i]';
      const labels = '[rel="tag"],[itemprop="articleSection"],[data-category],[class*="categoryLabel" i]';
      const navigation = 'nav,header,footer,[role="navigation"]';

      function overrideCategory(title, context) {
        const headline = title.normalize("NFKC").toLowerCase();
        const sample = (title + " " + context).normalize("NFKC").toLowerCase();
        const match = browserRules.editorialOverrides.find(rule =>
          rule.titleAny.some(term => headline.includes(term.normalize("NFKC").toLowerCase())) &&
          (!rule.contextAny.length || rule.contextAny.some(term => sample.includes(term.normalize("NFKC").toLowerCase())))
        );
        return match?.category;
      }
      const hidden = new Map();
      const pending = new Set();
      let scheduled = false;
      const decisions = new Map(decisionEntries);
      const source = location.origin + location.pathname;
      function setHidden(element, entry, shouldHide) {
        if (shouldHide) {
          element.style.setProperty("display", "none", "important");
        } else if (entry.display) {
          element.style.setProperty("display", entry.display, entry.priority);
        } else {
          element.style.removeProperty("display");
        }
      }

      function readText(element) {
        return (element.textContent ?? "").normalize("NFKC").replace(/\p{Cf}/gu, "")
          .replace(/\s+/gu, " ").trim();
      }

      function openDetails(category, excerpt, item) {
        const details = new URL("nanok-review://section");
        const data = new URLSearchParams({category});
        if (excerpt) data.set("excerpt", excerpt.slice(0, 400).trim().replace(/[\uD800-\uDBFF]$/u, ""));
        if (item) data.set("source", item);
        details.hash = data;
        location.assign(details.href);
      }

      function hide(element, text, category = "קטע טקסט סומן לסינון", item) {
        const host = document.createElement("span");
        const root = host.attachShadow({mode: "closed"});
        const button = document.createElement("button");
        button.type = "button";
        button.textContent = category === "קטע טקסט סומן לסינון"
          ? "קטע חסום · פרטים ובקשת בדיקה"
          : category + " · פרטים ובקשת בדיקה";
        button.style.cssText = "font:600 16px system-ui;padding:10px 14px;margin:4px;"
          + "border-radius:8px;border:1px solid #174b9b;background:#174b9b;color:white;cursor:pointer;";
        const status = document.createElement("span");
        status.setAttribute("role", "status");
        root.append(button, status);
        const entry = {host, text, category, item, approved: false, check,
          display: element.style.getPropertyValue("display"),
          priority: element.style.getPropertyPriority("display")};
        hidden.set(element, entry);
        setHidden(element, entry, true);
        element.before(host);

        async function check() {
          try {
            const value = source + "\ntext\n" + text.slice(0, 400).trim();
            const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value));
            const key = Array.from(new Uint8Array(digest),
          byte => byte.toString(16).padStart(2, "0")).join("");
            const mode = decisions.get(key);
            if (hidden.get(element) !== entry || readText(element) !== text) return;
            entry.approved = mode === "approved";
            setHidden(element, entry, !entry.approved);
            host.hidden = entry.approved;
            button.hidden = mode === "denied";
            status.textContent = mode === "denied" ? " הבקשה נדחתה." : "";
          } catch {
            // Keep the element hidden when policy is unavailable.
          }
        }

        button.addEventListener("click", event => {
          if (!event.isTrusted) return;
          event.preventDefault();
          event.stopPropagation();
          openDetails(category, text, item);
        });
        check();
      }

      function classifyCard(element, text) {
        if ((ynetCards || sectionCards) && element.matches(".slotView")) {
          const title = element.querySelector(".slotTitle");
          const link = title?.querySelector("a[href]") ?? element.querySelector(".slotTitle[href]");
          if (!link) return null;
          const domain = link.hostname.replace(/^www\./i, "");
          if (domain !== hostname && domain !== "pplus.ynet.co.il") return null;
          if (domain === "pplus.ynet.co.il") return {category: "רכילות", item: link.href};
          if (!/^\/(?:fashion|sport|laisha)(?:\/[^/]+)*\/article\//i.test(link.pathname) &&
              !(section && link.pathname.startsWith(section + "/article/"))) return null;
          const headline = readText(title ?? link);
          const summary = [element.querySelector(".slotSubTitle")?.textContent,
            element.querySelector("img[alt]")?.alt].filter(Boolean).join(" ");
          const category = overrideCategory(headline, summary)
            ?? globalThis.nanokEditorialCategory({title: headline, summary});
          return category ? {category, item: link.href} : null;
        }

        const isLink = element.matches("a[href]");
        if ((!isLink && !element.matches(cardScope)) || text.length > 1400 ||
            element.closest(navigation) || (!isLink && element.querySelector(cardScope))) return null;
        const titles = [...element.querySelectorAll(titleScope)].filter(node => !node.querySelector(titleScope));
        if (titles.length !== 1) return null;
        const title = readText(titles[0]);
        const label = element.querySelector(labels);
        const region = element.closest('section,[role="region"]');
        const heading = region?.querySelector('h2,h3,[role="heading"]');
        const sectionLabel = heading && !heading.closest(cardScope) ? readText(heading) : "";
        const summary = element.querySelector('p,[itemprop="description"],[class*="subtitle" i]')?.textContent
          || text.slice(0, 550);
        const link = isLink ? element : element.querySelector("a[href]");
        let destination;
        try { if (link) destination = new URL(link.href, document.baseURI); } catch {}
        const href = destination?.pathname;
        const domain = destination?.hostname.replace(/^www\./, "");
        let category;
        if (title && href && /^(?:n12|mako)\.co\.il$/.test(domain) && /^\/news-entertainment\/.+/.test(href)) {
          category = "בידור";
        } else if (title && href && /^(?:[\w-]+\.)?walla\.co\.il$/.test(domain)) {
          if (/^\/celebs\/[^/]+\/[^/]+/.test(href)) category = "רכילות";
          if (/^\/entertainment\/(?:tvreview|music|tv|movies|cinema|reality)\/.+/.test(href)) category = "בידור";
        }
        category ??= overrideCategory(title, summary) ?? globalThis.nanokEditorialCategory({
          title, summary, label: label?.getAttribute("data-category") || label?.textContent, sectionLabel, href
        });
        return category ? {category, item: destination?.href} : null;
      }

      function inspect(element) {
        if (!element.isConnected) return;
        for (let parent = element.parentElement; parent; parent = parent.parentElement) {
          const entry = hidden.get(parent);
          if (entry && !entry.approved) return;
        }
        if (ynetHome && !element.matches(".slotView")) return;
        const previous = hidden.get(element);
        const text = readText(element);
        const result = classifyCard(element, text);
        const explicitText = !ynetHome && text.length <= 2000 && terms?.test(text);
        const category = explicitText ? "קטע טקסט סומן לסינון" : result?.category;
        const item = result?.item;
        if (previous?.text === text && previous?.category === category && previous?.item === item) return;
        if (previous) {
          previous.host.remove();
          setHidden(element, previous, false);
          hidden.delete(element);
        }
        if (category) hide(element, text, category, item);
      }

      function queue(node) {
        const element = node.nodeType === Node.TEXT_NODE ? node.parentElement : node;
        if (!(element instanceof Element) || element.closest(excluded)) return;
        const ynetCard = (ynetCards || sectionCards) && element.closest(".slotView");
        if (ynetCard) pending.add(ynetCard);
        else if (!ynetHome) {
          const card = element.closest(cardScope);
          if (card) pending.add(card);
          const link = element.closest("a[href]");
          if (link && element.closest(titleScope)) pending.add(link);
          let tracked = element;
          while (tracked && !hidden.has(tracked)) tracked = tracked.parentElement;
          if (tracked) pending.add(tracked);
          const block = element.closest(blocks);
          if (block) pending.add(block);
        }
        if (!scheduled && pending.size) {
          scheduled = true;
          requestAnimationFrame(flush);
        }
      }

      function flush() {
        scheduled = false;
        const batch = [...pending];
        pending.clear();
        for (const element of batch) inspect(element);
        for (const [element, entry] of hidden) {
          if (element.isConnected) continue;
          entry.host.remove();
          hidden.delete(element);
        }
      }

      function scan(node) {
        if (node.nodeType === Node.TEXT_NODE) return queue(node);
        if (!(node instanceof Element) || node.closest(excluded)) return;
        const walker = document.createTreeWalker(node, NodeFilter.SHOW_TEXT);
        while (walker.nextNode()) {
          if (walker.currentNode.nodeValue.trim()) queue(walker.currentNode);
        }
      }

      new MutationObserver(records => {
        for (const record of records) {
          if (record.type !== "childList") queue(record.target);
          else {
            for (const node of record.addedNodes) scan(node);
            if (record.removedNodes.length) queue(record.target);
          }
        }
      }).observe(document, {subtree: true, childList: true, characterData: true,
        attributes: true, attributeFilter: ["href", "alt", "data-category"]});
      if (document.body) scan(document.body);

      function inspectYnetArticle() {
        const meta = selector => document.querySelector(selector)?.content ?? "";
        const heading = document.querySelector("main h1, article h1, h1");
        const article = document.querySelector('[itemprop="articleBody"],article,[data-testid="article-body"]');
        const lead = Array.from(article?.querySelectorAll("p") ?? []).slice(0, 2)
          .map(p => p.textContent.slice(0, 240)).join(" ");
        const title = meta('meta[property="og:title"]') || heading?.textContent || document.title;
        const description = meta('meta[property="og:description"],meta[name="description"]');
        const override = overrideCategory(title, description + " " + lead);
        if (override) {
          openDetails(override);
          return;
        }
        const result = classifyManagedPage({
          title, description,
          section: meta('meta[property="article:section"],meta[name="article:section"]'),
          path: location.hostname + location.pathname, lead
        });
        if (result) openDetails(result.category);
      }
      if (ynetArticle) {
        if (document.readyState === "loading") {
          document.addEventListener("DOMContentLoaded", inspectYnetArticle, {once: true});
        } else {
          inspectYnetArticle();
        }
      }

      if (/(^|\.)n12\.co\.il$/.test(location.hostname)) {
        const suppressed = new Map();
        let timer;
        function inspectSlot() {
          const slot = document.getElementById("maavaron-container");
          const overlay = slot?.closest('[class*="Maavaron_rootFixed__"]');
          const text = slot?.textContent.trim();
          const emptySlot = slot && (
            (!slot.childElementCount && !text) ||
            (slot.childElementCount === 1 && slot.firstElementChild?.tagName === "SPAN" && text === "פרסומת")
          );
          const emptyTarget = emptySlot && (overlay ?? slot);
          for (const [element, original] of suppressed) {
            if (element === emptyTarget) continue;
            if (original.value) element.style.setProperty("display", original.value, original.priority);
            else element.style.removeProperty("display");
            suppressed.delete(element);
          }
          if (!emptyTarget || suppressed.has(emptyTarget)) return;
          suppressed.set(emptyTarget, {
            value: emptyTarget.style.getPropertyValue("display"),
            priority: emptyTarget.style.getPropertyPriority("display")
          });
          emptyTarget.style.setProperty("display", "none", "important");
        }
        function scheduleSlotCheck() {
          if (timer !== undefined) return;
          timer = setTimeout(() => {
            timer = undefined;
            inspectSlot();
          }, 600);
        }
        const adSelector = '#maavaron-container,[class*="Maavaron_rootFixed__"]';
        function touchesSlot(node) {
          const element = node instanceof Element ? node : node.parentElement;
          return element && (element.closest(adSelector) || element.querySelector(adSelector));
        }
        new MutationObserver(records => {
          if (records.some(record => {
            const target = record.target instanceof Element ? record.target : record.target.parentElement;
            return target?.closest(adSelector) ||
              [...record.addedNodes, ...record.removedNodes].some(touchesSlot);
          })) scheduleSlotCheck();
        }).observe(document, {childList: true, subtree: true, characterData: true});
        scheduleSlotCheck();
      }
    })();
    """#

    private static let defaultPhrases = ["סרטון פורנו", "סרטוני פורנו", "תמונות עירום מפורש", "סקס מפורש", "hardcore pornography", "explicit sex video", "explicit sex videos", "xxx porn"]

    private static let categories: [String: String] = [
        "facebook.com": "רשתות חברתיות",
        "instagram.com": "רשתות חברתיות",
        "tiktok.com": "רשתות חברתיות",
        "x.com": "רשתות חברתיות",
        "twitter.com": "רשתות חברתיות",
        "reddit.com": "רשתות חברתיות",
        "snapchat.com": "רשתות חברתיות",
        "threads.com": "רשתות חברתיות",
        "threads.net": "רשתות חברתיות",
        "vk.com": "רשתות חברתיות",
        "pinterest.com": "רשתות חברתיות",
        "youtube.com": "בידור",
        "youtu.be": "בידור",
        "netflix.com": "בידור",
        "disneyplus.com": "בידור",
        "twitch.tv": "בידור",
        "tmz.com": "רכילות",
        "perezhilton.com": "רכילות",
        "eonline.com": "רכילות",
        "pplus.ynet.co.il": "רכילות",
        "bet365.com": "הימורים",
        "pokerstars.com": "הימורים",
        "draftkings.com": "הימורים",
        "betfair.com": "הימורים",
        "888casino.com": "הימורים",
        "unibet.com": "הימורים",
        "roblox.com": "משחקים",
        "crazygames.com": "משחקים",
        "poki.com": "משחקים",
        "miniclip.com": "משחקים",
        "armorgames.com": "משחקים",
        "kongregate.com": "משחקים",
        "y8.com": "משחקים",
        "one.co.il": "ספורט",
        "sport5.co.il": "ספורט",
        "espn.com": "ספורט",
        "flashscore.com": "ספורט",
        "livescore.com": "ספורט",
        "pornhub.com": "תוכן מיני מפורש",
        "xvideos.com": "תוכן מיני מפורש",
        "xnxx.com": "תוכן מיני מפורש",
    ]
}
