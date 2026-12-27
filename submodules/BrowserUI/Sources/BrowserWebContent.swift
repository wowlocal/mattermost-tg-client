import Foundation
import RelayBrowserKit
import LottieSettings
import UIKit
import Display
import ComponentFlow
import TelegramCore
import SwiftSignalKit
import TelegramPresentationData
import TelegramUIPreferences
import PresentationDataUtils
import AccountContext
@preconcurrency import WebKit
import AppBundle
import PromptUI
import SafariServices

import UndoUI
import LottieComponent
import MultilineTextComponent
import UrlEscaping
import UrlHandling
import SaveProgressScreen
import DeviceModel
import LegacyMediaPickerUI
import PassKit
import AlertComponent
import UIKitRuntimeUtils
import AuthConfirmationScreen

private final class TonSchemeHandler: NSObject, WKURLSchemeHandler {
    private final class PendingTask {
        let sourceTask: any WKURLSchemeTask
        var urlSessionTask: URLSessionTask?
        let isCompleted = Atomic<Bool>(value: false)
        
        init(proxyServerHost: String, sourceTask: any WKURLSchemeTask) {
            self.sourceTask = sourceTask
            
            final class BoxedSourceTask: @unchecked Sendable {
                let value: any WKURLSchemeTask
                
                init(value: any WKURLSchemeTask) {
                    self.value = value
                }
            }
            let sourceTaskReference = BoxedSourceTask(value: sourceTask)
            
            let requestUrl = sourceTask.request.url
            
            var mappedHost: String = ""
            if let host = sourceTask.request.url?.host {
                mappedHost = host
                mappedHost = mappedHost.replacingOccurrences(of: "-", with: "-h")
                mappedHost = mappedHost.replacingOccurrences(of: ".", with: "-d")
            }
            
            var mappedPath = ""
            if let path = sourceTask.request.url?.path, !path.isEmpty {
                mappedPath = path
                if !path.hasPrefix("/") {
                    mappedPath = "/\(mappedPath)"
                }
            }
            let mappedUrl = "https://\(mappedHost).\(proxyServerHost)\(mappedPath)"
            let isCompleted = self.isCompleted
            self.urlSessionTask = URLSession.shared.dataTask(with: URLRequest(url: URL(string: mappedUrl)!), completionHandler: { data, response, error in
                if isCompleted.swap(true) {
                    return
                }
                
                if let error {
                    sourceTaskReference.value.didFailWithError(error)
                } else {
                    if let response {
                        if let response = response as? HTTPURLResponse, let requestUrl {
                            if let updatedResponse = HTTPURLResponse(
                                url: requestUrl,
                                statusCode: response.statusCode,
                                httpVersion: "HTTP/1.1",
                                headerFields: response.allHeaderFields as? [String: String] ?? [:]
                            ) {
                                sourceTaskReference.value.didReceive(updatedResponse)
                            } else {
                                sourceTaskReference.value.didReceive(response)
                            }
                        } else {
                            sourceTaskReference.value.didReceive(response)
                        }
                    }
                    if let data {
                        sourceTaskReference.value.didReceive(data)
                    }
                    sourceTaskReference.value.didFinish()
                }
            })
            self.urlSessionTask?.resume()
        }
        
        func cancel() {
            if let urlSessionTask = self.urlSessionTask {
                self.urlSessionTask = nil
                if !self.isCompleted.swap(true) {
                    switch urlSessionTask.state {
                    case .running, .suspended:
                        urlSessionTask.cancel()
                    default:
                        break
                    }
                }
            }
        }
    }
    
    private let proxyServerHost: String
    
    private var pendingTasks: [PendingTask] = []
    
    init(proxyServerHost: String) {
        self.proxyServerHost = proxyServerHost
    }
    
    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        self.pendingTasks.append(PendingTask(proxyServerHost: self.proxyServerHost, sourceTask: urlSchemeTask))
    }
    
    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        if let index = self.pendingTasks.firstIndex(where: { $0.sourceTask === urlSchemeTask }) {
            let task = self.pendingTasks[index]
            self.pendingTasks.remove(at: index)
            task.cancel()
        }
    }
}

final class WebView: WKWebView {
    /// Relay: the content this web view belongs to (the agent page script's notes find it).
    weak var relayContent: BrowserWebContent?
    /// Relay: the subframes of the agent page's current documents (the script's switch goes to each).
    var relayAgentFrames: [WKFrameInfo] = []
    /// Relay (docs/relay-agent-offscreen.md, "Focus"): the agent's page on the stage. It never takes the first
    /// responder, so a focus the agent makes there (a click, `type`) starts no input session and the person's keyboard
    /// and keys stay where they are. WebKit's content view asks the web view to become first responder for a focused
    /// element (measured: refusing here keeps the composer's keyboard with a hardware keyboard attached).
    var relayStaged = false {
        didSet {
            if self.relayStaged, !oldValue {
                // Back on the stage while it had the keyboard (the person typed, then minimized).
                self.endEditing(true)
            }
        }
    }

    override var canBecomeFirstResponder: Bool {
        if self.relayStaged {
            return false
        }
        return super.canBecomeFirstResponder
    }

    override func becomeFirstResponder() -> Bool {
        if self.relayStaged {
            return false
        }
        return super.becomeFirstResponder()
    }

    var customBottomInset: CGFloat = 0.0 {
        didSet {
            if self.customBottomInset != oldValue {
                self.setNeedsLayout()
            }
        }
    }
    
    override var safeAreaInsets: UIEdgeInsets {
        return UIEdgeInsets(top: 0.0, left: 0.0, bottom: self.customBottomInset, right: 0.0)
    }
    
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        var result = super.point(inside: point, with: event)
        if !result && point.x > 0.0 && point.y < self.frame.width && point.y > 0.0 && point.y < self.frame.height + 83.0 {
            result = true
        }
        return result
    }
    
    func sendEvent(name: String, data: String?) {
        let script = "window.Telegram.TelegramGameProxy && window.Telegram.TelegramGameProxy.receiveEvent && window.Telegram.TelegramGameProxy.receiveEvent(\"\(name)\", \(data ?? "null"))"
        self.evaluateJavaScript(script, completionHandler: { _, _ in
        })
    }
    
    var origin: String? {
        guard let url = self.url, let scheme = url.scheme, let host = url.host else {
            return nil
        }
        let port = url.port
        var origin = "\(scheme)://\(host)"
        if let port {
            origin += ":\(port)"
        }
        return origin
    }
}

/// Relay (docs/relay-agent-offscreen.md, "What a staged page can reach"): the agent's pages, and only those (never a
/// page the person opened), get this in every frame before the page's own scripts. The agent's taps count as user
/// gestures, so without it a page nobody watches could open, over the person's screen: the share sheet, full screen
/// or picture in picture, the passkey sheet, the Apple Pay sheet; write the person's clipboard; or play Web Audio
/// (`setAllMediaPlaybackSuspended` does not stop it, measured). Each is refused (NotAllowedError), and the native side
/// is told only which kind (`relayAgentPage`, one-way: the page gets no answer, and the text the bot reads is the
/// app's). Below iOS 27 geolocation is denied here too (no public delegate refuses it there). Added when the page is
/// first staged, kept while the person watches it (documented), removed when Stop leaves it to the person. A page can
/// see that it is an agent's page (these functions are not native code); it cannot tell whether anyone watches.
let relayAgentPageMarker = "/*relay-agent-page*/"
/// The script's switch (`__relayAgentPage(key, refusing)`): a non-writable function that does nothing without the
/// page's key, which only the app knows (it is in the script's closure, not readable by the page). The app turns the
/// refusals off while the person has the page (a hand-over, Take over) and after Stop, in the current document's
/// frames, and on again when the bot has it back.
private let relayAgentPageSwitch = "__relayAgentPage"
private func relayAgentPageScriptSource(key: String, denyGeolocation: Bool) -> String {
    var source = relayAgentPageMarker + "\n(function () {\n  var key = '" + key + "';\n" + #"""
  var refusing = true;
  var handlers = window.webkit && window.webkit.messageHandlers;
  var notes = handlers && handlers.relayAgentPage;
  var post = notes ? notes.postMessage.bind(notes) : null;
  function note(kind) { try { if (post) { post(kind); } } catch (e) {} }
  try {
    Object.defineProperty(window, '__relayAgentPage', {
      value: function (k, on) { if (k === key) { refusing = on === true; } },
      writable: false, configurable: false, enumerable: false
    });
  } catch (e) {}
  if (window.top !== window) { note('frame'); }
  function refused(kind) {
    note(kind);
    return Promise.reject(new DOMException('Not allowed on this page now', 'NotAllowedError'));
  }
  function patch(proto, name, kind) {
    if (proto && typeof proto[name] === 'function') {
      var original = proto[name];
      proto[name] = function () { return refusing ? refused(kind) : original.apply(this, arguments); };
    }
  }
  if (window.Navigator) {
    patch(Navigator.prototype, 'share', 'share');
    if (typeof Navigator.prototype.canShare === 'function') {
      var canShare = Navigator.prototype.canShare;
      Navigator.prototype.canShare = function () { return refusing ? false : canShare.apply(this, arguments); };
    }
  }
  if (window.Clipboard) {
    ['writeText', 'write', 'readText', 'read'].forEach(function (n) { patch(Clipboard.prototype, n, 'clipboard'); });
  }
  var exec = Document.prototype.execCommand;
  Document.prototype.execCommand = function (command) {
    if (refusing && /^(copy|cut|paste)$/i.test(String(command))) { note('clipboard'); return false; }
    return exec.apply(this, arguments);
  };
  patch(Element.prototype, 'requestFullscreen', 'fullscreen');
  patch(Element.prototype, 'webkitRequestFullscreen', 'fullscreen');
  if (window.HTMLVideoElement) {
    var video = HTMLVideoElement.prototype;
    ['webkitEnterFullscreen', 'webkitEnterFullScreen'].forEach(function (n) {
      if (typeof video[n] === 'function') {
        var enter = video[n];
        video[n] = function () { if (refusing) { note('fullscreen'); return; } return enter.apply(this, arguments); };
      }
    });
    patch(video, 'requestPictureInPicture', 'picture_in_picture');
    if (typeof video.webkitSetPresentationMode === 'function') {
      var mode = video.webkitSetPresentationMode;
      video.webkitSetPresentationMode = function () { if (refusing) { note('picture_in_picture'); return; } return mode.apply(this, arguments); };
    }
  }
  if (window.CredentialsContainer) {
    patch(CredentialsContainer.prototype, 'get', 'passkey');
    patch(CredentialsContainer.prototype, 'create', 'passkey');
  }
  if (window.PaymentRequest) { patch(PaymentRequest.prototype, 'show', 'payment'); }
  var Base = window.AudioContext || window.webkitAudioContext;
  if (Base) {
    var suspend = Base.prototype.suspend, resume = Base.prototype.resume;
    Base.prototype.resume = function () {
      if (refusing) { note('audio'); return Promise.resolve(); }
      return resume.apply(this, arguments);
    };
    var Context = function (options) {
      var ctx = options === undefined ? new Base() : new Base(options);
      if (refusing) { try { suspend.call(ctx); } catch (e) {} note('audio'); }
      return ctx;
    };
    Context.prototype = Base.prototype;
    try { Object.defineProperty(Context, 'name', { value: 'AudioContext' }); } catch (e) {}
    window.AudioContext = Context;
    if (window.webkitAudioContext) { window.webkitAudioContext = Context; }
  }
"""#
    if denyGeolocation {
        source += #"""
  if (window.Geolocation) {
    var geo = Geolocation.prototype, get = geo.getCurrentPosition, watch = geo.watchPosition, next = 1;
    function deny(error) {
      note('geolocation');
      if (typeof error === 'function') {
        setTimeout(function () { try { error({ code: 1, message: 'User denied Geolocation', PERMISSION_DENIED: 1, POSITION_UNAVAILABLE: 2, TIMEOUT: 3 }); } catch (e) {} }, 0);
      }
    }
    geo.getCurrentPosition = function (success, error) { if (refusing) { deny(error); return; } return get.apply(this, arguments); };
    geo.watchPosition = function (success, error) { if (refusing) { deny(error); return next++; } return watch.apply(this, arguments); };
  }
"""#
    }
    return source + "})();\n"
}

/// The agent page script's notes: a kind from the list, never text from the page.
private final class RelayAgentPageNotes: NSObject, WKScriptMessageHandler {
    static let lines: [String: String] = [
        "share": "the page tried to open the share sheet (refused while you have the page: hand it over if the person must share)",
        "clipboard": "the page tried to use the clipboard (refused)",
        "fullscreen": "the page tried to go full screen (refused)",
        "picture_in_picture": "the page tried to start picture in picture (refused)",
        "passkey": "the page asked for a passkey or security key (refused while you have the page: hand it over so the person can sign in)",
        "payment": "the page tried to open a payment sheet (refused while you have the page: hand it over if the person must pay)",
        "audio": "the page's sound stays off while you use it",
        "geolocation": "the page asked for the location (refused)"
    ]

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let kind = message.body as? String, let webView = message.webView as? WebView else {
            return
        }
        if kind == "frame" {
            // A frame of the page: the switch is sent there too.
            webView.relayAgentFrames.append(message.frameInfo)
            if webView.relayAgentFrames.count > 40 {
                webView.relayAgentFrames.removeFirst(webView.relayAgentFrames.count - 40)
            }
            return
        }
        guard let line = RelayAgentPageNotes.lines[kind] else {
            return
        }
        webView.relayContent?.relayNote(line, once: kind == "audio")
    }
}

private class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private let f: (WKScriptMessage) -> ()
    
    init(_ f: @escaping (WKScriptMessage) -> ()) {
        self.f = f
        
        super.init()
    }
    
    func userContentController(_ controller: WKUserContentController, didReceive scriptMessage: WKScriptMessage) {
        self.f(scriptMessage)
    }
}

final class BrowserWebContent: UIView, BrowserContent, WKNavigationDelegate, WKUIDelegate, UIScrollViewDelegate, WKDownloadDelegate {
    private let context: AccountContext
    private var presentationData: PresentationData
    
    let webView: WebView
    var readability: Readability?
    
    private let errorView: ComponentHostView<Empty>
    private var currentError: Error?
    
    let uuid: UUID
    
    private var _state: BrowserContentState
    private let statePromise: Promise<BrowserContentState>
    
    var currentState: BrowserContentState {
        return self._state
    }
    var state: Signal<BrowserContentState, NoError> {
        return self.statePromise.get()
    }
    
    private let faviconDisposable = MetaDisposable()
    
    var pushContent: (BrowserScreen.Subject, BrowserContent?) -> Void = { _, _ in }
    var openAppUrl: (String) -> Void = { _ in }
    var onScrollingUpdate: (ContentScrollingUpdate) -> Void = { _ in }
    var minimize: () -> Void = { }
    var close: () -> Void = { }
    var present: (ViewController, Any?) -> Void = { _, _ in }
    var presentInGlobalOverlay: (ViewController) -> Void = { _ in }
    var getNavigationController: () -> NavigationController? = { return nil }
    var cancelInteractiveTransitionGestures: () -> Void = {}
    
    private var tempFile: EngineTempBoxFile?
    private var disposeTrustedDomain: (() -> Void)?
    private var pendingMainFrameUrl: URL?
    
    /// `preferredConfiguration` is the configuration WebKit hands `webView(_:createWebViewWith:for:windowFeatures:)`
    /// for a window a page opens (`window.open`, `target="_blank"`), and only that: the content is then that new
    /// window, and WebKit itself loads it once the web view is returned.
    init(context: AccountContext, presentationData: PresentationData, url: String, preferredConfiguration: WKWebViewConfiguration? = nil) {
        self.context = context
        self.uuid = UUID()
        self.presentationData = presentationData
        // Relay: a window opened by a page (a sign-in popup: Google Identity Services, Sign in with Apple) must stay
        // the page's window: same website data store, `window.opener`, `popup.closed`, the request as the page made
        // it (a form's POST). Loading its address again from here started a second, app-initiated navigation, and
        // that cut the window off from the page that opened it (measured for a cross-site popup: its
        // `window.opener` was null and the opener saw `popup.closed` at once), so a sign-in could never come back.
        // docs/relay-agent-browser.md, "Sign-in popups".
        let isOpenedByPage = preferredConfiguration != nil

        var handleScriptMessageImpl: ((WKScriptMessage) -> Void)?
        var handleContentMessageImpl: ((WKScriptMessage) -> Void)?
        var handleBlobMessageImpl: ((WKScriptMessage) -> Void)?
        
        let configuration: WKWebViewConfiguration
        if let preferredConfiguration {
            configuration = preferredConfiguration
        } else {
            configuration = WKWebViewConfiguration()
            var proxyServerHost = "magic.org"
            if let data = context.currentAppConfiguration.with({ $0 }).data, let hostValue = data["ton_proxy_address"] as? String {
                proxyServerHost = hostValue
            }
            configuration.setURLSchemeHandler(TonSchemeHandler(proxyServerHost: proxyServerHost), forURLScheme: "tonsite")
            configuration.allowsInlineMediaPlayback = true
            if #available(iOSApplicationExtension 10.0, iOS 10.0, *) {
                configuration.mediaTypesRequiringUserActionForPlayback = []
            } else {
                configuration.mediaPlaybackRequiresUserAction = false
            }
            
            let contentController = WKUserContentController()
            let videoScript = WKUserScript(source: videoSource, injectionTime: .atDocumentStart, forMainFrameOnly: false)
            contentController.addUserScript(videoScript)
            let touchScript = WKUserScript(source: setupTouchObservers, injectionTime: .atDocumentStart, forMainFrameOnly: false)
            contentController.addUserScript(touchScript)
            
            let eventProxyScript = WKUserScript(source: eventProxySource, injectionTime: .atDocumentStart, forMainFrameOnly: false)
            contentController.addUserScript(eventProxyScript)
            contentController.add(WeakScriptMessageHandler { message in
                handleScriptMessageImpl?(message)
            }, name: "performAction")
            contentController.add(WeakScriptMessageHandler { message in
                handleContentMessageImpl?(message)
            }, name: "contentInterface")
            contentController.add(WeakScriptMessageHandler { message in
                handleBlobMessageImpl?(message)
            }, name: "blobInterface")
            configuration.userContentController = contentController
            configuration.applicationNameForUserAgent = RelayBrowserWebsiteData.applicationNameForUserAgent
        }
        
        if context.sharedContext.immediateExperimentalUISettings.enablePWA {
            if #available(iOS 17.0, *) {
                if let parsedUrl = URL(string: url), let host = parsedUrl.host {
                    // RELAY: the store choice is shared with bot apps' relay.fetch / relay.browse
                    // (RelayBrowserWebsiteData), so they act with the browser's sign-ins. A window opened by a page
                    // keeps the opener's store and settings (WebKit's configuration): it belongs to that page.
                    if !isOpenedByPage {
                        configuration.websiteDataStore = RelayBrowserWebsiteData.dataStore(context: context, url: parsedUrl).store

                        configuration.limitsNavigationsToAppBoundDomains = true
                    }
                    disposeTrustedDomain = WebHelpers.addTrustedDomain(host)
                    WebHelpers.forceRefreshTrustedDomains(configuration.websiteDataStore)
                }
            }
        }
                
        self.webView = WebView(frame: CGRect(), configuration: configuration)
        self.webView.allowsLinkPreview = true
                
        if #available(iOS 11.0, *) {
            self.webView.scrollView.contentInsetAdjustmentBehavior = .never
        }
        
        var title: String = ""
        var request: URLRequest?
        if url.hasPrefix("file://") {
            var updatedPath = url
            let tempFile = EngineTempBox.shared.file(path: url.replacingOccurrences(of: "file://", with: ""), fileName: "file.xlsx")
            updatedPath = tempFile.path
            self.tempFile = tempFile
            
            request = URLRequest(url: URL(fileURLWithPath: updatedPath))
        } else if let parsedUrl = URL(string: url) {
            request = URLRequest(url: parsedUrl)
            title = getDisplayUrl(url, hostOnly: true)
        }
        
        self.errorView = ComponentHostView()
        
        self._state = BrowserContentState(title: title, url: url, estimatedProgress: 0.1, readingProgress: 0.0, contentType: .webPage)
        self.statePromise = Promise<BrowserContentState>(self._state)
        self.pendingMainFrameUrl = request?.url
        
        super.init(frame: .zero)
        
        self.backgroundColor = presentationData.theme.list.plainBackgroundColor
        self.webView.backgroundColor = presentationData.theme.list.plainBackgroundColor
        if isOpenedByPage {
            // WebKit loads the request into the returned web view, or the opener writes the window itself
            // (`document.write` into `about:blank`, which may never report progress): shown from the start.
            self.webView.alpha = 1.0
        } else {
            self.webView.alpha = 0.0
            if let request {
                self.webView.load(request)
            }
        }
        
        self.webView.allowsBackForwardNavigationGestures = true
        self.webView.scrollView.delegate = self
        self.webView.scrollView.clipsToBounds = false

        self.webView.navigationDelegate = self
        self.webView.uiDelegate = self
        self.webView.relayContent = self
        self.webView.addObserver(self, forKeyPath: #keyPath(WKWebView.title), options: [], context: nil)
        self.webView.addObserver(self, forKeyPath: #keyPath(WKWebView.url), options: [], context: nil)
        self.webView.addObserver(self, forKeyPath: #keyPath(WKWebView.estimatedProgress), options: [], context: nil)
        self.webView.addObserver(self, forKeyPath: #keyPath(WKWebView.canGoBack), options: [], context: nil)
        self.webView.addObserver(self, forKeyPath: #keyPath(WKWebView.canGoForward), options: [], context: nil)
        self.webView.addObserver(self, forKeyPath: #keyPath(WKWebView.hasOnlySecureContent), options: [], context: nil)
        if #available(iOS 15.0, *) {
            // Relay (BROW-080): the page's colour past its edge, under Relay's bar.
            self.relayUnderPageObservation = self.webView.observe(\.underPageBackgroundColor, options: []) { [weak self] _, _ in
                DispatchQueue.main.async {
                    self?.relayUpdateEdgeColor()
                }
            }
        }
        if #available(iOS 16.4, *) {
            self.webView.isInspectable = true
        }
        self.addSubview(self.webView)
        
        self.webView.disablesInteractiveTransitionGestureRecognizerNow = { [weak self] in
            if let self, self.webView.canGoBack {
                return true
            } else {
                return false
            }
        }
        
        self.webView.interactiveTransitionGestureRecognizerTest = { [weak self] point in
            if let self {
                if let result = self.webView.hitTest(point, with: nil), let scrollView = findScrollView(view: result), scrollView.isDescendant(of: self.webView) {
                    if scrollView.contentSize.width > scrollView.frame.width, scrollView.contentOffset.x > -scrollView.contentInset.left {
                        return true
                    }
                }
            }
            return false
        }
        
        handleScriptMessageImpl = { [weak self] message in
            self?.handleScriptMessage(message)
        }
        handleContentMessageImpl = { [weak self] message in
            self?.handleContentRequest(message)
        }
        handleBlobMessageImpl = { [weak self] message in
            self?.handleBlobRequest(message)
        }
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    deinit {
        self.webView.removeObserver(self, forKeyPath: #keyPath(WKWebView.title))
        self.webView.removeObserver(self, forKeyPath: #keyPath(WKWebView.url))
        self.webView.removeObserver(self, forKeyPath: #keyPath(WKWebView.estimatedProgress))
        self.webView.removeObserver(self, forKeyPath: #keyPath(WKWebView.canGoBack))
        self.webView.removeObserver(self, forKeyPath: #keyPath(WKWebView.canGoForward))
        self.webView.removeObserver(self, forKeyPath: #keyPath(WKWebView.hasOnlySecureContent))
        
        self.faviconDisposable.dispose()
        self.instantPageDisposable.dispose()
        
        self.disposeTrustedDomain?()
    }
    
    private func handleScriptMessage(_ message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let eventName = body["eventName"] as? String else {
            return
        }
        let eventData = (body["eventData"] as? String)?.data(using: .utf8)
        let json = try? JSONSerialization.jsonObject(with: eventData ?? Data(), options: []) as? [String: Any]
        switch eventName {
        case "cancellingTouch":
            self.cancelInteractiveTransitionGestures()
        case "oauth_request" where self.relayHeadless:
            // Telegram's OAuth bridge would ask the server and push a confirmation screen: never for a page nobody
            // watches.
            self.relayNote("the page asked for Telegram sign-in (refused: hand the page over so the person can sign in)")
            self.webView.sendEvent(name: "oauth_result_failed", data: nil)
        case "oauth_request":
            let url = json?["url"] as? String
            if let url {
                let origin = message.frameInfo.securityOriginString
                
                let presentationData = self.context.sharedContext.currentPresentationData.with { $0 }
                let subject: MessageActionUrlSubject = .url(url: url, inAppOrigin: origin)
                let _ = (self.context.engine.messages.requestMessageActionUrlAuth(subject: subject)
                |> deliverOnMainQueue).start(next: { [weak self] result in
                    guard let self, case .request = result else {
                        return
                    }
                    var dismissImpl: (() -> Void)?
                    let controller = AuthConfirmationScreen(context: self.context, requestSubject: subject, subject: result, completion: { [weak self] accountContext, accountPeer, authResult, disposable in
                        guard let self else {
                            return
                        }
                        switch authResult {
                        case let .accept(allowWriteAccess, sharePhoneNumber, matchCode):
                            let signal = accountContext.engine.messages.acceptMessageActionUrlAuth(subject: subject, allowWriteAccess: allowWriteAccess, sharePhoneNumber: sharePhoneNumber, matchCode: matchCode)
                            |> afterDisposed {
                                disposable.dispose()
                            }
                                                        
                            let _ = (signal
                            |> deliverOnMainQueue).start(next: { authResult in
                                dismissImpl?()
                                
                                Queue.mainQueue().after(0.3) {
                                    let text: String
                                    if case let .request(domain, _, _, flags, _, _) = result {
                                        if flags.contains(.requestPhoneNumber) && !sharePhoneNumber {
                                            text = presentationData.strings.AuthConfirmation_LoginSuccess_TextNoNumber(domain).string
                                        } else {
                                            text = presentationData.strings.AuthConfirmation_LoginSuccess_Text(domain).string
                                        }
                                        let controller = UndoOverlayController(presentationData: presentationData, content: .actionSucceeded(title: presentationData.strings.AuthConfirmation_LoginSuccess_Title, text: text, cancel: nil, destructive: false), action: { _ in return true })
                                        if let navigationController = self.getNavigationController() {
                                            (navigationController.topViewController as? ViewController)?.present(controller, in: .window(.root))
                                        }
                                    }
                                    
                                    if case let .accepted(url) = authResult, let url, let currentOrigin = self.webView.origin, currentOrigin == origin {
                                        let data: JSON = ["result_url": url]
                                        self.webView.sendEvent(name: "oauth_result_confirmed", data: data.string)
                                    } else {
                                        self.webView.sendEvent(name: "oauth_result_failed", data: nil)
                                    }
                                }
                            }, error: { _ in
                                guard case let .request(domain, _, _, _, _, _) = result else {
                                    return
                                }
                                let controller = UndoOverlayController(presentationData: presentationData, content: .actionSucceeded(title: presentationData.strings.AuthConfirmation_LoginFail_Title, text: presentationData.strings.AuthConfirmation_LoginFail_Text(domain).string, cancel: nil, destructive: false), action: { _ in return true })
                                if let navigationController = self.getNavigationController() {
                                    (navigationController.topViewController as? ViewController)?.present(controller, in: .window(.root))
                                }
                                
                                let _ = self.context.engine.messages.declineUrlAuth(url: url).start()
                                self.webView.sendEvent(name: "oauth_result_failed", data: nil)
                                
                                HapticFeedback().error()
                            })
                        case .decline:
                            let _ = self.context.engine.messages.declineUrlAuth(url: url).start()
                            self.webView.sendEvent(name: "oauth_result_failed", data: nil)
                        case .failed:
                            guard case let .request(domain, _, _, _, _, _) = result else {
                                return
                            }
                            let controller = UndoOverlayController(presentationData: presentationData, content: .actionSucceeded(title: presentationData.strings.AuthConfirmation_LoginFail_Title, text: presentationData.strings.AuthConfirmation_LoginFail_Text(domain).string, cancel: nil, destructive: false), action: { _ in return true })
                            if let navigationController = self.getNavigationController() {
                                (navigationController.topViewController as? ViewController)?.present(controller, in: .window(.root))
                            }
                            
                            let _ = self.context.engine.messages.declineUrlAuth(url: url).start()
                            self.webView.sendEvent(name: "oauth_result_failed", data: nil)
                            
                            HapticFeedback().error()
                        }
                    })
                    dismissImpl = { [weak controller] in
                        controller?.dismissAnimated()
                    }
                    if let navigationController = self.getNavigationController() {
                        navigationController.pushViewController(controller)
                    }
                })
            } else {
                self.webView.sendEvent(name: "oauth_supported", data: nil)
            }
        default:
            break
        }
    }
    
    private func handleContentRequest(_ message: WKScriptMessage) {
        if self.relayHeadless {
            self.relayNote("the page tried to save a file (refused offscreen)")
            return
        }
        guard let string = message.body as? String else {
            return
        }
        guard let data = Data(base64Encoded: string, options: [.ignoreUnknownCharacters]) else {
            return
        }
        guard let url = URL(string: self._state.url) else {
            return
        }
        let path = NSTemporaryDirectory() + NSUUID().uuidString
        let _ = try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        
        let fileName: String
        if !url.lastPathComponent.isEmpty {
            fileName = url.lastPathComponent
        } else {
            fileName = "default"
        }
        
        let tempFile = EngineTempBox.shared.file(path: path, fileName: fileName)
        let fileUrl = URL(fileURLWithPath: tempFile.path)
        
        let controller = legacyICloudFilePicker(theme: self.presentationData.theme, mode: .export, url: fileUrl, documentTypes: [], forceDarkTheme: false, dismissed: {}, completion: { _ in
            
        })
        self.present(controller, nil)
    }
    
    func updatePresentationData(_ presentationData: PresentationData) {
        self.presentationData = presentationData
        if #available(iOS 15.0, *) {
            self.relayUpdateEdgeColor()
        }
        if let (size, insets, fullInsets, safeInsets) = self.validLayout {
            self.updateLayout(size: size, insets: insets, fullInsets: fullInsets, safeInsets: safeInsets, transition: .immediate)
        }
    }
        
    var currentFontState = BrowserPresentationState.FontState(size: 100, isSerif: false)
    func updateFontState(_ state: BrowserPresentationState.FontState) {
        self.updateFontState(state, force: false)
    }
    
    func updateFontState(_ state: BrowserPresentationState.FontState, force: Bool) {
        self.currentFontState = state
        
        let fontFamily = state.isSerif ? "'Georgia, serif'" : "null"
        let textSizeAdjust = state.size != 100 ? "'\(state.size)%'" : "null"
        let js = "\(setupFontFunctions) setTelegramFontOverrides(\(fontFamily), \(textSizeAdjust))";
        self.webView.evaluateJavaScript(js) { _, _ in }
    }
    
    func toggleInstantView(_ enabled: Bool) {
        if enabled {
            if let instantPage = self.instantPage {
                self.pushContent(.instantPage(webPage: instantPage, anchor: nil, sourceLocation: InstantPageSourceLocation(userLocation: .other, peerType: .channel), preloadedResources: self.instantPageResources), self)
            } else if let readability = self.readability {
                readability.webView.frame = self.webView.frame
                self.addSubview(readability.webView)
                
                var collapsedFrame = readability.webView.frame
                collapsedFrame.size.height = 0.0
                readability.webView.clipsToBounds = true
                readability.webView.layer.animateFrame(from: collapsedFrame, to: readability.webView.frame, duration: 0.3)
            }
        } else if let readability = self.readability {
            var collapsedFrame = readability.webView.frame
            collapsedFrame.size.height = 0.0
            readability.webView.layer.animateFrame(from: readability.webView.frame, to: collapsedFrame, duration: 0.3, removeOnCompletion: false, completion: { _ in
                readability.webView.removeFromSuperview()
                readability.webView.layer.removeAllAnimations()
            })
        }
    }
    
    private var didSetupSearch = false
    private func setupSearch(completion: @escaping () -> Void) {
        guard !self.didSetupSearch else {
            completion()
            return
        }
                
        let bundle = getAppBundle()
        guard let scriptPath = bundle.path(forResource: "UIWebViewSearch", ofType: "js") else {
            return
        }
        guard let scriptData = try? Data(contentsOf: URL(fileURLWithPath: scriptPath)) else {
            return
        }
        guard let script = String(data: scriptData, encoding: .utf8) else {
            return
        }
        self.didSetupSearch = true
        self.webView.evaluateJavaScript(script, completionHandler: { _, error in
            if error != nil {
                print()
            }
            completion()
        })
    }
    
    private var findSession: Any?
    private var previousQuery: String?
    func setSearch(_ query: String?, completion: ((Int) -> Void)?) {
        guard self.previousQuery != query else {
            return
        }
        
        if #available(iOS 16.0, *), !"".isEmpty {
            if let query {
                var findSession: UIFindSession?
                if let current = self.findSession as? UIFindSession {
                    findSession = current
                } else {
                    self.webView.isFindInteractionEnabled = true

                    if let findInteraction = self.webView.findInteraction, let webView = self.webView as? UIFindInteractionDelegate, let session = webView.findInteraction(findInteraction, sessionFor: self.webView) {
//                        session.setValue(findInteraction, forKey: "_parentInteraction")
//                        findInteraction.setValue(session, forKey: "_activeFindSession")
                        findSession = session
                        self.findSession = session
                        
                        webView.findInteraction?(findInteraction, didBegin: session)
                    }
                }
                if let findSession {
                    findSession.performSearch(query: query, options: BrowserSearchOptions())
                    self.webView.findInteraction?.updateResultCount()
                    completion?(findSession.resultCount)
                }
            } else {
                if let findInteraction = self.webView.findInteraction, let webView = self.webView as? UIFindInteractionDelegate, let session = self.findSession as? UIFindSession {
                    webView.findInteraction?(findInteraction, didEnd: session)
                    self.findSession = nil
                    self.webView.isFindInteractionEnabled = false
                }
            }
        } else {
            self.setupSearch { [weak self] in
                if let query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let js = "uiWebview_HighlightAllOccurencesOfString('\(query)')"
                    self?.webView.evaluateJavaScript(js, completionHandler: { [weak self] _, _ in
                        let js = "uiWebview_SearchResultCount"
                        self?.webView.evaluateJavaScript(js, completionHandler: { [weak self] result, _ in
                            if let result = result as? NSNumber {
                                self?.searchResultsCount = result.intValue
                                completion?(result.intValue)
                            } else {
                                completion?(0)
                            }
                        })
                    })
                } else {
                    let js = "uiWebview_RemoveAllHighlights()"
                    self?.webView.evaluateJavaScript(js, completionHandler: nil)
                    
                    self?.currentSearchResult = 0
                    self?.searchResultsCount = 0
                    completion?(0)
                }
            }
        }
        
        self.previousQuery = query
    }
    
    private var currentSearchResult: Int = 0
    private var searchResultsCount: Int = 0
    
    func scrollToPreviousSearchResult(completion: ((Int, Int) -> Void)?) {
        if #available(iOS 16.0, *), !"".isEmpty {
            if let session = self.findSession as? UIFindSession {
                session.highlightNextResult(in: .backward)
                completion?(session.highlightedResultIndex, session.resultCount)
            }
        } else {
            let searchResultsCount = self.searchResultsCount
            var index = self.currentSearchResult - 1
            if index < 0 {
                index = searchResultsCount - 1
            }
            self.currentSearchResult = index
            
            let js = "uiWebview_ScrollTo('\(searchResultsCount - index - 1)')"
            self.webView.evaluateJavaScript(js, completionHandler: { _, _ in
                completion?(index, searchResultsCount)
            })
        }
    }
    
    func scrollToNextSearchResult(completion: ((Int, Int) -> Void)?) {
        if #available(iOS 16.0, *), !"".isEmpty {
            if let session = self.findSession as? UIFindSession {
                session.highlightNextResult(in: .forward)
                completion?(session.highlightedResultIndex, session.resultCount)
            }
        } else {
            let searchResultsCount = self.searchResultsCount
            var index = self.currentSearchResult + 1
            if index >= searchResultsCount {
                index = 0
            }
            self.currentSearchResult = index
            
            let js = "uiWebview_ScrollTo('\(searchResultsCount - index - 1)')"
            self.webView.evaluateJavaScript(js, completionHandler: { _, _ in
                completion?(index, searchResultsCount)
            })
        }
    }
    
    func stop() {
        self.webView.stopLoading()
    }
    
    func reload() {
        self.webView.reload()
    }
    
    func navigateBack() {
        self.webView.goBack()
    }
    
    func navigateForward() {
        self.webView.goForward()
    }
    
    func navigateTo(historyItem: BrowserContentState.HistoryItem) {
        if let webItem = historyItem.webItem {
            self.webView.go(to: webItem)
        }
    }
    
    func navigateTo(address: String) {
        let finalUrl = explicitUrl(address)
        guard let url = URL(string: finalUrl) else {
            return
        }
        self.webView.load(URLRequest(url: url))
    }
    
    func scrollToTop() {
        self.webView.scrollView.setContentOffset(CGPoint(x: 0.0, y: -self.webView.scrollView.contentInset.top), animated: true)
    }
    
    private var validLayout: (CGSize, UIEdgeInsets, UIEdgeInsets, UIEdgeInsets)?
    /// Relay: the height of the bottom accessory under the page (docs/relay-browser-v2.md, D3), set before each layout.
    var relayAccessoryHeight: CGFloat = 0.0
    /// Relay: Relay's glass bottom bar is over the page (set before each layout).
    var relayBottomChrome = false {
        didSet {
            if self.relayBottomChrome != oldValue {
                self.relayUpdateEdgeColor()
            }
        }
    }
    private var relayUnderPageObservation: NSKeyValueObservation?

    /// Relay (rc-4 OTTE-017): what the page pins to the bottom of its viewport, in window coordinates, as last measured
    /// (`PageBottomBar`), and for which page. The floating otter keeps above it.
    private var relayPageBottomBars: (url: String, rects: [CGRect])?
    private var relayPageBottomBarsMeasuredAt: Double = 0.0
    private var relayPageBottomBarsMeasuring = false

    /// The page's bottom-pinned bars in window coordinates (the last measurement of this page), and a new measurement
    /// at most every 0.4 s: the otter asks four times a second while it is up, and the bars move as the browser's bar
    /// collapses or the page changes them.
    func relayPageBottomBarFrames() -> [CGRect] {
        let url = self.webView.url?.absoluteString ?? ""
        guard !url.isEmpty, url != "about:blank", !self.webView.alpha.isZero, self.webView.window != nil else {
            self.relayPageBottomBars = nil
            return []
        }
        let now = CACurrentMediaTime()
        if !self.relayPageBottomBarsMeasuring, now - self.relayPageBottomBarsMeasuredAt > 0.4 {
            self.relayPageBottomBarsMeasuring = true
            self.relayPageBottomBarsMeasuredAt = now
            self.webView.evaluateJavaScript(PageBottomBar.script, in: nil, in: .defaultClient, completionHandler: { [weak self] result in
                guard let self else {
                    return
                }
                self.relayPageBottomBarsMeasuring = false
                guard case let .success(value) = result, self.webView.window != nil, (self.webView.url?.absoluteString ?? "") == url else {
                    self.relayPageBottomBars = nil
                    return
                }
                // Document CSS px → the web view's content (page zoom) → the window. A fixed bar stays where it is on
                // screen while the page scrolls, so the window frame is what is kept.
                let scrollView = self.webView.scrollView
                let zoom = scrollView.zoomScale
                let frames = PageBottomBar.rects(from: value).map { rect -> CGRect in
                    let content = CGRect(x: rect.minX * zoom, y: rect.minY * zoom, width: rect.width * zoom, height: rect.height * zoom)
                    return scrollView.convert(content, to: nil)
                }
                self.relayPageBottomBars = (url, frames)
            })
        }
        if let bars = self.relayPageBottomBars, bars.url == url {
            return bars.rects
        }
        return []
    }

    /// Relay (BROW-080): under Relay's glass bar the page draws on past the web view (its scroll view does not clip),
    /// but not down to the screen's edge, and this view's theme colour showed below it: a black strip under a light
    /// page at night, a white one under a dark page by day. With Relay's bar this view takes the colour WebKit shows
    /// past the page's edge, once the page is on screen (the theme's while a page loads: no flash).
    func relayUpdateEdgeColor() {
        var color = self.presentationData.theme.list.plainBackgroundColor
        if self.relayBottomChrome, !self.webView.alpha.isZero, let url = self.webView.url?.absoluteString, !url.isEmpty, url != "about:blank" {
            if #available(iOS 15.0, *), let page = self.webView.underPageBackgroundColor {
                color = page
            }
        }
        if self.backgroundColor != color {
            self.backgroundColor = color
        }
    }

    func updateLayout(size: CGSize, insets: UIEdgeInsets, fullInsets: UIEdgeInsets, safeInsets: UIEdgeInsets, transition: ComponentTransition) {
        self.validLayout = (size, insets, fullInsets, safeInsets)
        
        self.previousScrollingOffset = ScrollingOffsetState(value: self.webView.scrollView.contentOffset.y, isDraggingOrDecelerating: self.webView.scrollView.isDragging || self.webView.scrollView.isDecelerating)
        
        let currentBounds = self.webView.scrollView.bounds
        let offsetToBottomEdge = max(0.0, self.webView.scrollView.contentSize.height - currentBounds.maxY)
        var bottomInset = insets.bottom
        if offsetToBottomEdge < 128.0 {
            bottomInset = fullInsets.bottom
        }
        
        let webViewFrame = CGRect(origin: CGPoint(x: insets.left, y: insets.top), size: CGSize(width: size.width - insets.left - insets.right, height: size.height - insets.top - bottomInset))
        var refresh = false
        if self.webView.frame.width > 0 && webViewFrame.width != self.webView.frame.width {
            refresh = true
        }
        transition.setFrame(view: self.webView, frame: webViewFrame)
        self.relayLayoutCloudStrip()
        
        if refresh {
            self.webView.reloadInputViews()
        }
        
        // RELAY: with the agent dock under the page the web view ends above it, clear of the home indicator.
        self.webView.customBottomInset = BrowserChromeInsets.customBottomInset(safeBottom: safeInsets.bottom, insets: insets.bottom, full: fullInsets.bottom, accessory: self.relayAccessoryHeight)
//        self.webView.scrollView.verticalScrollIndicatorInsets = UIEdgeInsets(top: 0.0, left: -insets.left, bottom: 0.0, right: -insets.right)
//        self.webView.scrollView.horizontalScrollIndicatorInsets = UIEdgeInsets(top: 0.0, left: -insets.left, bottom: 0.0, right: -insets.right)
        
        if let error = self.currentError {
            let errorSize = self.errorView.update(
                transition: .immediate,
                component: AnyComponent(
                    ErrorComponent(
                        theme: self.presentationData.theme,
                        title: self.presentationData.strings.Browser_ErrorTitle,
                        text: error.localizedDescription,
                        insets: insets,
                        lottieSettings: self.context.lottieRenderingSettings
                    )
                ),
                environment: {},
                containerSize: CGSize(width: size.width, height: size.height)
            )
            if self.errorView.superview == nil {
                self.addSubview(self.errorView)
                self.errorView.layer.animateAlpha(from: 0.0, to: 1.0, duration: 0.25)
            }
            self.errorView.frame = CGRect(origin: CGPoint(x: floorToScreenPixels((size.width - errorSize.width) / 2.0), y: insets.top + floorToScreenPixels((size.height - insets.top - insets.bottom - errorSize.height) / 2.0)), size: errorSize)
        } else if self.errorView.superview != nil {
            self.errorView.removeFromSuperview()
        }
    }
    
    private func updateState(_ f: (BrowserContentState) -> BrowserContentState) {
        let updated = f(self._state)
        self._state = updated
        self.statePromise.set(.single(self._state))
    }
    
    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey : Any]?, context: UnsafeMutableRawPointer?) {
        if keyPath == "title" {
            self.updateState { $0.withUpdatedTitle(self.webView.title ?? "") }
        } else if keyPath == "URL" {
            if let url = self.webView.url {
                self.updateState { $0.withUpdatedUrl(url.absoluteString) }
            }
            self.didSetupSearch = false
        }  else if keyPath == "estimatedProgress" {
            if self.webView.estimatedProgress >= 0.1 && self.webView.alpha.isZero {
                self.webView.alpha = 1.0
                self.webView.layer.animateAlpha(from: 0.0, to: 1.0, duration: 0.2)
                self.relayUpdateEdgeColor()
            }
            self.updateState { $0.withUpdatedEstimatedProgress(self.webView.estimatedProgress) }
        } else if keyPath == "canGoBack" {
            self.updateState { $0.withUpdatedCanGoBack(self.webView.canGoBack) }
        } else if keyPath == "canGoForward" {
            self.updateState { $0.withUpdatedCanGoForward(self.webView.canGoForward) }
        } else if keyPath == "hasOnlySecureContent" {
            self.updateState { $0.withUpdatedIsSecure(self.webView.hasOnlySecureContent) }
        }
    }
    
    private struct ScrollingOffsetState: Equatable {
        var value: CGFloat
        var isDraggingOrDecelerating: Bool
    }
    
    private var previousScrollingOffset: ScrollingOffsetState?
    
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        self.updateScrollingOffset(isReset: false, transition: .immediate)
    }
    
    private func snapScrollingOffsetToInsets() {
        let transition = ComponentTransition(animation: .curve(duration: 0.4, curve: .spring))
        self.updateScrollingOffset(isReset: false, transition: transition)
    }
    
    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            self.snapScrollingOffsetToInsets()
            
            if self.ignoreUpdatesUntilScrollingStopped {
                self.ignoreUpdatesUntilScrollingStopped = false
            }
        }
    }
    
    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        self.snapScrollingOffsetToInsets()
        
        if self.ignoreUpdatesUntilScrollingStopped {
            self.ignoreUpdatesUntilScrollingStopped = false
        }
    }
    
    private func updateScrollingOffset(isReset: Bool, transition: ComponentTransition) {
        guard !self.ignoreUpdatesUntilScrollingStopped else {
            return
        }
        let scrollView = self.webView.scrollView
        let isInteracting = scrollView.isDragging || scrollView.isDecelerating
        if let previousScrollingOffsetValue = self.previousScrollingOffset {
            let currentBounds = scrollView.bounds
            let offsetToTopEdge = max(0.0, currentBounds.minY - 0.0)
            let offsetToBottomEdge = max(0.0, scrollView.contentSize.height - currentBounds.maxY)
            
            let relativeOffset = scrollView.contentOffset.y - previousScrollingOffsetValue.value
            self.onScrollingUpdate(ContentScrollingUpdate(
                relativeOffset: relativeOffset,
                absoluteOffsetToTopEdge: offsetToTopEdge,
                absoluteOffsetToBottomEdge: offsetToBottomEdge,
                isReset: isReset,
                isInteracting: isInteracting,
                transition: transition
            ))
        }
        self.previousScrollingOffset = ScrollingOffsetState(value: scrollView.contentOffset.y, isDraggingOrDecelerating: isInteracting)
        
        var readingProgress: CGFloat = 0.0
        if !scrollView.contentSize.height.isZero {
            let value = (scrollView.contentOffset.y + scrollView.contentInset.top) / (scrollView.contentSize.height - scrollView.bounds.size.height + scrollView.contentInset.top)
            readingProgress = max(0.0, min(1.0, value))
        }
        self.updateState {
            $0.withUpdatedReadingProgress(readingProgress)
        }
    }
    
    private var ignoreUpdatesUntilScrollingStopped = false
    func resetScrolling() {
        self.updateScrollingOffset(isReset: true, transition: .spring(duration: 0.4))
        if self.webView.scrollView.isDecelerating {
            self.ignoreUpdatesUntilScrollingStopped = true
        }
    }

    private func updatePendingMainFrameUrl(for navigationAction: WKNavigationAction) {
        guard navigationAction.targetFrame?.isMainFrame == true, let url = navigationAction.request.url, let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
            return
        }
        self.pendingMainFrameUrl = url
    }
        
    @available(iOS 13.0, *)
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, preferences: WKWebpagePreferences, decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        if #available(iOS 14.5, *), navigationAction.shouldPerformDownload {
            if navigationAction.request.url?.scheme == "blob" {
                decisionHandler(.allow, preferences)
            } else {
                self.presentDownloadConfirmation(fileName: navigationAction.request.mainDocumentURL?.lastPathComponent ?? "file", proceed: { download in
                    if download {
                        decisionHandler(.download, preferences)
                    } else {
                        decisionHandler(.cancel, preferences)
                    }
                })
            }
        } else if self.relayCloudLeaseBlocks(navigationAction) {
            // Relay: the cloud browser holds this site (RelayBrowserCloudLease.swift): the page waits for Use here.
            decisionHandler(.cancel, preferences)
        } else {
            if let url = navigationAction.request.url?.absoluteString {
                if self.relayHeadless, (navigationAction.targetFrame == nil || navigationAction.targetFrame?.isMainFrame == true), isTelegramMeLink(url) || url.hasPrefix("tg://") || !["http", "https", "tonsite", "about", "blob", "data"].contains(navigationAction.request.url?.scheme?.lowercased() ?? "") {
                    self.relayNote("a link to \(url.prefix(120)) was not followed (it leaves the browser)")
                    decisionHandler(.cancel, preferences)
                } else if (navigationAction.targetFrame == nil || navigationAction.targetFrame?.isMainFrame == true) && (isTelegramMeLink(url) || url.hasPrefix("tg://")) && !url.contains("/auth/push?") && !self._state.url.contains("/auth/push?") {
                    decisionHandler(.cancel, preferences)
                    if !url.contains("domain=oauth") {
                        self.minimize()
                    }
                    self.openAppUrl(url)
                } else {
                    if let scheme = navigationAction.request.url?.scheme?.lowercased(), !["http", "https", "tonsite", "about"].contains(scheme) {
                        decisionHandler(.cancel, preferences)
                        if ["facetime"].contains(scheme) {
                            return
                        }
                        // Relay (owner, 2026-12-21: «не выкидывало в натив»): a page that sends itself to an app
                        // (`youtube://`, `instagram://`, an «open in the app» redirect) stays in the browser; only
                        // the person's own tap on such a link (or a mail, phone or message link) leaves it.
                        if !RelayBrowserStay.mayLeave(scheme: scheme, userInitiated: RelayBrowserStay.isUserInitiated(navigationAction)) {
                            Logger.shared.log("Browser", "a page's redirect to \(scheme): was not followed (stays in the browser)")
                            return
                        }
                        self.context.sharedContext.openExternalUrl(context: self.context, urlContext: .generic, url: url, forceExternal: true, presentationData: self.presentationData, navigationController: nil, dismissInput: {})
                    } else {
                        self.updatePendingMainFrameUrl(for: navigationAction)
                        // Relay: an address another app claims (a universal link: youtube.com, instagram.com, …)
                        // opens here, not in that app (WebKit's "allow without trying app link", as Safari's
                        // and Chrome's own tabs do).
                        decisionHandler(RelayBrowserStay.allowHere, preferences)
                    }
                }
            } else {
                self.updatePendingMainFrameUrl(for: navigationAction)
                decisionHandler(.allow, preferences)
            }
        }
    }
    
    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.canShowMIMEType || navigationResponse.response.url?.scheme == "tonsite" {
            decisionHandler(.allow)
        } else if #available(iOS 14.5, *) {
            if navigationResponse.response.suggestedFilename?.lowercased().hasSuffix(".pkpass") == true {
                if self.relayHeadless {
                    self.relayNote("a Wallet pass was not added (offscreen)")
                    decisionHandler(.cancel)
                    return
                }
                decisionHandler(.download)
            } else {
                if let url = navigationResponse.response.url, url.scheme == "blob" {
                    decisionHandler(.cancel)
                    if self.relayHeadless {
                        self.relayNote("a file the page made was not saved (offscreen)")
                        return
                    }
                    self.requestBlobSaveToFiles(url: url)
                } else {
                    self.presentDownloadConfirmation(fileName: navigationResponse.response.suggestedFilename ?? "file", proceed: { download in
                        if download {
                            decisionHandler(.download)
                        } else {
                            decisionHandler(.cancel)
                        }
                    })
                }
            }
        } else {
            decisionHandler(.cancel)
        }
    }
    
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = navigationAction.request.url?.absoluteString {
            if (navigationAction.targetFrame == nil || navigationAction.targetFrame?.isMainFrame == true) && (isTelegramMeLink(url) || isTelegraPhLink(url) || url.hasPrefix("tg://")) {
                decisionHandler(.cancel)
                if self.relayHeadless {
                    self.relayNote("a link to \(url.prefix(120)) was not followed (it leaves the browser)")
                    return
                }
                self.minimize()
                self.openAppUrl(url)
            } else {
                self.updatePendingMainFrameUrl(for: navigationAction)
                decisionHandler(RelayBrowserStay.allowHere)
            }
        } else {
            self.updatePendingMainFrameUrl(for: navigationAction)
            decisionHandler(.allow)
        }
    }

    private var downloadArguments: (String, String)?
    private var downloadController: (AlertController, (Int64, Int64) -> Void)?
    private var downloadProgressObserver: Any?
    
    @available(iOS 14.5, *)
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }
    
    @available(iOS 14.5, *)
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }
        
    @available(iOS 14.5, *)
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let path = NSTemporaryDirectory() + NSUUID().uuidString
        self.downloadArguments = (path, suggestedFilename)
        completionHandler(URL(fileURLWithPath: path))
        
        let downloadController = progressAlertController(sharedContext: self.context.sharedContext, title: "", cancel: { [weak download] in
            download?.cancel()
        })
        self.downloadController = downloadController
        self.present(downloadController.0, nil)
        downloadController.1(download.progress.completedUnitCount, download.progress.totalUnitCount)
        
        self.downloadProgressObserver = download.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            if let (_, update) = self?.downloadController {
                update(progress.completedUnitCount, progress.totalUnitCount)
            }
        }
    }
    
    @available(iOS 14.5, *)
    func downloadDidFinish(_ download: WKDownload) {
        if let (controller, _ ) = self.downloadController {
            controller.dismissAnimated()
            self.downloadController = nil
        }
        
        if let (path, fileName) = self.downloadArguments {
            let tempFile = EngineTempBox.shared.file(path: path, fileName: fileName)
            let url = URL(fileURLWithPath: tempFile.path)
            
            if fileName.hasSuffix(".pkpass") {
                if let data = try? Data(contentsOf: url), let pass = try? PKPass(data: data) {
                    let passLibrary = PKPassLibrary()
                    if passLibrary.containsPass(pass) {
                        let alertController = textAlertController(context: self.context, updatedPresentationData: nil, title: nil, text: self.presentationData.strings.WebBrowser_PassExistsError, actions: [TextAlertAction(type: .genericAction, title: self.presentationData.strings.Common_OK, action: {})])
                        self.present(alertController, nil)
                    } else if let controller = PKAddPassesViewController(pass: pass) {
                        self.getNavigationController()?.view.window?.rootViewController?.present(controller, animated: true)
                    }
                }
            } else {
                let controller = legacyICloudFilePicker(theme: self.presentationData.theme, mode: .export, url: url, documentTypes: [], forceDarkTheme: false, dismissed: {}, completion: { _ in
                    let _ = tempFile
                })
                self.present(controller, nil)
            }
            
            self.downloadArguments = nil
            self.downloadProgressObserver = nil
        }
    }
    
    @available(iOS 14.5, *)
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        self.downloadArguments = nil
        self.downloadProgressObserver = nil
    }
        
    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard [NSURLAuthenticationMethodDefault, NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest].contains(challenge.protectionSpace.authenticationMethod) else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let topLevelUrl = self.pendingMainFrameUrl ?? webView.url
        guard browserHTTPAuthChallengeMatchesTopLevelOrigin(topLevelUrl: topLevelUrl, protectionSpace: challenge.protectionSpace) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        var completed = false
        let host = challenge.protectionSpace.host
        // Relay: while the sign-in dialog waits for the person, the agent's load cannot finish; it reads this to
        // stop waiting and say so (docs/relay-agent-browser.md, "HTTP sign-in").
        self.relayPendingHTTPAuthHost = host
        
        let authController = authController(
            sharedContext: self.context.sharedContext,
            updatedPresentationData: nil,
            title: self.presentationData.strings.WebBrowser_AuthChallenge_Title(host).string,
            text: self.presentationData.strings.WebBrowser_AuthChallenge_Text,
            apply: { [weak self] result in
                if !completed {
                    completed = true
                    self?.relayPendingHTTPAuthHost = nil
                    if let (login, password) = result {
                        let credential = URLCredential(
                            user: login,
                            password: password,
                            persistence: .permanent
                        )
                        completionHandler(.useCredential, credential)
                    } else {
                        completionHandler(.cancelAuthenticationChallenge, nil)
                    }
                }
            }
        )
        authController.dismissed = { [weak self] byOutsideTap in
            if byOutsideTap {
                if !completed {
                    completed = true
                    self?.relayPendingHTTPAuthHost = nil
                    completionHandler(.cancelAuthenticationChallenge, nil)
                }
            }
        }
        if self.relayHeadless {
            // Shown when the person watches the page (the agent hands it over: the blocker http_auth).
            self.relayNote("an HTTP sign-in dialog for \(host) waits for the person (hand the page over)")
            self.relayDeferredPresentation = { [weak self] in
                self?.present(authController, nil)
            }
            return
        }
        self.present(authController, nil)
    }
    
    /// Relay: the host whose HTTP sign-in dialog (Basic / Digest authentication) waits for the person, if any.
    var relayPendingHTTPAuthHost: String?

    /// Relay Agent Browser offscreen (docs/relay-agent-offscreen.md, "Dialogs a page raises while offscreen"): the
    /// page is the agent's, on the stage, and nobody sees it. Nothing it raises may appear over the person's screen
    /// or leave the app: JS panels are answered at once, downloads, camera, microphone and geolocation refused,
    /// links to other apps (t.me, tg://, other schemes) cancelled, media suspended, and an HTTP sign-in waits
    /// (unshown) until the person watches. Each is told to the agent (`relayTakeDialogs`).
    var relayHeadless = false {
        didSet {
            guard oldValue != self.relayHeadless else {
                return
            }
            self.webView.relayStaged = self.relayHeadless
            if #available(iOS 15.0, *) {
                self.webView.setAllMediaPlaybackSuspended(self.relayHeadless, completionHandler: nil)
            }
            if self.relayHeadless, !self.relayPersonHasPage {
                self.relayInstallAgentPageScript()
            }
            // WebKit reads which delegate methods exist when the delegate is set: the file picker's refusal
            // (`runOpenPanelWith`) exists only while headless, so set the delegate again.
            self.webView.uiDelegate = nil
            self.webView.uiDelegate = self
            if !self.relayHeadless, let deferred = self.relayDeferredPresentation {
                self.relayDeferredPresentation = nil
                deferred()
            }
        }
    }
    /// The agent page script (`relayAgentPageScriptSource`) for this page's documents from now on, once: a window the
    /// page opens shares its controller, so it has it already (with the same key).
    private func relayInstallAgentPageScript() {
        let controller = self.webView.configuration.userContentController
        guard self.relayAgentPageKey(controller) == nil else {
            return
        }
        var denyGeolocation = true
        if #available(iOS 27.0, *) {
            denyGeolocation = false
        }
        let key = self.relaySavedAgentPageKey ?? UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        // The handler stays while the person has the page: the current documents hold it, and a new one would not
        // reach them (and adding a second under the name raises).
        if !BrowserWebContent.relayControllersWithNotes.contains(controller) {
            controller.add(RelayAgentPageNotes(), name: "relayAgentPage")
            BrowserWebContent.relayControllersWithNotes.add(controller)
        }
        controller.addUserScript(WKUserScript(source: relayAgentPageScriptSource(key: key, denyGeolocation: denyGeolocation), injectionTime: .atDocumentStart, forMainFrameOnly: false))
    }

    /// The controllers that have the notes handler (a window a page opens shares its opener's controller).
    private static let relayControllersWithNotes = NSHashTable<WKUserContentController>.weakObjects()

    /// The key of the agent page script in `controller`, if it has the script.
    private func relayAgentPageKey(_ controller: WKUserContentController) -> String? {
        guard let script = controller.userScripts.first(where: { $0.source.hasPrefix(relayAgentPageMarker) }), let start = script.source.range(of: "var key = '") else {
            return nil
        }
        let rest = script.source[start.upperBound...]
        guard let end = rest.firstIndex(of: "'") else {
            return nil
        }
        return String(rest[..<end])
    }
    /// The key while the script is out of the controller (the person has the page), so the documents loaded before
    /// still answer to it.
    private var relaySavedAgentPageKey: String?

    /// Sends the switch to the current documents' frames: refusing (the bot has the page) or not.
    private func relaySendAgentPageSwitch(key: String, refusing: Bool) {
        let call = "window.\(relayAgentPageSwitch) && window.\(relayAgentPageSwitch)('\(key)', \(refusing ? "true" : "false"))"
        self.webView.evaluateJavaScript(call, in: nil, in: .page) { _ in }
        for frame in self.webView.relayAgentFrames {
            self.webView.evaluateJavaScript(call, in: frame, in: .page) { _ in }
        }
    }

    /// Relay: the person has the agent's page (a hand-over, Take over): its share sheet, clipboard, passkeys, payments,
    /// full screen and sound are theirs to use, in the current documents and the ones they load; the refusals come
    /// back when the bot has the page again.
    var relayPersonHasPage = false {
        didSet {
            guard oldValue != self.relayPersonHasPage else {
                return
            }
            let controller = self.webView.configuration.userContentController
            if self.relayPersonHasPage {
                guard let key = self.relayAgentPageKey(controller) else {
                    return
                }
                self.relaySavedAgentPageKey = key
                self.relaySendAgentPageSwitch(key: key, refusing: false)
                self.relayRemoveAgentPageScript(controller, keepNotes: true)
            } else if let key = self.relaySavedAgentPageKey {
                self.relayInstallAgentPageScript()
                self.relaySendAgentPageSwitch(key: key, refusing: true)
            }
        }
    }

    private func relayRemoveAgentPageScript(_ controller: WKUserContentController, keepNotes: Bool) {
        let kept = controller.userScripts.filter { !$0.source.hasPrefix(relayAgentPageMarker) }
        controller.removeAllUserScripts()
        kept.forEach { controller.addUserScript($0) }
        if !keepNotes {
            controller.removeScriptMessageHandler(forName: "relayAgentPage")
            BrowserWebContent.relayControllersWithNotes.remove(controller)
        }
    }

    /// Stop leaves the page to the person (it stays shown as their browser): the current documents stop refusing, and
    /// the ones it loads from now on are ordinary pages.
    func relayReleaseAgentPage() {
        let controller = self.webView.configuration.userContentController
        if let key = self.relayAgentPageKey(controller) ?? self.relaySavedAgentPageKey {
            self.relaySendAgentPageSwitch(key: key, refusing: false)
        }
        self.relaySavedAgentPageKey = nil
        self.relayPersonHasPageWithoutRestore()
        if controller.userScripts.contains(where: { $0.source.hasPrefix(relayAgentPageMarker) }) {
            self.relayRemoveAgentPageScript(controller, keepNotes: false)
        } else if BrowserWebContent.relayControllersWithNotes.contains(controller) {
            controller.removeScriptMessageHandler(forName: "relayAgentPage")
            BrowserWebContent.relayControllersWithNotes.remove(controller)
        }
    }

    /// Clears the person-has-page state without bringing the script back (the page is the person's for good).
    private func relayPersonHasPageWithoutRestore() {
        self.relaySavedAgentPageKey = nil
        if self.relayPersonHasPage {
            self.relayPersonHasPage = false
        }
    }

    /// What the page raised while headless, for the agent's next result.
    private var relayDialogs: [String] = []
    /// The HTTP sign-in dialog, built and waiting for the person to watch.
    private var relayDeferredPresentation: (() -> Void)?
    /// Relay: a page opened by this page (`window.open`, `target=_blank`) while headless: the app puts its screen on
    /// the stage over this one and returns its web view (nil: the popup is not opened).
    var relayOpenOffscreen: ((String, WKWebViewConfiguration) -> WKWebView?)?

    func relayNote(_ line: String, once: Bool = false) {
        if once, self.relayDialogs.contains(line) {
            return
        }
        self.relayDialogs.append(String(line.prefix(300)))
        if self.relayDialogs.count > 20 {
            self.relayDialogs.removeFirst(self.relayDialogs.count - 20)
        }
    }

    /// The agent's page closes: loading and media stop now; the page itself ends when the web view is released (the
    /// app keeps no other reference). Not a navigation to about:blank: measured on a popup's web view, that
    /// navigation never finished, and WebKit kept the web view, and with it the page, alive while it waited.
    func relayTearDown() {
        self.relayDeferredPresentation = nil
        self.webView.stopLoading()
        if #available(iOS 15.0, *) {
            self.webView.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        }
    }

    /// The lines noted since the last call (the agent's result carries them once).
    func relayTakeDialogs() -> [String] {
        let lines = self.relayDialogs
        self.relayDialogs.removeAll()
        return lines
    }

    private let isLoaded = ValuePromise<Bool>(false)
    private var instantPageDisposable = MetaDisposable()
    private var instantPage: TelegramMediaWebpage?
    private var instantPageResources: [Any]?
    
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        self.pendingMainFrameUrl = nil
        if let _ = self.currentError {
            self.currentError = nil
            if let (size, insets, fullInsets, safeInsets) = self.validLayout {
                self.updateLayout(size: size, insets: insets, fullInsets: fullInsets, safeInsets: safeInsets, transition: .immediate)
            }
        }
        self.updateFontState(self.currentFontState, force: true)
        
        self.readability = nil
        self.instantPage = nil
        self.instantPageResources = nil
        self.isLoaded.set(false)
    }
    
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        self.updateState {$0
            .withUpdatedBackList(webView.backForwardList.backList.map { BrowserContentState.HistoryItem(webItem: $0) })
            .withUpdatedForwardList(webView.backForwardList.forwardList.map { BrowserContentState.HistoryItem(webItem: $0) })
        }
        self.parseFavicon()
        
        self.isLoaded.set(true)
    }
    
    func releaseInstantView() {
        self.instantPageDisposable.set(nil)
    }
        
    func requestInstantView() {
        guard self.readability == nil else {
            return
        }
        
        self.instantPageDisposable.set(
            (self.isLoaded.get()
            |> filter { $0 }
            |> take(1)
            |> deliverOnMainQueue).start(next: { [weak self] _ in
                guard let self else {
                    return
                }
                guard let url = URL(string: self._state.url) else {
                    return
                }
                
                if #available(iOS 14.5, *) {
                    self.webView.createWebArchiveData { [weak self] result in
                        guard let self, case let .success(data) = result else {
                            return
                        }
                        let readability = Readability(url: url, archiveData: data, completionHandler: { [weak self] result, error in
                            guard let self else {
                                return
                            }
                            if let (webPage, resources) = result {
                                self.updateState {$0
                                    .withUpdatedHasInstantView(true)
                                }
                                self.instantPage = webPage
                                self.instantPageResources = resources
                                let _ = (updatedRemoteWebpage(postbox: self.context.account.postbox, network: self.context.account.network, accountPeerId: self.context.account.peerId, webPage: WebpageReference(TelegramMediaWebpage(webpageId: EngineMedia.Id(namespace: 0, id: 0), content: .Loaded(TelegramMediaWebpageLoadedContent(url: self._state.url, displayUrl: "", hash: 0, type: nil, websiteName: nil, title: nil, text: nil, embedUrl: nil, embedType: nil, embedSize: nil, duration: nil, author: nil, isMediaLargeByDefault: nil, imageIsVideoCover: false, image: nil, file: nil, story: nil, attributes: [], instantPage: nil)))))
                                |> deliverOnMainQueue).start(next: { [weak self] webPage in
                                    guard let self, let webPage, case let .Loaded(result) = webPage.content, let _ = result.instantPage else {
                                        return
                                    }
                                    self.instantPage = webPage
                                })
                            } else {
                                self.instantPage = nil
                                self.instantPageResources = nil
                                self.updateState {$0
                                    .withUpdatedHasInstantView(false)
                                }
                            }
                        })
                        self.readability = readability
                    }
                }
            })
        )
    }
    
    func requestSaveToFiles() {
        self.webView.evaluateJavaScript("document.contentType") { [weak self] result, _ in
            guard let self else {
                return
            }

            guard let contentType = result as? String else {
                return
            }
            if #available(iOS 14.0, *), contentType == "text/html" {
                self.webView.createWebArchiveData { [weak self] result in
                    guard let self, case let .success(data) = result else {
                        return
                    }
                    let path = NSTemporaryDirectory() + NSUUID().uuidString
                    let _ = try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
                    
                    let tempFile = EngineTempBox.shared.file(path: path, fileName: "\(self._state.title).webarchive")
                    let url = URL(fileURLWithPath: tempFile.path)
                    
                    let controller = legacyICloudFilePicker(theme: self.presentationData.theme, mode: .export, url: url, documentTypes: [], forceDarkTheme: false, dismissed: {}, completion: { _ in
                        
                    })
                    self.present(controller, nil)
                }
            } else {
                let s = """
                        var xhr = new XMLHttpRequest();
                        xhr.open('GET', "\(self._state.url)", true);
                        xhr.responseType = 'arraybuffer';
                        xhr.onload = function(e) {
                        if (this.status == 200) {
                        var uInt8Array = new Uint8Array(this.response);
                        var i = uInt8Array.length;
                        var binaryString = new Array(i);
                        while (i--){
                        binaryString[i] = String.fromCharCode(uInt8Array[i]);
                        }
                        var data = binaryString.join('');
                        var base64 = window.btoa(data);
                        
                        window.webkit.messageHandlers.contentInterface.postMessage(base64);
                        }
                        };
                        xhr.send();
                        """
                self.webView.evaluateJavaScript(s)
            }
        }
    }
    
    struct BlobComponents: Codable {
        let mimeType: String
        let size: Int64
        let dataString: String
    }
    
    func requestBlobSaveToFiles(url: URL) {
        guard #available(iOS 14.0, *) else {
            return
        }
        let script = """
                       async function createBlobFromUrl(url) {
                         const response = await fetch(url);
                         const blob = await response.blob();
                         return blob;
                       }
                   
                       function blobToDataURLAsync(blob) {
                         return new Promise((resolve, reject) => {
                           const reader = new FileReader();
                           reader.onload = () => {
                             resolve(reader.result);
                           };
                           reader.onerror = reject;
                           reader.readAsDataURL(blob);
                         });
                       }
                   
                       const url = await createBlobFromUrl(blobUrl)
                       return await blobToDataURLAsync(url)
                   """
        
        self.webView.callAsyncJavaScript(script,
                                    arguments: ["blobUrl": url.absoluteString],
                                    in: nil,
                                    in: WKContentWorld.defaultClient) { result in
            switch result {
            case .success(let dataUrl):
                guard let url = URL(string: dataUrl as! String) else {
                    print("Failed to get data")
                    return
                }
                guard let data = try? Data(contentsOf: url) else {
                    print("Failed to decode data URL")
                    return
                }
                
                print(data)
                // Do anything with the data. It was a pdf on my case.
                //So I used UIDocumentInteractionController to show the pdf
            case .failure(let error):
                print("Failed with: \(error)")
            }
        }
        
//        let urlString = url.absoluteString
//        let s = """
//        function blobToDataURL(blob, callback) {
//            var reader = new FileReader()
//            reader.onload = function(e) {callback(e.target.result.split(",")[1])}
//            reader.readAsDataURL(blob)
//        }
//        async function run() {
//            const url = "\(urlString)"
//            const blob = await fetch(url).then(r => r.blob())
//
//            blobToDataURL(blob, datauri => {
//                const responseObj = {
//                    mimeType: blob.type,
//                    size: blob.size,
//                    dataString: datauri
//                }
//                window.webkit.messageHandlers.jsListener.postMessage(JSON.stringify(responseObj))
//            })
//        }
//        run()
//        """
//        self.webView.evaluateJavaScript(s)
    }
    
    private func handleBlobRequest(_ message: WKScriptMessage) {
        if self.relayHeadless {
            self.relayNote("the page tried to save a file (refused offscreen)")
            return
        }
        guard let jsonString = message.body as? String, let jsonData = jsonString.data(using: .utf8) else {
            return
        }
        
        let decoder = JSONDecoder()
        guard let file = try? decoder.decode(BlobComponents.self, from: jsonData) else {
            return
        }
        guard let data = Data(base64Encoded: file.dataString, options: [.ignoreUnknownCharacters]) else {
            return
        }
        guard let url = URL(string: self._state.url) else {
            return
        }
        let path = NSTemporaryDirectory() + NSUUID().uuidString
        let _ = try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        
        let fileName: String
        if !url.lastPathComponent.isEmpty {
            fileName = url.lastPathComponent
        } else {
            fileName = "default"
        }
        
        let tempFile = EngineTempBox.shared.file(path: path, fileName: fileName)
        let fileUrl = URL(fileURLWithPath: tempFile.path)
        
        let controller = legacyICloudFilePicker(theme: self.presentationData.theme, mode: .export, url: fileUrl, documentTypes: [], forceDarkTheme: false, dismissed: {}, completion: { _ in
            
        })
        self.present(controller, nil)
    }
    
    
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        self.pendingMainFrameUrl = nil
        // Relay: Telegram shows its error page only for an unknown host and a missing file; a server that does not answer,
        // a timeout, no connection or a failed secure connection left the old page on screen as if nothing had happened
        // (QA B7).
        if [-1003, -1100, -1001, -1004, -1005, -1009, -1200, -1201, -1202, -1203, -1204, -1206].contains((error as NSError).code) {
            if let url = (error as NSError).userInfo["NSErrorFailingURLKey"] as? URL, url.absoluteString.hasPrefix("itms-appss:") {
            } else {
                self.currentError = error
            }
        } else {
            self.currentError = nil
        }
        if let (size, insets, fullInsets, safeInsets) = self.validLayout {
            self.updateLayout(size: size, insets: insets, fullInsets: fullInsets, safeInsets: safeInsets, transition: .immediate)
        }
    }
        
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil {
            if let url = navigationAction.request.url?.absoluteString {
                if isTelegramMeLink(url) || isTelegraPhLink(url) || url.hasPrefix("tg://") {
                    if self.relayHeadless {
                        self.relayNote("a link to \(url.prefix(120)) was not opened (it leaves the browser)")
                        return nil
                    }
                    self.minimize()
                    self.openAppUrl(url)
                } else {
                    if self.relayHeadless {
                        // On the stage over this page, with WebKit's configuration and the opener kept.
                        let popup = self.relayOpenOffscreen?(url, configuration)
                        self.relayNote(popup == nil ? "a new window for \(url.prefix(120)) was not opened" : "the page opened a new window (\(url.prefix(120))); your commands now act on it until it closes")
                        return popup
                    }
                    return self.open(url: url, configuration: configuration, new: true)
                }
            }
        }
        return nil
    }
    
    func webViewDidClose(_ webView: WKWebView) {
        Queue.mainQueue().after(0.5, {
            self.close()
        })
    }
    
    @available(iOS 15.0, *)
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        if self.relayHeadless {
            self.relayNote("the page asked for the camera or microphone (refused while offscreen)")
            decisionHandler(.deny)
            return
        }
        decisionHandler(.prompt)
    }

    /// Relay: geolocation while offscreen is refused here on iOS 27+ (the public delegate); below, by the agent page
    /// script (`relayAgentPageScriptSource`).
    @available(iOS 27.0, *)
    func webView(_ webView: WKWebView, requestGeolocationPermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        if self.relayHeadless {
            self.relayNote("the page asked for the location (refused while offscreen)")
            decisionHandler(.deny)
            return
        }
        decisionHandler(.prompt)
    }

    /// Relay: a page whose web content process ended (memory pressure, a crash) is blank until it loads again.
    /// Implementing this turns off WebKit's own reload, so every page is reloaded here as WebKit did, and as WebKit at
    /// most twice in two minutes (a page that keeps crashing stays blank); an agent's page tells the agent
    /// (`page_crashed`).
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        let now = Date()
        self.relayCrashReloads.removeAll { now.timeIntervalSince($0) > 120.0 }
        if self.relayCrashReloads.count < 2 {
            self.relayCrashReloads.append(now)
            self.relayNote("[page_crashed] the page's web content process ended (memory or a crash); it was reloaded")
            webView.reload()
        } else {
            self.relayNote("[page_crashed] the page's web content process ended again (\(self.relayCrashReloads.count + 1) times in two minutes); it was left blank")
        }
    }
    private var relayCrashReloads: [Date] = []

    /// Relay: the file picker of an agent's page on the stage (a click on `<input type=file>`, a script's `click()`)
    /// would show over the person's screen: refused, and the agent is told to hand the page over. Only while headless:
    /// `responds(to:)` hides this method otherwise, so a page the person uses keeps WebKit's own picker. Below iOS 18.4
    /// there is no public way to refuse it (docs/relay-agent-offscreen.md, "Unverified").
    @available(iOS 18.4, *)
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        self.relayNote("[file_input_blocked] the page opened a file picker (not shown: nobody watches this page)")
        completionHandler(nil)
    }

    private static let relayOpenPanelSelector = NSSelectorFromString("webView:runOpenPanelWithParameters:initiatedByFrame:completionHandler:")

    override func responds(to aSelector: Selector!) -> Bool {
        if aSelector == BrowserWebContent.relayOpenPanelSelector {
            return self.relayHeadless && super.responds(to: aSelector)
        }
        return super.responds(to: aSelector)
    }
    
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        if self.relayHeadless {
            self.relayNote("alert: \(message) (answered OK)")
            completionHandler()
            return
        }
        let presentationData = self.context.sharedContext.currentPresentationData.with { $0 }
        var completed = false
        
        let alertController = AlertScreen(
            context: self.context,
            title: nil,
            text: message,
            actions: [
                .init(title: presentationData.strings.Common_OK, type: .default, action: {
                    if !completed {
                        completed = true
                        completionHandler()
                    }
                })
            ]
        )
        alertController.dismissed = { byOutsideTap in
            if byOutsideTap {
                if !completed {
                    completed = true
                    completionHandler()
                }
            }
        }
        self.present(alertController, nil)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        if self.relayHeadless {
            self.relayNote("confirm: \(message) (answered Cancel; hand the page over if the person must decide)")
            completionHandler(false)
            return
        }
        let presentationData = self.context.sharedContext.currentPresentationData.with { $0 }
        var completed = false
        
        let alertController = AlertScreen(
            context: self.context,
            title: nil,
            text: message,
            actions: [
                .init(title: presentationData.strings.Common_Cancel, action: {
                    if !completed {
                        completed = true
                        completionHandler(false)
                    }
                }),
                .init(title: presentationData.strings.Common_OK, type: .default, action: {
                    if !completed {
                        completed = true
                        completionHandler(true)
                    }
                })
            ]
        )
        alertController.dismissed = { byOutsideTap in
            if byOutsideTap {
                if !completed {
                    completed = true
                    completionHandler(false)
                }
            }
        }
        self.present(alertController, nil)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        if self.relayHeadless {
            self.relayNote("prompt: \(prompt) (answered Cancel)")
            completionHandler(nil)
            return
        }
        var completed = false
        let promptController = promptController(
            context: self.context,
            updatedPresentationData: nil,
            text: prompt,
            value: defaultText,
            apply: { value in
                if !completed {
                    completed = true
                    if let value = value {
                        completionHandler(value)
                    } else {
                        completionHandler(nil)
                    }
                }
            },
            dismissed: {
                if !completed {
                    completed = true
                    completionHandler(nil)
                }
            }
        )
        self.present(promptController, nil)
    }
    
    @available(iOS 13.0, *)
    func webView(_ webView: WKWebView, contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo, completionHandler: @escaping (UIContextMenuConfiguration?) -> Void) {
        guard let url = elementInfo.linkURL else {
            completionHandler(nil)
            return
        }
        let presentationData = self.context.sharedContext.currentPresentationData.with { $0 }
        let configuration = UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            return UIMenu(title: "", children: [
                UIAction(title: presentationData.strings.Browser_ContextMenu_Open, image: generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Browser"), color: presentationData.theme.contextMenu.primaryColor), handler: { [weak self] _ in
                    self?.open(url: url.absoluteString, new: false)
                }),
                UIAction(title: presentationData.strings.Browser_ContextMenu_OpenInNewTab, image: generateTintedImage(image: UIImage(bundleImageName: "Instant View/NewTab"), color: presentationData.theme.contextMenu.primaryColor), handler: { [weak self] _ in
                    self?.open(url: url.absoluteString, new: true)
                }),
                UIAction(title: presentationData.strings.Browser_ContextMenu_AddToReadingList, image: generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/ReadingList"), color: presentationData.theme.contextMenu.primaryColor), handler: { _ in
                    let _ = try? SSReadingList.default()?.addItem(with: url, title: nil, previewText: nil)
                }),
                UIAction(title: presentationData.strings.Browser_ContextMenu_CopyLink, image: generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Copy"), color: presentationData.theme.contextMenu.primaryColor), handler: { [weak self] _ in
                    UIPasteboard.general.string = url.absoluteString
                    self?.present(UndoOverlayController(presentationData: presentationData, content: .linkCopied(title: nil, text: presentationData.strings.Conversation_LinkCopied), elevatedLayout: false, animateInAsReplacement: false, action: { _ in return false }), nil)
                }),
                UIAction(title: presentationData.strings.Browser_ContextMenu_Share, image: generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Forward"), color: presentationData.theme.contextMenu.primaryColor), handler: { [weak self] _ in
                    self?.share(url: url.absoluteString)
                })
            ])
        }
        completionHandler(configuration)
    }
    
    private func presentDownloadConfirmation(fileName: String, proceed: @escaping (Bool) -> Void) {
        if self.relayHeadless {
            self.relayNote("a download of \(fileName) was refused (offscreen)")
            proceed(false)
            return
        }
        let presentationData = self.context.sharedContext.currentPresentationData.with { $0 }
        var completed = false
        let alertController = AlertScreen(
            context: self.context,
            title: nil,
            text: presentationData.strings.WebBrowser_Download_Confirmation(fileName).string,
            actions: [
                .init(title: presentationData.strings.Common_Cancel, action: {
                    if !completed {
                        completed = true
                        proceed(false)
                    }
                }),
                .init(title: presentationData.strings.WebBrowser_Download_Download, type: .default, action: {
                    if !completed {
                        completed = true
                        proceed(true)
                    }
                })
            ]
        )
        alertController.dismissed = { byOutsideTap in
            if byOutsideTap {
                if !completed {
                    completed = true
                    proceed(false)
                }
            }
        }
        self.present(alertController, nil)
    }
    
    @discardableResult private func open(url: String, configuration: WKWebViewConfiguration? = nil, new: Bool) -> WKWebView? {
        let subject: BrowserScreen.Subject = .webPage(url: url)
        if new, let navigationController = self.getNavigationController() {
            navigationController._keepModalDismissProgress = true
            self.minimize()
            let controller = BrowserScreen(context: self.context, subject: subject, preferredConfiguration: configuration, openPreviousOnClose: true)
            navigationController._keepModalDismissProgress = true
            navigationController.pushViewController(controller)
            return (controller.node.content.last as? BrowserWebContent)?.webView
        } else {
            self.pushContent(subject, nil)
        }
        return nil
    }
    
    private func share(url: String) {
        let presentationData = self.context.sharedContext.currentPresentationData.with { $0 }
        let shareController = self.context.sharedContext.makeShareController(context: self.context, params: ShareControllerParams(subject: .url(url), actionCompleted: { [weak self] in
            self?.present(UndoOverlayController(presentationData: presentationData, content: .linkCopied(title: nil, text: presentationData.strings.Conversation_LinkCopied), elevatedLayout: false, animateInAsReplacement: false, action: { _ in return false }), nil)
        }))
        self.present(shareController, nil)
    }
    
    private func parseFavicon() {
        let addToRecentsWhenReady = self.addToRecentsWhenReady
        self.addToRecentsWhenReady = false
        
        struct Favicon: Equatable, Hashable {
            let url: String
            let dimensions: PixelDimensions?
            
            func hash(into hasher: inout Hasher) {
                hasher.combine(self.url)
                if let dimensions = self.dimensions {
                    hasher.combine(dimensions.width)
                    hasher.combine(dimensions.height)
                }
            }
        }
        
        let js = """
            (function() {
                var favicons = [];
                var nodeList = document.getElementsByTagName('link');
                for (var i = 0; i < nodeList.length; i++)
                {
                    var rel = nodeList[i].getAttribute('rel') || '';
                    if (
                        rel === 'icon' ||
                        rel === 'shortcut icon' ||
                        rel.indexOf('apple-touch-icon') === 0
                    ) {
                        var node = nodeList[i];
                        favicons.push({
                            url: node.getAttribute('href'),
                            sizes: node.getAttribute('sizes')
                        });
                    }
                }
                return favicons;
            })();
        """
        self.webView.evaluateJavaScript(js, completionHandler: { [weak self] jsResult, _ in
            guard let self, let favicons = jsResult as? [Any] else {
                return
            }
            var result = Set<Favicon>();
            for favicon in favicons {
                if let faviconDict = favicon as? [String: Any], let urlString = faviconDict["url"] as? String {
                    if let url = URL(string: urlString, relativeTo: self.webView.url) {
                        let sizesString = faviconDict["sizes"] as? String;
                        let sizeStrings = sizesString?.components(separatedBy: "x") ?? []
                        if (sizeStrings.count == 2) {
                            let width = Int(sizeStrings[0])
                            let height = Int(sizeStrings[1])
                            let dimensions: PixelDimensions?
                            if let width, let height {
                                dimensions = PixelDimensions(width: Int32(width), height: Int32(height))
                            } else {
                                dimensions = nil
                            }
                            result.insert(Favicon(url: url.absoluteString, dimensions: dimensions))
                        } else {
                            result.insert(Favicon(url: url.absoluteString, dimensions: nil))
                        }
                    }
                }
            }
            
            if result.isEmpty, let webViewUrl = self.webView.url,  let schemeAndHostUrl = URL(string: "/", relativeTo: webViewUrl) {
                let url = schemeAndHostUrl.appendingPathComponent("favicon.ico")
                result.insert(Favicon(url: url.absoluteString, dimensions: nil))
            }
            
            var largestIcon: Favicon? // = result.first(where: { $0.url.lowercased().contains(".svg") })
            if largestIcon == nil {
                largestIcon = result.first
                for icon in result {
                    let maxSize = largestIcon?.dimensions?.width ?? 0
                    if let width = icon.dimensions?.width, width > maxSize {
                        largestIcon = icon
                    }
                }
            }
                                                
            if let favicon = largestIcon {
                self.faviconDisposable.set((fetchFavicon(context: self.context, url: favicon.url, size: CGSize(width: 20.0, height: 20.0))
                |> deliverOnMainQueue).startStrict(next: { [weak self] favicon in
                    guard let self else {
                        return
                    }
                    self.updateState { $0.withUpdatedFavicon(favicon) }
                    
                    if addToRecentsWhenReady {
                        var image: TelegramMediaImage?
                        
                        if let favicon, let imageData = favicon.pngData() {
                            let resource = LocalFileMediaResource(fileId: Int64.random(in: Int64.min ... Int64.max))
                            self.context.engine.resources.storeResourceData(id: EngineMediaResource.Id(resource.id), data: imageData)
                            image = TelegramMediaImage(
                                imageId: EngineMedia.Id(namespace: Namespaces.Media.LocalImage, id: Int64.random(in: Int64.min ... Int64.max)),
                                representations: [
                                    TelegramMediaImageRepresentation(
                                        dimensions: PixelDimensions(width: Int32(favicon.size.width), height: Int32(favicon.size.height)),
                                        resource: resource,
                                        progressiveSizes: [],
                                        immediateThumbnailData: nil,
                                        hasVideo: false,
                                        isPersonal: false
                                    )
                                ],
                                immediateThumbnailData: nil,
                                reference: nil,
                                partialReference: nil,
                                flags: []
                            )
                        }
                        
                        let webPage = TelegramMediaWebpage(webpageId: EngineMedia.Id(namespace: 0, id: 0), content: .Loaded(TelegramMediaWebpageLoadedContent(
                            url: self._state.url,
                            displayUrl: self._state.url,
                            hash: 0,
                            type: "",
                            websiteName: self._state.title,
                            title: self._state.title,
                            text: nil,
                            embedUrl: nil,
                            embedType: nil,
                            embedSize: nil,
                            duration: nil,
                            author: nil,
                            isMediaLargeByDefault: nil,
                            imageIsVideoCover: false,
                            image: image,
                            file: nil,
                            story: nil,
                            attributes: [],
                            instantPage: nil))
                        )
                        
                        let _ = addRecentlyVisitedLink(engine: self.context.engine, webPage: webPage).startStandalone()
                    }
                }))
            }
        })
    }
    
    private var addToRecentsWhenReady = false
    func addToRecentlyVisited() {
        self.addToRecentsWhenReady = true
    }
    
    func makeContentSnapshotView() -> UIView? {
        let configuration = WKSnapshotConfiguration()
        configuration.rect = CGRect(origin: .zero, size: self.webView.frame.size)

        let imageView = UIImageView()
        imageView.frame = CGRect(origin: .zero, size: self.webView.frame.size)
        self.webView.takeSnapshot(with: configuration, completionHandler: { image, _ in
            imageView.image = image
        })
        return imageView
    }
}

private final class ErrorComponent: CombinedComponent {
    let theme: PresentationTheme
    let title: String
    let text: String
    let insets: UIEdgeInsets
  
    let lottieSettings: LottieRenderingSettings

    init(
        theme: PresentationTheme,
        title: String,
        text: String,
        insets: UIEdgeInsets,
        lottieSettings: LottieRenderingSettings
    ) {
        self.theme = theme
        self.title = title
        self.text = text
        self.insets = insets
        self.lottieSettings = lottieSettings
    }
    
    static func ==(lhs: ErrorComponent, rhs: ErrorComponent) -> Bool {
        if lhs.theme !== rhs.theme {
            return false
        }
        if lhs.title != rhs.title {
            return false
        }
        if lhs.text != rhs.text {
            return false
        }
        if lhs.insets != rhs.insets {
            return false
        }
        return true
    }
    
    static var body: Body {
        let background = Child(Rectangle.self)
        let animation = Child(LottieComponent.self)
        let title = Child(MultilineTextComponent.self)
        let text = Child(MultilineTextComponent.self)

        return { context in
            var contentHeight: CGFloat = 0.0
            let animationSize = 148.0
            let animationSpacing: CGFloat = 8.0
            let textSpacing: CGFloat = 8.0
            
            let constrainedWidth = context.availableSize.width - 76.0 - context.component.insets.left - context.component.insets.right
            
            let background = background.update(
                component: Rectangle(color: context.component.theme.list.plainBackgroundColor),
                availableSize: context.availableSize,
                transition: .immediate
            )
            context.add(background
                .position(CGPoint(x: context.availableSize.width / 2.0, y: context.availableSize.height / 2.0))
            )
            
            let animation = animation.update(
                component: LottieComponent(
                    content: LottieComponent.AppBundleContent(name: "ChatListNoResults"),
                    lottieSettings: context.component.lottieSettings
                ),
                environment: {},
                availableSize: CGSize(width: animationSize, height: animationSize),
                transition: .immediate
            )
            contentHeight += animation.size.height + animationSpacing
            
            let title = title.update(
                component: MultilineTextComponent(
                    text: .plain(NSAttributedString(
                        string: context.component.title,
                        font: Font.semibold(17.0),
                        textColor: context.component.theme.list.itemSecondaryTextColor
                    )),
                    horizontalAlignment: .center
                ),
                environment: {},
                availableSize: CGSize(width: constrainedWidth, height: context.availableSize.height),
                transition: .immediate
            )
            contentHeight += title.size.height + textSpacing
            
            let text = text.update(
                component: MultilineTextComponent(
                    text: .plain(NSAttributedString(
                        string: context.component.text,
                        font: Font.regular(15.0),
                        textColor: context.component.theme.list.itemSecondaryTextColor
                    )),
                    horizontalAlignment: .center,
                    maximumNumberOfLines: 0
                ),
                environment: {},
                availableSize: CGSize(width: constrainedWidth, height: context.availableSize.height),
                transition: .immediate
            )
            contentHeight += text.size.height
            
            var originY = floor((context.availableSize.height - contentHeight) / 2.0)
            context.add(animation
                .position(CGPoint(x: context.availableSize.width / 2.0, y: originY + animation.size.height / 2.0))
            )
            originY += animation.size.height + animationSpacing
            
            context.add(title
                .position(CGPoint(x: context.availableSize.width / 2.0, y: originY + title.size.height / 2.0))
            )
            originY += title.size.height + textSpacing
            
            context.add(text
                .position(CGPoint(x: context.availableSize.width / 2.0, y: originY + text.size.height / 2.0))
            )
            
            return context.availableSize
        }
    }
}

let setupFontFunctions = """
(function() {
  const styleId = 'telegram-font-overrides';

  function setTelegramFontOverrides(font, textSizeAdjust) {
    let style = document.getElementById(styleId);

    if (!style) {
      style = document.createElement('style');
      style.id = styleId;
      document.head.appendChild(style);
    }

    let cssRules = '* {';
    if (font !== null) {
        cssRules += `
        font-family: ${font} !important;
        `;
    }
    if (textSizeAdjust !== null) {
        cssRules += `
        -webkit-text-size-adjust: ${textSizeAdjust} !important;
        `;
    }
    cssRules += '}';

    style.innerHTML = cssRules;

    if (font === null && textSizeAdjust === null) {
      style.parentNode.removeChild(style);
    }
  }
  window.setTelegramFontOverrides = setTelegramFontOverrides;
})();
"""

// Relay: WebKit on iPhone opens a video full screen by itself when it starts without `playsinline`, even with
// `allowsInlineMediaPlayback`. Marking videos once they were in the document was too late for one that starts before
// the page inserts it, and missed those in a shadow root. A page's own full screen (`webkitEnterFullscreen`, the
// player's button) still works.
private let videoSource = """
(() => {
  const media = window.HTMLMediaElement && HTMLMediaElement.prototype;
  if (!media) { return; }
  const set = Element.prototype.setAttribute, has = Element.prototype.hasAttribute;
  const inline = (v) => { if (!has.call(v, 'playsinline')) { set.call(v, 'playsinline', ''); } };
  const create = Document.prototype.createElement;
  Document.prototype.createElement = function (name) {
    const element = create.apply(this, arguments);
    if (element instanceof HTMLVideoElement) { inline(element); }
    return element;
  };
  const play = media.play;
  media.play = function () {
    if (this instanceof HTMLVideoElement) { inline(this); }
    return play.apply(this, arguments);
  };
  const search = Element.prototype.querySelectorAll;
  const mark = (node, find) => find.call(node, 'video:not([playsinline])').forEach(inline);
  const watch = (root) => {
    new MutationObserver((changes) => {
      const added = changes.flatMap((change) => [...change.addedNodes]).filter((node) => node instanceof Element);
      if (added.length > 100) { mark(root, root.querySelectorAll); return; }
      added.forEach((node) => {
        if (node instanceof HTMLVideoElement) { inline(node); } else { mark(node, search); }
      });
    }).observe(root, { childList: true, subtree: true });
  };
  watch(document);
  const attach = Element.prototype.attachShadow;
  Element.prototype.attachShadow = function (options) {
    const root = attach.apply(this, arguments);
    watch(root);
    return root;
  };
})();
"""

let setupTouchObservers =
"""
(function() {
    function saveOriginalCssProperties(element) {
        while (element) {
            const computedStyle = window.getComputedStyle(element);
            const propertiesToSave = ['transform', 'top', 'left'];
            
            element._originalProperties = {};

            for (const property of propertiesToSave) {
                element._originalProperties[property] = computedStyle.getPropertyValue(property);
            }
            
            element = element.parentElement;
        }
    }

    function checkForCssChanges(element) {
        while (element) {
            if (!element._originalProperties) return false;
            const computedStyle = window.getComputedStyle(element);
            const modifiedProperties = ['transform', 'top', 'left'];

            for (const property of modifiedProperties) {
                if (computedStyle.getPropertyValue(property) !== element._originalProperties[property]) {
                    return true;
                }
            }
            
            element = element.parentElement;
        }
        
        return false;
    }

    function clearOriginalCssProperties(element) {
        while (element) {
            delete element._originalProperties;
            element = element.parentElement;
        }
    }

    let touchedElement = null;

    document.addEventListener('touchstart', function(event) {
        touchedElement = event.target;
        saveOriginalCssProperties(touchedElement);
    }, { passive: true });

    document.addEventListener('touchmove', function(event) {
        if (checkForCssChanges(touchedElement)) {
            TelegramWebviewProxy.postEvent("cancellingTouch", {})
            console.log('CSS properties changed during touchmove');
        }
    }, { passive: true });

    document.addEventListener('touchend', function() {
        clearOriginalCssProperties(touchedElement);
        touchedElement = null;
    }, { passive: true });
})();
"""

private let eventProxySource = "var TelegramWebviewProxyProto = function() {}; " +
    "TelegramWebviewProxyProto.prototype.postEvent = function(eventName, eventData) { " +
    "window.webkit.messageHandlers.performAction.postMessage({'eventName': eventName, 'eventData': eventData}); " +
    "}; " +
"var TelegramWebviewProxy = new TelegramWebviewProxyProto();"

@available(iOS 16.0, *)
final class BrowserSearchOptions: UITextSearchOptions {
    override var wordMatchMethod: UITextSearchOptions.WordMatchMethod {
        return .contains
    }

    override var stringCompareOptions: NSString.CompareOptions {
        return .caseInsensitive
    }
}

private func findScrollView(view: UIView?) -> UIScrollView? {
    if let view = view {
        if let view = view as? UIScrollView {
            return view
        }
        return findScrollView(view: view.superview)
    } else {
        return nil
    }
}

private extension WKFrameInfo {
    var securityOriginString: String {
        let securityOrigin = self.securityOrigin
        var origin = ""
        origin.append(securityOrigin.protocol)
        origin.append("://")
        origin.append(securityOrigin.host)
        if securityOrigin.port != 0 {
            origin.append(":")
            origin.append("\(securityOrigin.port)")
        }
        return origin
    }
}


/// Relay (owner, 2026-12-21: «есть ссылки в браузере, которые перебрасывают автоматом на нативное приложение … сделай
/// приоритет на наш браузер»): the in-app browser keeps the person in it.
/// - A web address another app claims (a universal link) loads in the browser: WebKit's
///   `_WKNavigationActionPolicyAllowWithoutTryingAppLink` (`WKNavigationActionPolicyAllow + 2`, WKNavigationDelegatePrivate.h),
///   the policy Safari and the other iOS browsers use for their tabs. Plain `.allow` lets WebKit hand a tapped link
///   to the app that claims its domain (YouTube, Instagram, Maps, marketplaces).
/// - A page sending itself to an app scheme (`youtube://`, `fb://`, `intent:`, an App Store link) without the
///   person's tap is not followed; their own tap on it, and mail, phone and message links, still leave.
enum RelayBrowserStay {
    static let allowHere: WKNavigationActionPolicy = WKNavigationActionPolicy(rawValue: WKNavigationActionPolicy.allow.rawValue + 2) ?? .allow

    /// Schemes the person expects to leave the browser even from a page's own script (a «Call» button's
    /// `location = "tel:…"`).
    static let systemSchemes: Set<String> = ["mailto", "tel", "sms", "facetime", "facetime-audio"]

    static func mayLeave(scheme: String, userInitiated: Bool) -> Bool {
        return userInitiated || RelayBrowserStay.systemSchemes.contains(scheme)
    }

    /// The navigation comes from the person's tap (a link, or script run by their tap): WebKit's
    /// `_isUserInitiated`; a link activation counts too.
    static func isUserInitiated(_ action: WKNavigationAction) -> Bool {
        if action.navigationType == .linkActivated {
            return true
        }
        if action.responds(to: NSSelectorFromString("_isUserInitiated")), let value = action.value(forKey: "_isUserInitiated") as? Bool {
            return value
        }
        return false
    }
}
