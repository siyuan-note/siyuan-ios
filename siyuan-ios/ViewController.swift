/*
 * SiYuan - From thought to insight, with agents
 * Copyright (c) 2020-present, b3log.org
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU Affero General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU Affero General Public License for more details.
 *
 * You should have received a copy of the GNU Affero General Public License
 * along with this program.  If not, see <https://www.gnu.org/licenses/>.
 */

import AuthenticationServices
import AVFoundation
import GameController
import Iosk
import PDFKit
import Photos
import PhotosUI
import StoreKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

private enum ScriptMessageName: String {
  case openMarkdownEditor
  case startKernelFast
  case changeStatusBar
  case setClipboard
  case openLink
  case saveExportFile
  case saveExportFileV2
  case purchase
  case print
  case exit
  case sendNotification
  case cancelNotification
  case vibrate
  case openAuthURL
  case finishKeyboardComposition
  case showTextMenu
  case pickPhotos
}

private enum WorkspaceBridgePage: Equatable {
  case mobileEditor
  case desktopEditor
  case signIn
}

class ViewController: UIViewController, WKNavigationDelegate, UIScrollViewDelegate,
  WKScriptMessageHandler, WKScriptMessageHandlerWithReply, UIPrintInteractionControllerDelegate,
  ASWebAuthenticationPresentationContextProviding
{

  static let iapManager = IAPManager.shared
  static let syWebView = WKWebView()
  var printTitle = ""
  var printWebView: WKWebView?
  var keyboardShowed = false
  var keyboardEndFrame: CGRect?
  var isOrientationTransitioning = false
  var isDarkStyle = true
  private var pendingStatusBarAppearance: (color: UIColor, isDark: Bool)?
  private var windowControlInsetsPayload: String?
  private var windowControlLayoutRefreshPending = false
  private var textMenuVisible = false
  private var webEditMenuVisible = false
  private var textMenuRequestGeneration: UInt = 0
  private var textMenuRect = CGRect.zero
  @available(iOS 16.0, *)
  private lazy var textMenuInteraction = UIEditMenuInteraction(delegate: self)
  private var photoPickerReply: ((Any?, String?) -> Void)?
  private var photoPickerRequestID: UUID?
  private var photoPickerTask: Task<Void, Never>?
  private var photoPickerTimeout: DispatchWorkItem?
  @available(iOS 26.0, *)
  private var isWindowedIPad: Bool {
    guard let window = view.window, let scene = window.windowScene,
      traitCollection.userInterfaceIdiom == .pad else {
      return false
    }
    // 在同一屏幕坐标系比较完整矩形，兼容分屏、浮动窗口及外接屏幕。
    let screen = scene.screen.coordinateSpace
    let frame = window.convert(window.bounds, to: screen)
    let bounds = screen.bounds
    return abs(frame.minX - bounds.minX) > 1 || abs(frame.minY - bounds.minY) > 1
      || abs(frame.width - bounds.width) > 1 || abs(frame.height - bounds.height) > 1
  }
  private var webViewLayoutFrame: CGRect {
    // URL.path 会去掉目录末尾的斜杠，同时兼容目录入口和显式页面入口。
    let path = ViewController.syWebView.url?.path ?? ""
    let isMobilePage = path == "/stage/build/mobile" || path.hasPrefix("/stage/build/mobile/")
    var frame = view.safeAreaLayoutGuide.layoutFrame
    if #available(iOS 26.0, *), traitCollection.userInterfaceIdiom == .pad, !isMobilePage {
      // 网页背景覆盖整个窗口，系统控件占位由网页顶部栏内部消化，避免露出原生底色。
      frame = view.bounds
    }
    if isMobilePage {
      // 顶部和左右由原生容器避让安全区，仅将移动页面延伸到屏幕底边。
      frame.size.height = max(0, view.bounds.maxY - frame.minY)
    }
    return frame
  }
  private var oidcAuthSession: ASWebAuthenticationSession?
  private static var pendingWorkspaceURLs: [String] = []
  private static var deliveringWorkspaceURL = false
  private static var workspaceURLFlushRequested = false
  private static var pendingOIDCCallback: String?
  private static var oidcCallbackDelivering = false
  private var bootProgressTask: URLSessionDataTask?
  private var bootProgressMonitorActive = false
  private var kernelBootCompleted = false
  private static var kernelRecoveryInProgress = false
  private var mainPageNavigationStarted = false
  private var mainPageReady = false
  private var storefrontTask: Task<Void, Never>?
  private var storefrontRefreshTask: Task<Void, Never>?
  private var webViewRecoveryScheduled = false
  private var webViewRecoveryGeneration = 0
  private var forceDefaultBootAppearance = false
  private var bootWebView: WKWebView?
  private var mainPageWatchdog: DispatchWorkItem?
  private var mainPageWatchdogGeneration = 0
  private static let mainPageLoadTimeout: TimeInterval = 30
  private var startupFailureView: UIView?
  private var startupStartedAt = Date()
  private var mainPageStartupStage = ""

  required init(coder: NSCoder) {
    super.init(coder: coder)!
    Task {
      await ViewController.iapManager.loadProduct()  // 加载产品信息
      await ViewController.iapManager.handleTransactions()  // 加载内购交易更新
    }
  }

  deinit {
    storefrontTask?.cancel()
    storefrontRefreshTask?.cancel()
    // make sure to remove the observer when this view controller is dismissed/deallocated
    NotificationCenter.default.removeObserver(self)
    bootProgressMonitorActive = false
    bootProgressTask?.cancel()
    mainPageWatchdog?.cancel()
    bootWebView?.stopLoading()
    bootWebView?.navigationDelegate = nil
    bootWebView?.removeFromSuperview()
  }

  func getAppVersion() -> String {
    if let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
      return appVersion
    }
    return "Unknown"
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    cleanupStaleExportCache()

    guard let url = bootPageURL() else {
      return
    }

    // 启动阶段使用与启动屏和内核启动页一致的深色，正文就绪后再应用所选主题。
    let startupColor = UIColor(
      red: 0x1e / 255.0, green: 0x1e / 255.0, blue: 0x1e / 255.0, alpha: 1)
    applyStatusBarAppearance(color: startupColor, isDark: true)

    monitorAIStorefront()

    ViewController.syWebView.customUserAgent =
      "SiYuan/" + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
      + " https://b3log.org/siyuan iOS " + (WKWebView().value(forKey: "userAgent") as? String ?? "")

    // 移除键盘顶部工具栏
    ViewController.syWebView.hack_removeInputAccessory()

    // js 中调用 swift
    ViewController.syWebView.configuration.defaultWebpagePreferences.allowsContentJavaScript = true
    ViewController.syWebView.configuration.userContentController.add(
      self, name: ScriptMessageName.openMarkdownEditor.rawValue)
    ViewController.syWebView.configuration.userContentController.add(
      self, name: ScriptMessageName.startKernelFast.rawValue)
    ViewController.syWebView.configuration.userContentController.add(
      self, name: ScriptMessageName.changeStatusBar.rawValue)
    ViewController.syWebView.configuration.userContentController.add(
      self, name: ScriptMessageName.setClipboard.rawValue)
    ViewController.syWebView.configuration.userContentController.add(
      self, name: ScriptMessageName.openLink.rawValue)
    ViewController.syWebView.configuration.userContentController.add(
      self, name: ScriptMessageName.saveExportFile.rawValue)
    ViewController.syWebView.configuration.userContentController.add(
      self, name: ScriptMessageName.saveExportFileV2.rawValue)
    ViewController.syWebView.configuration.userContentController.add(
      self, name: ScriptMessageName.purchase.rawValue)
    ViewController.syWebView.configuration.userContentController.add(
      self, name: ScriptMessageName.print.rawValue)
    ViewController.syWebView.configuration.userContentController.add(
      self, name: ScriptMessageName.exit.rawValue)
    ViewController.syWebView.configuration.userContentController.add(
      self, name: ScriptMessageName.sendNotification.rawValue)
    ViewController.syWebView.configuration.userContentController.add(
      self, name: ScriptMessageName.cancelNotification.rawValue)
    ViewController.syWebView.configuration.userContentController.add(
      self, name: ScriptMessageName.vibrate.rawValue)
    ViewController.syWebView.configuration.userContentController.add(
      self, name: ScriptMessageName.openAuthURL.rawValue)
    ViewController.syWebView.configuration.userContentController.addScriptMessageHandler(
      self, contentWorld: .page, name: ScriptMessageName.finishKeyboardComposition.rawValue)
    ViewController.syWebView.configuration.userContentController.addScriptMessageHandler(
      self, contentWorld: .page, name: ScriptMessageName.showTextMenu.rawValue)
    ViewController.syWebView.configuration.userContentController.addScriptMessageHandler(
      self, contentWorld: .page, name: ScriptMessageName.pickPhotos.rawValue)

    ViewController.syWebView.navigationDelegate = self
    ViewController.syWebView.uiDelegate = self
    if #available(iOS 16.0, *) {
      ViewController.syWebView.addInteraction(textMenuInteraction)
    }
    if #unavailable(iOS 16.4) {
      NotificationCenter.default.addObserver(
        self, selector: #selector(notifyNativeTextMenuWillPresent),
        name: UIMenuController.willShowMenuNotification, object: nil)
    }

    // show keyboard
    ViewController.syWebView.scrollView.isScrollEnabled = false
    ViewController.syWebView.scrollView.contentInsetAdjustmentBehavior = .never
    ViewController.syWebView.scrollView.delegate = self
    // 网页透明区域与原生安全区使用同一底色。
    ViewController.syWebView.isOpaque = false
    ViewController.syWebView.backgroundColor = view.backgroundColor
    ViewController.syWebView.scrollView.backgroundColor = view.backgroundColor
    NotificationCenter.default.addObserver(
      self, selector: #selector(keyboardWillChange),
      name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
    if #available(iOS 26.0, *) {
      NotificationCenter.default.addObserver(
        self, selector: #selector(keyboardWillHide),
        name: UIResponder.keyboardWillHideNotification, object: nil)
    }
    NotificationCenter.default.addObserver(
      self, selector: #selector(keyboardWillShow), name: UIResponder.keyboardWillShowNotification,
      object: nil)

    // 息屏/应用切换
    NotificationCenter.default.addObserver(
      self, selector: #selector(willEnterForeground),
      name: UIApplication.willEnterForegroundNotification, object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(willEnterForeground),
      name: UIApplication.didBecomeActiveNotification, object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(suspendStartupMonitoring),
      name: UIApplication.didEnterBackgroundNotification, object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(protectedDataDidBecomeUnavailable),
      name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
    ViewController.syWebView.isHidden = true
    // 网页置于容器底层，保留系统窗口控件的显示层级。
    view.insertSubview(ViewController.syWebView, at: 0)
    prepareWorkspace(url)
  }

  private var workspacePicker: UIHostingController<WorkspacePicker>?

  private func prepareWorkspace(_ url: URL, retry: Bool = false) {
    let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].path
    if !Iosk.MobileIsHttpServing() {
      let json: String? = Iosk.MobileWorkspaceChoices("ios", base)
      let choices = json?.data(using: .utf8).flatMap { try? JSONDecoder().decode([WorkspaceChoice].self, from: $0) }
      // 只有首次探测明确返回空列表时才能直接启动。选择失败后保留重新加载入口。
      if retry || choices?.isEmpty != true {
        let picker = UIHostingController(rootView: WorkspacePicker(choices: choices ?? [], reload: { [weak self] in
          self?.reloadWorkspaces(url)
        }) { [weak self] target in
          guard let self = self, self.workspacePicker != nil else { return }
          let selected: Bool
          switch target {
          case .registered(let name):
            selected = Iosk.MobileChooseWorkspace("ios", base, name)
          case .defaultWorkspace:
            selected = Iosk.MobileChooseDefaultWorkspace("ios", base)
          }
          if selected {
            self.removeWorkspacePicker()
            self.beginWorkspaceBoot(url)
          } else {
            let alert = UIAlertController(
              title: NSLocalizedString("workspaceChoiceError", comment: "工作空间选择失败"),
              message: nil, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: NSLocalizedString("startupReload", comment: "重新加载"),
              style: .default) { [weak self] _ in
              self?.reloadWorkspaces(url)
            })
            self.present(alert, animated: true)
          }
        })
        workspacePicker = picker
        addChild(picker)
        picker.view.frame = view.bounds
        picker.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(picker.view)
        picker.didMove(toParent: self)
        setNeedsStatusBarAppearanceUpdate()
        return
      }
    }
    beginWorkspaceBoot(url)
  }

  private func reloadWorkspaces(_ url: URL) {
    removeWorkspacePicker()
    prepareWorkspace(url, retry: true)
  }

  private func removeWorkspacePicker() {
    workspacePicker?.willMove(toParent: nil)
    workspacePicker?.view.removeFromSuperview()
    workspacePicker?.removeFromParent()
    workspacePicker = nil
    setNeedsStatusBarAppearanceUpdate()
  }

  private func beginWorkspaceBoot(_ url: URL) {
    // 等待用户选择的时间不计入启动超时，恢复前台时也不重启内核。
    startupStartedAt = Date()
    if !Iosk.MobileIsHttpServing() {
      initKernel()
    }
    loadBootPage(url)
    startBootProgressMonitor()
    #if DEBUG
      if #available(iOS 16.4, *) {
        ViewController.syWebView.isInspectable = true
        bootWebView?.isInspectable = true
      }
    #endif
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    bootWebView?.frame = view.safeAreaLayoutGuide.layoutFrame
    if #available(iOS 26.0, *) {
      updateWebViewFrame()
    } else if ViewController.syWebView.frame.width != webViewLayoutFrame.width
      || !keyboardShowed
    {
      ViewController.syWebView.frame = webViewLayoutFrame
    }
    updateWindowControlInsets()
  }

  private func updateWindowControlInsets() {
    guard #available(iOS 26.0, *), view.window != nil else { return }
    let webView = ViewController.syWebView
    guard isReadyMainPage(webView.url), webView.bounds.width > 0 else { return }
    // 比较普通安全区和角落避让区域，仅传递系统窗口控件额外占用的宽度。
    let normal = view.edgeInsets(for: .safeArea(cornerAdaptation: .none))
    let adapted = view.edgeInsets(for: .safeArea(cornerAdaptation: .horizontal))
    let frame = view.convert(webView.bounds, from: webView)
    let left = isWindowedIPad && adapted.left > normal.left
      ? max(0, view.bounds.minX + adapted.left - frame.minX) : 0
    let right = isWindowedIPad && adapted.right > normal.right
      ? max(0, frame.maxX - (view.bounds.maxX - adapted.right)) : 0
    let vertical = view.edgeInsets(for: .safeArea(cornerAdaptation: .vertical))
    let toolbarHeight = isWindowedIPad ? max(0, vertical.top) : 0
    let top = max(0, view.bounds.minY + adapted.top - frame.minY)
    let bottom = max(0, frame.maxY - (view.bounds.maxY - normal.bottom))
    // 按屏幕像素对齐，避免系统动画中的浮点误差持续触发网页重排。
    let scale = view.window?.screen.scale ?? 1
    let values = [left, right, webView.bounds.width, toolbarHeight, top, bottom].map {
      ($0 * scale).rounded() / scale
    }
    let payload = "[" + values.map { String(Double($0)) }.joined(separator: ",") + "]"
    guard payload != windowControlInsetsPayload else { return }
    windowControlInsetsPayload = payload
    webView.evaluateJavaScript("""
      document.documentElement.setAttribute('data-ios-window-controls', '\(payload)');
      window.dispatchEvent(new Event('siyuan-ios-window-controls'));
      """) { [weak self] _, error in
        if error != nil, self?.windowControlInsetsPayload == payload {
          self?.windowControlInsetsPayload = nil
        }
      }
  }

  func refreshWindowControlLayout() {
    guard isViewLoaded, !windowControlLayoutRefreshPending else { return }
    windowControlLayoutRefreshPending = true
    // 合并场景回调，保留有效占位缓存，避免重复强制原生布局和网页重排。
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      self.windowControlLayoutRefreshPending = false
      self.updateWebViewFrame()
      self.updateWindowControlInsets()
    }
  }


  override func viewSafeAreaInsetsDidChange() {
    super.viewSafeAreaInsetsDidChange()
    view.setNeedsLayout()
  }

  override func viewWillTransition(
    to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator
  ) {
    if #available(iOS 26.0, *) {
      isOrientationTransitioning = true
      keyboardShowed = false
      keyboardEndFrame = nil
      updateWebViewFrame()
    }
    super.viewWillTransition(to: size, with: coordinator)
    if #available(iOS 26.0, *) {
      coordinator.animate(alongsideTransition: nil) { [weak self] _ in
        self?.isOrientationTransitioning = false
        self?.view.layoutIfNeeded()
        self?.updateWebViewFrame()
      }
    }
  }

  override var prefersHomeIndicatorAutoHidden: Bool {
    if #available(iOS 26.0, *), UIDevice.current.userInterfaceIdiom == .pad {
      // 由窗口化系统管理底部指示条，不主动请求自动隐藏。
      return false
    }
    return UIDevice.current.userInterfaceIdiom == .pad
  }

  override var prefersStatusBarHidden: Bool {
    return UIDevice.current.userInterfaceIdiom == .pad
  }

  override var preferredStatusBarStyle: UIStatusBarStyle {
    if workspacePicker != nil { return .default }
    return isDarkStyle ? .lightContent : .darkContent
  }

  private func applyStatusBarAppearance(color: UIColor, isDark: Bool) {
    let previousDarkStyle = isDarkStyle
    isDarkStyle = isDark
    view.backgroundColor = color
    ViewController.syWebView.backgroundColor = color
    ViewController.syWebView.scrollView.backgroundColor = color
    if previousDarkStyle != isDarkStyle {
      setNeedsStatusBarAppearanceUpdate()
    }
  }

  private func installStartupAppearance(in webView: WKWebView) {
    var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 1
    (view.backgroundColor ?? .systemBackground).resolvedColor(with: traitCollection)
      .getRed(&red, green: &green, blue: &blue, alpha: &alpha)
    let color = "rgb(\(Int(red * 255)),\(Int(green * 255)),\(Int(blue * 255)))"
    let marker = "/* siyuan-native-startup-appearance */"
    let source = """
      \(marker)
      (() => {
        const style = document.createElement('style');
        style.id = 'siyuan-native-startup-appearance';
        style.textContent = 'html, body, #loading .b3-dialog__scrim { background-color: \(color) !important; }';
        document.documentElement.appendChild(style);
      })();
      """
    let controller = webView.configuration.userContentController
    let retained = controller.userScripts.filter { !$0.source.hasPrefix(marker) }
    controller.removeAllUserScripts()
    retained.forEach { controller.addUserScript($0) }
    controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
  }

  func scrollViewDidScroll(_ scrollView: UIScrollView) {
    guard #available(iOS 26.0, *), scrollView === ViewController.syWebView.scrollView,
      scrollView.contentOffset != .zero
    else {
      return
    }
    scrollView.setContentOffset(.zero, animated: false)
  }

  func UIColorFromRGB(_ rgbValue: Int) -> UIColor! {
    return UIColor(
      red: CGFloat((Float((rgbValue & 0xff0000) >> 16)) / 255.0),
      green: CGFloat((Float((rgbValue & 0x00ff00) >> 8)) / 255.0),
      blue: CGFloat((Float((rgbValue & 0x0000ff) >> 0)) / 255.0),
      alpha: 1.0)
  }

  private func workspaceBridgePage(_ url: URL) -> WorkspaceBridgePage? {
    guard isLocalKernelURL(url), url.user == nil, url.password == nil,
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    else { return nil }
    switch components.percentEncodedPath {
    case "/stage/build/mobile", "/stage/build/mobile/", "/stage/build/mobile/index.html":
      return .mobileEditor
    case "/stage/build/desktop", "/stage/build/desktop/", "/stage/build/desktop/index.html":
      return .desktopEditor
    case "/check-auth":
      return .signIn
    default:
      return nil
    }
  }

  private func authorizedWorkspaceBridgePage(
    _ message: WKScriptMessage, name: ScriptMessageName
  ) -> WorkspaceBridgePage? {
    // 使用 WebKit 提供的调用帧信息，同时确认当前顶层页面仍属于同一可信入口。
    let frame = message.frameInfo
    let origin = frame.securityOrigin
    guard message.webView === ViewController.syWebView, frame.isMainFrame,
      let frameURL = frame.request.url, let page = workspaceBridgePage(frameURL),
      let currentURL = ViewController.syWebView.url, workspaceBridgePage(currentURL) == page,
      origin.protocol == frameURL.scheme, origin.host == frameURL.host, origin.port == frameURL.port
    else { return nil }

    if page == .signIn {
      switch name {
      case .changeStatusBar, .openAuthURL, .exit:
        break
      default:
        return nil
      }
    }
    if name == .openMarkdownEditor && page != .mobileEditor {
      return nil
    }
    return page
  }

  func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
    replyHandler: @escaping (Any?, String?) -> Void
  ) {
    guard let name = ScriptMessageName(rawValue: message.name),
      authorizedWorkspaceBridgePage(message, name: name) != nil
    else {
      replyHandler(nil, "Unsupported native bridge source")
      return
    }
    switch name {
    case .finishKeyboardComposition:
      finishKeyboardComposition(message, replyHandler: replyHandler)
    case .showTextMenu:
      guard let expectedText = message.body as? String else {
        replyHandler(false, nil)
        return
      }
      if expectedText.isEmpty {
        textMenuRequestGeneration &+= 1
        if #available(iOS 16.0, *) {
          textMenuInteraction.dismissMenu()
        } else {
          UIMenuController.shared.hideMenu()
        }
        replyHandler(true, nil)
      } else {
        showNativeTextMenu(expectedText: expectedText, replyHandler: replyHandler)
      }
    case .pickPhotos:
      pickPhotos(replyHandler: replyHandler)
    default:
      replyHandler(nil, "Unknown native bridge message")
    }
  }

  @objc private func notifyNativeTextMenuWillPresent() {
    guard let url = ViewController.syWebView.url,
      ["127.0.0.1", "localhost", "::1"].contains(url.host ?? ""),
      url.path.hasPrefix("/stage/build/")
    else { return }
    // 系统开始文字操作后，结束前端的块长按计时，不改变文字选区。
    ViewController.syWebView.evaluateJavaScript(
      "window.dispatchEvent(new Event('nativeTextMenuWillPresent'))", completionHandler: nil)
  }

  private func showNativeTextMenu(expectedText: String, replyHandler: @escaping (Any?, String?) -> Void) {
    textMenuRequestGeneration &+= 1
    let generation = textMenuRequestGeneration
    let webView = ViewController.syWebView
    guard webView.window != nil, presentedViewController == nil else {
      replyHandler(false, nil)
      return
    }
    // 在原生菜单显示前重新读取选区，避免延迟请求使用已经切换的文字位置。
    webView.evaluateJavaScript("""
      (() => {
        const selection = getSelection();
        if (!selection?.rangeCount || selection.isCollapsed || !selection.toString().trim()) return null;
        const range = selection.getRangeAt(0);
        const element = range.startContainer.nodeType === 1 ? range.startContainer : range.startContainer.parentElement;
        const editor = element?.closest('.protyle-wysiwyg');
        if (!editor?.contains(range.endContainer) || !editor.contains(document.activeElement)) return null;
        const rect = range.getBoundingClientRect();
        return {text: selection.toString(), x: rect.x, y: rect.y, width: rect.width, height: rect.height};
      })()
      """) { [weak self] result, error in
      guard let self = self, self.textMenuRequestGeneration == generation,
        error == nil, let value = result as? [String: Any],
        value["text"] as? String == expectedText,
        let x = value["x"] as? Double, let y = value["y"] as? Double,
        let width = value["width"] as? Double, let height = value["height"] as? Double,
        [x, y, width, height].allSatisfy({ $0.isFinite }), width > 0, height > 0
      else {
        replyHandler(false, nil)
        return
      }
      let rect = CGRect(x: x, y: y, width: width, height: height)
      guard webView.window != nil, rect.intersects(webView.bounds) else {
        replyHandler(false, nil)
        return
      }
      if self.webEditMenuVisible {
        // WebKit 已显示文字菜单时沿用原生交互，避免补显菜单覆盖选择手柄。
        replyHandler(true, nil)
        return
      }
      if #available(iOS 16.0, *) {
        self.textMenuRect = rect
        if self.textMenuVisible {
          self.textMenuInteraction.updateVisibleMenuPosition(animated: false)
        } else {
          self.textMenuInteraction.presentEditMenu(with: UIEditMenuConfiguration(
            identifier: nil, sourcePoint: CGPoint(x: rect.midX, y: rect.midY)))
        }
      } else {
        UIMenuController.shared.showMenu(from: webView, rect: rect)
      }
      replyHandler(true, nil)
    }
  }

  private func pickPhotos(replyHandler: @escaping (Any?, String?) -> Void) {
    guard photoPickerReply == nil, presentedViewController == nil else {
      replyHandler(nil, "Photo picker is busy")
      return
    }
    photoPickerReply = replyHandler
    photoPickerRequestID = UUID()
    var configuration = PHPickerConfiguration()
    configuration.filter = .images
    configuration.selectionLimit = 10
    configuration.preferredAssetRepresentationMode = .current
    configuration.selection = .ordered
    let picker = PHPickerViewController(configuration: configuration)
    picker.delegate = self
    present(picker, animated: true)
  }

  private func finishPhotoPicker(_ files: [[String: String]]?, error: String?, requestID: UUID) {
    guard photoPickerRequestID == requestID else { return }
    photoPickerTimeout?.cancel()
    photoPickerTimeout = nil
    photoPickerTask?.cancel()
    photoPickerTask = nil
    let reply = photoPickerReply
    photoPickerReply = nil
    photoPickerRequestID = nil
    reply?(files, error)
  }

  func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
  ) {
    guard let name = ScriptMessageName(rawValue: message.name),
      let page = authorizedWorkspaceBridgePage(message, name: name)
    else { return }
    switch name {
    case .openMarkdownEditor:
      MarkdownLauncher.present(from: self)
    case .startKernelFast:
      recoverKernelIfNeeded()
    case .changeStatusBar:
      guard let value = message.body as? String else { return }
      let argument = value.split(separator: " ")
      guard let hexColor = argument.first else { return }
      let isDark = !(argument.count == 2 && argument[1] == "0")
      guard let color = UIColor(hexString: String(hexColor), isDarkMode: isDark) else { return }
      ViewController.syWebView.evaluateJavaScript(
        "document.getElementById('siyuan-native-startup-appearance')?.remove()", completionHandler: nil)
      if bootWebView != nil {
        // 启动页仍覆盖正文时暂存主题，避免状态栏提前切换为认证页或编辑器的底色。
        pendingStatusBarAppearance = (color, isDark)
      } else {
        applyStatusBarAppearance(color: color, isDark: isDark)
      }
    case .setClipboard:
      UIPasteboard.general.string = (message.body as! String)
    case .openLink:
      if let url = NSURL(string: message.body as! String) {
        UIApplication.shared.open(url as URL, options: [:], completionHandler: nil)
      }
    case .saveExportFile:
      saveExportFile(uri: message.body as! String, requestID: "")
    case .saveExportFileV2:
      guard let data = message.body as? [String: Any],
        let uri = data["uri"] as? String,
        let requestID = data["requestID"] as? String
      else {
        return
      }
      saveExportFile(uri: uri, requestID: requestID)
    case .purchase:
      guard let body = message.body as? String else { return }
      if body.hasPrefix("{") {
        guard page == .mobileEditor,
          let payload = try? JSONDecoder().decode([String: String].self, from: Data(body.utf8))
        else { return }
        if payload["type"] == "aiRestore" {
          Task { await IAPManager.shared.restoreAITransactions() }
          return
        }
        guard let productID = payload["productId"], !productID.isEmpty, productID.utf8.count <= 100 else { return }
        switch payload["type"] {
        case "aiProduct":
          Task { await IAPManager.shared.loadAIProduct(productID) }
        case "aiPurchase", "aiCancelUnlaunched", "aiCheckRecharge":
          guard let orderID = payload["orderId"], orderID.range(of: "^[0-9a-f]{19}$", options: .regularExpression) != nil,
            let rawToken = payload["appAccountToken"], let token = UUID(uuidString: rawToken)
          else { return }
          if payload["type"] == "aiCancelUnlaunched" {
            Task { await IAPManager.shared.cancelUnlaunchedAIOrder(productID, orderID: orderID, token: token) }
          } else if payload["type"] == "aiCheckRecharge" {
            Task { await IAPManager.shared.refreshAIOrder(productID, orderID: orderID, token: token) }
          } else {
            let fresh = payload["fresh"] == "1"
            Task { await IAPManager.shared.purchaseAI(productID, orderID: orderID, token: token, fresh: fresh) }
          }
        default:
          break
        }
        return
      }
      let argument = body.split(separator: " ")
      guard argument.count == 2, let token = UUID(uuidString: String(argument[1])) else { return }
      for pItem in IAPManager.shared.products {
        if pItem.id == argument[0] {
          IAPManager.shared.purchaseProduct(pItem, uuid: token)
          break
        }
      }
    case .print:
      printDynamicHTML(message.body as! String)
    case .exit:
      MarkdownLauncher.requestWorkspaceExit {
        UIApplication.shared.perform(#selector(NSXPCConnection.suspend))
        exit(0)
      }
    case .sendNotification:
      let dict = message.body as? [String: Any]
      let channel = dict!["channel"] as? String ?? "default"
      let title = dict!["title"] as? String ?? ""
      let body = dict!["body"] as? String ?? ""
      let delay = dict!["delay"] as? Int ?? 0
      let callback = dict!["callback"] as? String
      sendNotification(channel: channel, title: title, body: body, delayInSeconds: delay) { id in
        // 异步将 ID 回传给 JS
        if let callbackName = callback {
          DispatchQueue.main.async {
            ViewController.syWebView.evaluateJavaScript(callbackName + "(" + String(id) + ")")
          }
        }
      }
    case .cancelNotification:
      cancelNotification(id: message.body as! Int)
    case .vibrate:
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
    case .openAuthURL:
      guard let urlString = message.body as? String, let url = URL(string: urlString),
        url.scheme == "https" || url.scheme == "http"
      else {
        return
      }
      oidcAuthSession = ASWebAuthenticationSession(url: url, callbackURLScheme: "siyuan") {
        callbackURL, error in
        guard let callbackURL = callbackURL else {
          ViewController.showOIDCAuthError(error?.localizedDescription ?? "")
          return
        }
        ViewController.handleOIDCCallback(callbackURL)
      }
      oidcAuthSession?.presentationContextProvider = self
      oidcAuthSession?.prefersEphemeralWebBrowserSession = false
      oidcAuthSession?.start()
    case .finishKeyboardComposition, .showTextMenu, .pickPhotos:
      return
    }
  }

  private func finishKeyboardComposition(
    _ message: WKScriptMessage,
    replyHandler: @escaping (Any?, String?) -> Void
  ) {
    if message.body as? String == "restore" {
      ViewController.syWebView.evaluateJavaScript("""
        (() => {
          const input = document.activeElement;
          if (!(input instanceof HTMLInputElement || input instanceof HTMLTextAreaElement)) return false;
          const start = input.selectionStart, end = input.selectionEnd;
          input.blur();
          input.focus({preventScroll: true});
          input.setSelectionRange(start, end);
          return document.activeElement === input;
        })()
        """) { result, error in
          replyHandler(result as? Bool ?? false, error?.localizedDescription)
        }
      return
    }
    func finishComposition(in view: UIView) -> Bool {
      if view.isFirstResponder, let input = view as? UITextInput {
        input.inputDelegate?.textWillChange(input)
        input.inputDelegate?.selectionWillChange(input)
        input.unmarkText()
        input.inputDelegate?.selectionDidChange(input)
        input.inputDelegate?.textDidChange(input)
        // 快捷键的候选可能仍保留在系统输入会话中，网页恢复搜索框焦点时重新建立会话。
        view.resignFirstResponder()
        return true
      }
      for child in view.subviews {
        if finishComposition(in: child) { return true }
      }
      return false
    }
    // 结束系统输入法的组词，再通知网页恢复搜索词，保留外接键盘的输入焦点。
    let finished = finishComposition(in: ViewController.syWebView)
    DispatchQueue.main.async { replyHandler(finished, nil) }
  }

  func webView(
    _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
  ) {
    guard let url = navigationAction.request.url else {
      decisionHandler(.allow)
      return
    }

    if webView === ViewController.syWebView, navigationAction.targetFrame?.isMainFrame == true,
      isLocalKernelURL(url) {
      installStartupAppearance(in: webView)
    }

    if webView === ViewController.syWebView, navigationAction.shouldPerformDownload,
      let assetPath = localAssetDownloadPath(url)
    {
      decisionHandler(.cancel)
      saveExportFile(uri: assetPath, requestID: "")
      return
    }

    if webView === bootWebView, navigationAction.targetFrame?.isMainFrame == true,
      isLocalKernelURL(url), !isBootDocument(url)
    {
      decisionHandler(.cancel)
      bootProgressMonitorActive = false
      bootProgressTask?.cancel()
      bootProgressTask = nil
      kernelBootCompleted = true
      mainPageNavigationStarted = false
      mainPageReady = false
      navigateToMainPage()
      return
    }

    // HTML 附件的子框架加载留在笔记中，主动打开和下载仍走原有流程。
    // 内核继续为 iframe=true 的 HTML 响应设置 sandbox CSP。
    if isLocalHTMLAssetIFrameNavigation(webView, navigationAction) {
      decisionHandler(.allow)
      return
    }

    if (url.description.lowercased().starts(with: "http://127.0.0.1:6806/assets") == true
      || url.description.lowercased().starts(with: "http://127.0.0.1:6806/export") == true  // 导出 Data
      || (url.description.lowercased().starts(with: "http://127.0.0.1:6806") == false
        && navigationAction.targetFrame?.request != nil
        && navigationAction.targetFrame?.request.url?.description.lowercased().starts(
          with: "http://127.0.0.1:6806") == true))
      && UIApplication.shared.canOpenURL(url)
    {
      decisionHandler(.cancel)
      UIApplication.shared.open(url, options: [:], completionHandler: nil)
    } else if navigationAction.navigationType == .linkActivated
      && UIApplication.shared.canOpenURL(url)
    {
      decisionHandler(.cancel)
      UIApplication.shared.open(url, options: [:], completionHandler: nil)
    } else {
      decisionHandler(.allow)
    }
  }

  func webView(
    _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
    decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
  ) {
    if webView === ViewController.syWebView,
      let response = navigationResponse.response as? HTTPURLResponse,
      (200..<300).contains(response.statusCode),
      response.value(forHTTPHeaderField: "Content-Disposition")?.lowercased()
        .hasPrefix("attachment") == true,
      let url = response.url, let assetPath = localAssetDownloadPath(url)
    {
      decisionHandler(.cancel)
      saveExportFile(uri: assetPath, requestID: "")
      return
    }

    guard (webView == ViewController.syWebView || webView == bootWebView),
      navigationResponse.isForMainFrame,
      let response = navigationResponse.response as? HTTPURLResponse, response.statusCode >= 400
    else {
      decisionHandler(.allow)
      return
    }

    decisionHandler(.cancel)
    scheduleWebViewRecovery(
      error: NSError(
        domain: NSURLErrorDomain, code: response.statusCode,
        userInfo: [NSLocalizedDescriptionKey: "HTTP \(response.statusCode)"]))
  }

  func initKernel() {
    let urls = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
    Iosk.MobileStartKernel(
      "ios", Bundle.main.resourcePath, urls[0].path, TimeZone.current.identifier, getIP(),
      Locale.preferredLanguages[0].prefix(2) == "zh" ? "zh-CN" : "en",
      UIDevice.current.systemVersion)
  }

  private func monitorAIStorefront() {
    _ = Iosk.MobileSetAIModelPolicy("unavailable")
    refreshAIStorefront()
    storefrontTask = Task { @MainActor [weak self] in
      for await storefront in Storefront.updates {
        guard !Task.isCancelled else { return }
        self?.storefrontRefreshTask?.cancel()
        self?.applyAIStorefront(storefront)
      }
    }
  }

  private func refreshAIStorefront() {
    storefrontRefreshTask?.cancel()
    storefrontRefreshTask = Task { @MainActor [weak self] in
      let storefront = await Storefront.current
      guard !Task.isCancelled else { return }
      self?.applyAIStorefront(storefront)
    }
  }

  private func applyAIStorefront(_ storefront: Storefront?) {
    let code = storefront?.countryCode ?? ""
    let policy = code.count == 3 && code != "CHN" ? "full" : "unavailable"
    if Iosk.MobileSetAIModelPolicy(policy), mainPageNavigationStarted {
      ViewController.syWebView.reload()
    }
  }

  private func bootPageURL() -> URL? {
    let safeParameter = forceDefaultBootAppearance ? "&appearance=0" : ""
    return URL(
      string: "http://127.0.0.1:6806/appearance/boot/index.html?v=" + getAppVersion()
        + safeParameter)
  }

  private func loadBootPage(_ url: URL? = nil) {
    guard let url = url ?? bootPageURL() else {
      return
    }
    mainPageNavigationStarted = false
    mainPageReady = false

    pendingStatusBarAppearance = nil

    let webView: WKWebView
    if let currentBootWebView = bootWebView {
      webView = currentBootWebView
    } else {
      let configuration = WKWebViewConfiguration()
      configuration.allowsInlineMediaPlayback = true
      configuration.mediaTypesRequiringUserActionForPlayback = []
      configuration.defaultWebpagePreferences.allowsContentJavaScript = true
      webView = WKWebView(frame: view.safeAreaLayoutGuide.layoutFrame, configuration: configuration)
      webView.customUserAgent = ViewController.syWebView.customUserAgent
      webView.navigationDelegate = self
      webView.scrollView.isScrollEnabled = false
      webView.isUserInteractionEnabled = false
      webView.isOpaque = false
      webView.backgroundColor = view.backgroundColor
      webView.scrollView.backgroundColor = view.backgroundColor
      bootWebView = webView
      // 启动页覆盖主网页，但不提升到系统窗口控件之上。
      if ViewController.syWebView.superview === view {
        view.insertSubview(webView, aboveSubview: ViewController.syWebView)
      } else {
        view.insertSubview(webView, at: 0)
      }
    }

    installStartupAppearance(in: webView)
    webView.load(URLRequest(url: url))
  }

  private func removeBootWebView() {
    bootWebView?.stopLoading()
    bootWebView?.navigationDelegate = nil
    bootWebView?.removeFromSuperview()
    bootWebView = nil
    if let appearance = pendingStatusBarAppearance {
      pendingStatusBarAppearance = nil
      applyStatusBarAppearance(color: appearance.color, isDark: appearance.isDark)
    }
  }

  private func startBootProgressMonitor() {
    guard !kernelBootCompleted else {
      navigateToMainPage()
      return
    }
    guard !bootProgressMonitorActive else {
      return
    }
    bootProgressMonitorActive = true
    pollBootProgress()
  }

  private func pollBootProgress() {
    guard bootProgressMonitorActive,
      let url = URL(string: "http://127.0.0.1:6806/api/system/bootProgress")
    else {
      return
    }

    var request = URLRequest(url: url)
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.timeoutInterval = 1
    bootProgressTask = URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
      var completed = false
      if let response = response as? HTTPURLResponse, response.statusCode == 200, let data = data,
        let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let progressData = result["data"] as? [String: Any],
        let progress = progressData["progress"] as? NSNumber
      {
        completed = progress.intValue >= 100
      }

      DispatchQueue.main.async { [weak self] in
        guard let self = self, self.bootProgressMonitorActive else {
          return
        }
        if completed {
          self.bootProgressMonitorActive = false
          self.bootProgressTask = nil
          self.kernelBootCompleted = true
          self.navigateToMainPage()
          return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
          self?.pollBootProgress()
        }
      }
    }
    bootProgressTask?.resume()
  }

  private func navigateToMainPage() {
    guard kernelBootCompleted else {
      return
    }
    scheduleMainPageWatchdog()
    if mainPageReady {
      mainPageNavigationStarted = true
      ViewController.syWebView.isHidden = false
      cancelMainPageWatchdog()
      return
    }
    guard !mainPageNavigationStarted,
      let url = URL(string: "http://127.0.0.1:6806/")
    else {
      return
    }

    mainPageNavigationStarted = true
    mainPageReady = false
    forceDefaultBootAppearance = false
    ViewController.syWebView.isHidden = false
    ViewController.syWebView.load(URLRequest(url: url))
  }

  // 从随程序打包的小型语言表读取启动文案，不依赖 HTTP 或前端语言包初始化。
  private func startupStrings() -> [String: String] {
    let fallback = [
      "startupFailed": NSLocalizedString("startupFailed", comment: "启动失败标题"),
      "startupStage": NSLocalizedString("startupStage", comment: "启动失败阶段"),
      "startupStagePage": NSLocalizedString("startupStagePage", comment: "加载页面"),
      "startupReload": NSLocalizedString("startupReload", comment: "重新加载"),
      "startupCopy": NSLocalizedString("startupCopy", comment: "复制错误信息"),
      "copied": NSLocalizedString("startupCopied", comment: "已复制"),
      "startupTimeout": NSLocalizedString("startupTimeout", comment: "启动超时"),
    ]
    guard let resources = Bundle.main.resourceURL,
      let data = try? Data(contentsOf: resources.appendingPathComponent("app/appearance/boot/startup-languages.json")),
      let translations = try? JSONSerialization.jsonObject(with: data) as? [String: [String: String]]
    else { return fallback }
    var preferred = Locale.preferredLanguages
    if let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
      var workspace = documents.appendingPathComponent("siyuan")
      if let data = try? Data(contentsOf: documents.appendingPathComponent("home/.config/siyuan/workspace.json")),
        let paths = try? JSONSerialization.jsonObject(with: data) as? [String], let last = paths.last {
        workspace = URL(fileURLWithPath: last, isDirectory: true)
      }
      if let data = try? Data(contentsOf: workspace.appendingPathComponent("conf/conf.json")),
        let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let language = config["lang"] as? String {
        preferred.insert(language, at: 0)
      }
    }
    for language in preferred {
      let normalized = language.replacingOccurrences(of: "_", with: "-").lowercased()
      if let key = translations.keys.first(where: { $0.lowercased() == normalized }) {
        return translations[key] ?? fallback
      }
      if normalized.hasPrefix("zh") {
        let traditional = ["hant", "tw", "hk", "mo"].contains(where: { normalized.contains($0) })
        return translations[traditional ? "zh-TW" : "zh-CN"] ?? fallback
      }
      let base = String(normalized.split(separator: "-").first ?? "en")
      if let strings = translations[base == "pt" ? "pt-BR" : base] { return strings }
    }
    return translations["en"] ?? fallback
  }

  private func showStartupFailure(_ error: String) {
    guard startupFailureView == nil else { return }
    cancelMainPageWatchdog()
    cancelWebViewRecovery()
    bootProgressMonitorActive = false
    bootProgressTask?.cancel()
    removeBootWebView()
    let strings = startupStrings()
    let stage = mainPageStartupStage.isEmpty ? "page" : mainPageStartupStage
    let phaseKey = "startupStage" + stage.prefix(1).uppercased() + String(stage.dropFirst())
    let details = "SiYuan \(getAppVersion())\niOS \(UIDevice.current.systemVersion)\nstage=\(stage)\n\n\(error)"
    let overlay = UIView()
    overlay.backgroundColor = .systemBackground
    overlay.translatesAutoresizingMaskIntoConstraints = false
    let title = UILabel()
    title.text = strings["startupFailed"]
    title.font = .preferredFont(forTextStyle: .title2)
    title.adjustsFontForContentSizeCategory = true
    title.numberOfLines = 0
    title.accessibilityTraits.insert(.header)
    let phase = UILabel()
    phase.text = strings["startupStage"]?.replacingOccurrences(
      of: "${stage}", with: strings[phaseKey] ?? strings["startupStagePage"] ?? stage)
    phase.font = .preferredFont(forTextStyle: .body)
    phase.adjustsFontForContentSizeCategory = true
    phase.numberOfLines = 0
    let information = UITextView()
    information.text = details
    information.isEditable = false
    information.font = .preferredFont(forTextStyle: .body)
    information.adjustsFontForContentSizeCategory = true
    let reload = UIButton(type: .system)
    reload.titleLabel?.numberOfLines = 0
    reload.titleLabel?.font = .preferredFont(forTextStyle: .body)
    reload.titleLabel?.adjustsFontForContentSizeCategory = true
    reload.setTitle(strings["startupReload"], for: .normal)
    reload.addAction(UIAction { [weak self] _ in
      guard let self = self else { return }
      self.startupFailureView?.removeFromSuperview()
      self.startupFailureView = nil
      self.startupStartedAt = Date()
      self.mainPageReady = false
      self.mainPageNavigationStarted = false
      if self.kernelBootCompleted {
        self.navigateToMainPage()
      } else {
        self.loadBootPage()
        self.startBootProgressMonitor()
      }
    }, for: .touchUpInside)
    let copy = UIButton(type: .system)
    copy.titleLabel?.numberOfLines = 0
    copy.titleLabel?.font = .preferredFont(forTextStyle: .body)
    copy.titleLabel?.adjustsFontForContentSizeCategory = true
    copy.setTitle(strings["startupCopy"], for: .normal)
    copy.addAction(UIAction { [weak copy] _ in
      UIPasteboard.general.string = details
      copy?.setTitle(strings["copied"], for: .normal)
    }, for: .touchUpInside)
    let content = UIStackView(arrangedSubviews: [title, phase, information, reload, copy])
    content.axis = .vertical
    content.spacing = 16
    content.translatesAutoresizingMaskIntoConstraints = false
    let scroll = UIScrollView()
    scroll.translatesAutoresizingMaskIntoConstraints = false
    scroll.addSubview(content)
    overlay.addSubview(scroll)
    view.addSubview(overlay)
    NSLayoutConstraint.activate([
      overlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      overlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      overlay.topAnchor.constraint(equalTo: view.topAnchor),
      overlay.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      scroll.leadingAnchor.constraint(equalTo: overlay.safeAreaLayoutGuide.leadingAnchor, constant: 24),
      scroll.trailingAnchor.constraint(equalTo: overlay.safeAreaLayoutGuide.trailingAnchor, constant: -24),
      scroll.topAnchor.constraint(equalTo: overlay.safeAreaLayoutGuide.topAnchor, constant: 24),
      scroll.bottomAnchor.constraint(equalTo: overlay.safeAreaLayoutGuide.bottomAnchor, constant: -24),
      content.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
      content.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
      content.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
      content.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
      content.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
      information.heightAnchor.constraint(equalToConstant: 240),
      reload.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
      copy.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
    ])
    startupFailureView = overlay
    UIAccessibility.post(notification: .screenChanged, argument: title)
  }

  // 网页导航完成后继续检查前端状态；错误页自行提供重试入口，认证页可直接交互。
  private func pollMainPageReadiness(_ generation: Int) {
    guard mainPageWatchdogGeneration == generation, startupFailureView == nil else { return }
    ViewController.syWebView.evaluateJavaScript("""
      ({ready: Boolean(window.siyuan && window.siyuan.isReady) || location.pathname === '/check-auth',
        failed: document.documentElement.getAttribute('data-startup-state') === 'failed',
        stage: document.documentElement.getAttribute('data-startup-stage') || ''})
      """) { [weak self] value, _ in
      guard let self = self, self.mainPageWatchdogGeneration == generation,
        self.startupFailureView == nil else { return }
      if let result = value as? [String: Any] {
        if result["ready"] as? Bool == true || result["failed"] as? Bool == true {
          self.mainPageReady = result["ready"] as? Bool == true
          self.removeBootWebView()
          self.cancelMainPageWatchdog()
          ViewController.flushWorkspaceURLs()
          return
        }
        if let stage = result["stage"] as? String, !stage.isEmpty, stage != self.mainPageStartupStage {
          self.mainPageStartupStage = stage
          self.scheduleMainPageWatchdog()
          return
        }
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
        self?.pollMainPageReadiness(generation)
      }
    }
  }

  // 保留 URL 中的目录末尾斜杠，识别静态文件服务的 index.html 重定向。
  private func isBootDocument(_ url: URL?) -> Bool {
    guard let url = url, url.scheme == "http", url.host == "127.0.0.1", url.port == 6806,
      url.user == nil, url.password == nil,
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    else { return false }
    return ["/appearance/boot/", "/appearance/boot/index.html"].contains(components.percentEncodedPath)
  }

  private func isReadyMainPage(_ url: URL?) -> Bool {
    guard let url = url, isLocalKernelURL(url) else {
      return false
    }
    return url.path.contains("/stage/build/") || url.path.contains("/check-auth")
  }

  private func isLocalKernelURL(_ url: URL) -> Bool {
    return url.scheme == "http" && url.host == "127.0.0.1" && url.port == 6806
  }

  private func isLocalHTMLAssetIFrameNavigation(
    _ webView: WKWebView, _ navigationAction: WKNavigationAction
  ) -> Bool {
    guard webView === ViewController.syWebView, let mainURL = webView.url,
      isLocalKernelURL(mainURL), mainURL.user == nil, mainURL.password == nil,
      navigationAction.targetFrame?.isMainFrame == false,
      navigationAction.navigationType == .other, !navigationAction.shouldPerformDownload,
      let url = navigationAction.request.url
    else { return false }
    return isLocalHTMLAssetIFrameURL(url)
  }

  private func isLocalHTMLAssetIFrameURL(_ url: URL) -> Bool {
    guard isLocalKernelURL(url), url.user == nil, url.password == nil,
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      components.percentEncodedPath.hasPrefix("/assets/"),
      let path = components.percentEncodedPath.removingPercentEncoding,
      !path.contains("\\"), path.rangeOfCharacter(from: .controlCharacters) == nil,
      let query = components.percentEncodedQuery, !query.contains(";"),
      let items = components.queryItems
    else { return false }

    // 拒绝路径穿越和空路径段，不把前缀相似的 URL 当成本地附件。
    let segments = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
    guard !segments.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
      ["html", "htm"].contains((path as NSString).pathExtension.lowercased())
    else { return false }

    // 与内核的参数名大小写保持一致；拒绝重复参数和分号，避免解析差异。
    let iframe = items.filter { $0.name == "iframe" }
    let download = items.filter { $0.name == "download" }
    return iframe.count == 1 && iframe[0].value?.lowercased() == "true"
      && download.count <= 1 && download.first?.value?.lowercased() != "true"
  }

  // 保留资源路径编码和笔记本参数，供现有导出租约解析。
  private func localAssetDownloadPath(_ url: URL) -> String? {
    guard isLocalKernelURL(url), url.user == nil, url.password == nil,
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      components.percentEncodedPath.hasPrefix("/assets/"),
      components.percentEncodedPath.count > "/assets/".count
    else {
      return nil
    }
    let path = String(components.percentEncodedPath.dropFirst())
    return path + (components.percentEncodedQuery.map { "?" + $0 } ?? "")
  }

  private func scheduleMainPageWatchdog() {
    guard kernelBootCompleted else {
      return
    }
    cancelMainPageWatchdog()
    let generation = mainPageWatchdogGeneration
    let watchdog = DispatchWorkItem { [weak self] in
      guard let self = self, self.kernelBootCompleted,
        self.mainPageWatchdogGeneration == generation
      else {
        return
      }
      if self.mainPageReady {
        ViewController.syWebView.isHidden = false
        self.cancelMainPageWatchdog()
        return
      }

      if UIApplication.shared.applicationState != .active {
        self.scheduleMainPageWatchdog()
        return
      }
      self.showStartupFailure(self.startupStrings()["startupTimeout"] ?? NSLocalizedString("startupTimeout", comment: "启动超时"))
    }
    mainPageWatchdog = watchdog
    DispatchQueue.main.asyncAfter(
      deadline: .now() + ViewController.mainPageLoadTimeout, execute: watchdog)
    pollMainPageReadiness(generation)
  }

  private func cancelMainPageWatchdog() {
    mainPageWatchdogGeneration += 1
    mainPageWatchdog?.cancel()
    mainPageWatchdog = nil
  }

  @objc private func suspendStartupMonitoring() {
    cancelMainPageWatchdog()
  }

  private func scheduleWebViewRecovery(error: Error? = nil, recoverLoadedPage: Bool = false) {
    guard workspacePicker == nil else { return }
    if let error = error {
      let nsError = error as NSError
      if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
        return
      }
    }
    if !recoverLoadedPage && (kernelBootCompleted || Iosk.MobileIsHttpServing()
      || Date().timeIntervalSince(startupStartedAt) >= 30) {
      showStartupFailure(error?.localizedDescription ?? startupStrings()["startupTimeout"]
        ?? NSLocalizedString("startupTimeout", comment: "启动超时"))
      return
    }
    guard !webViewRecoveryScheduled else {
      return
    }
    mainPageReady = false
    webViewRecoveryScheduled = true
    webViewRecoveryGeneration += 1
    let generation = webViewRecoveryGeneration
    if let error = error {
      print("Web view navigation failed: \(error.localizedDescription)")
    }

    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
      guard let self = self, self.webViewRecoveryGeneration == generation else {
        return
      }
      self.webViewRecoveryScheduled = false
      if self.kernelBootCompleted {
        self.mainPageNavigationStarted = false
        self.navigateToMainPage()
      } else {
        self.forceDefaultBootAppearance = true
        self.loadBootPage()
        self.startBootProgressMonitor()
      }
    }
  }

  private func cancelWebViewRecovery() {
    webViewRecoveryGeneration += 1
    webViewRecoveryScheduled = false
  }

  func getIP() -> String? {
    var address: String?
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    if getifaddrs(&ifaddr) == 0 {
      var ptr = ifaddr
      while ptr != nil {
        defer { ptr = ptr?.pointee.ifa_next }  // memory has been renamed to pointee in swift 3 so changed memory to pointee
        guard let interface = ptr?.pointee else {
          return nil
        }
        let addrFamily = interface.ifa_addr.pointee.sa_family
        if addrFamily == UInt8(AF_INET) || addrFamily == UInt8(AF_INET6) {
          guard let ifa_name = interface.ifa_name else {
            return nil
          }
          let name: String = String(cString: ifa_name)

          if name == "en0" {  // String.fromCString() is deprecated in Swift 3. So use the following code inorder to get the exact IP Address.
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(
              interface.ifa_addr, socklen_t((interface.ifa_addr.pointee.sa_len)), &hostname,
              socklen_t(hostname.count), nil, socklen_t(0), NI_NUMERICHOST)
            address = String(cString: hostname)
          }
        }
      }
      freeifaddrs(ifaddr)
    }
    return address
  }

  @objc func keyboardWillChange(notification: NSNotification) {
    // Shorthand 作为 modal 弹出时，其键盘不应压缩宿主 webview；否则关闭 modal 后
    // 若键盘隐藏事件未正常回调，webview 高度无法恢复，导致应用整体上移。
    if presentedViewController is ShorthandViewController {
      keyboardShowed = false
      if #available(iOS 26.0, *) {
        keyboardEndFrame = nil
        updateWebViewFrame()
      }
      return
    }
    if #available(iOS 26.0, *) {
      if GCKeyboard.coalesced != nil {
        keyboardShowed = false
        keyboardEndFrame = nil
        updateWebViewFrame()
      } else {
        guard
          let endFrame =
            (notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?
            .cgRectValue,
          !isOrientationTransitioning,
          abs(endFrame.width - view.bounds.width) < 1
        else { return }
        let keyboardFrame = view.convert(endFrame, from: nil)
        let intersection = view.bounds.intersection(keyboardFrame)
        if intersection.isNull || intersection.height <= 0
          || intersection.maxY < view.bounds.maxY - 1
        {
          keyboardShowed = false
          keyboardEndFrame = nil
          updateWebViewFrame()
          ViewController.syWebView.evaluateJavaScript("hideKeyboardToolbar()")
          return
        }
        keyboardShowed = true
        keyboardEndFrame = endFrame
        DispatchQueue.main.async { [weak self] in
          self?.view.layoutIfNeeded()
          self?.updateWebViewFrame()
        }
      }
      return
    }
    keyboardShowed = true
    if GCKeyboard.coalesced != nil {
      if ViewController.syWebView.frame.size.height != webViewLayoutFrame.height {
        ViewController.syWebView.frame.size.height = webViewLayoutFrame.height
      }
    } else {
      guard let userInfo = notification.userInfo else { return }
      guard let endFrameRect = (userInfo[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?
        .cgRectValue else { return }
      let keyboardFrame = view.convert(endFrameRect, from: nil)
      let intersection = view.bounds.intersection(keyboardFrame)
      if intersection.isNull || intersection.height <= 0 {
        keyboardShowed = false
        if ViewController.syWebView.frame.size.height != webViewLayoutFrame.height
        {
          ViewController.syWebView.frame.size.height = webViewLayoutFrame.height
        }
        ViewController.syWebView.evaluateJavaScript("hideKeyboardToolbar()")
      } else {
        let layoutFrame = webViewLayoutFrame
        let coversBottom = intersection.width >= view.bounds.width - 1
          && intersection.maxY >= view.bounds.maxY - 1
        let mainHeight = coversBottom
          ? max(0, min(layoutFrame.height, keyboardFrame.minY - layoutFrame.minY))
          : layoutFrame.height
        if ViewController.syWebView.frame.size.height != mainHeight {
          ViewController.syWebView.frame.size.height = mainHeight
        }
      }
    }
  }

  @available(iOS 26.0, *)
  @objc func keyboardWillHide(notification: NSNotification) {
    keyboardShowed = false
    keyboardEndFrame = nil
    updateWebViewFrame()
    // 键盘收起通知可能晚于弹窗的焦点切换，仅更新工具栏，保留当前控件的键盘焦点。
    ViewController.syWebView.evaluateJavaScript("hideKeyboardToolbar()")
  }

  private func updateWebViewFrame() {
    guard #available(iOS 26.0, *) else { return }
    let webViewFrame = webViewLayoutFrame
    if ViewController.syWebView.frame != webViewFrame {
      ViewController.syWebView.frame = webViewFrame
    }
    var bottomInset: CGFloat = 0
    if keyboardShowed && !isOrientationTransitioning, GCKeyboard.coalesced == nil,
      let keyboardEndFrame
    {
      // WebView 保持完整布局尺寸，键盘遮挡仅通过 inset 调整，避免重复缩放。
      let keyboardFrame = view.convert(keyboardEndFrame, from: nil)
      let intersection = view.bounds.intersection(keyboardFrame)
      if !intersection.isNull && intersection.maxY >= view.bounds.maxY - 1 {
        bottomInset = min(webViewFrame.height, max(0, webViewFrame.maxY - keyboardFrame.minY))
      }
    }
    let obscuredInsets = UIEdgeInsets(top: 0, left: 0, bottom: bottomInset, right: 0)
    if ViewController.syWebView.obscuredContentInsets != obscuredInsets {
      ViewController.syWebView.obscuredContentInsets = obscuredInsets
    }
  }

  @objc func keyboardWillShow(notification: NSNotification) {
    // Shorthand modal 期间不向宿主 webview 注入键盘工具栏高度
    if presentedViewController is ShorthandViewController {
      return
    }
    if #available(iOS 26.0, *) {
      if let keyboardFrame =
        (notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue,
        !isOrientationTransitioning,
        abs(keyboardFrame.width - view.bounds.width) < 1
      {
        keyboardShowed = true
        keyboardEndFrame = keyboardFrame
        ViewController.syWebView.evaluateJavaScript(
          "showKeyboardToolbar(" + (keyboardFrame.height - view.safeAreaInsets.bottom).description
            + ")")
      }
      DispatchQueue.main.async { [weak self] in
        self?.view.layoutIfNeeded()
        self?.updateWebViewFrame()
      }
      return
    }
    if let keyboardSize =
      (notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
    {
      ViewController.syWebView.evaluateJavaScript(
        "showKeyboardToolbar(" + (keyboardSize.height - view.safeAreaInsets.bottom).description
          + ")")
    }
  }

  @objc func willEnterForeground(_ notification: NSNotification!) {
    refreshAIStorefront()
    if mainPageReady {
      Task { await IAPManager.shared.restoreAITransactions() }
    }
    if kernelBootCompleted && !mainPageReady && startupFailureView == nil {
      scheduleMainPageWatchdog()
    }
    recoverKernelIfNeeded()
  }

  private func recoverKernelIfNeeded() {
    // 完整启动负责首次监听，前台恢复和手动重试在启动完成后才可重新监听。
    guard kernelBootCompleted, !ViewController.kernelRecoveryInProgress else { return }
    ViewController.kernelRecoveryInProgress = true
    ViewController.probeKernel { reachable in
      guard !reachable else {
        ViewController.kernelRecoveryInProgress = false
        return
      }
      ViewController.syWebView.evaluateJavaScript(
        "var logElement = document.getElementById('errorLog');if(logElement){logElement.remove();}",
        completionHandler: nil)
      let urls = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
      Iosk.MobileStartKernelFast("ios", Bundle.main.resourcePath, urls[0].path, "")
      ViewController.waitForKernelRecovery(until: ProcessInfo.processInfo.systemUptime + 3)
    }
  }

  private static func probeKernel(_ completion: @escaping (Bool) -> Void) {
    let url = URL(string: "http://127.0.0.1:6806/api/system/version")!
    let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 1)
    URLSession.shared.dataTask(with: request) { data, response, error in
      let reachable = error == nil && data != nil && (response as? HTTPURLResponse)?.statusCode == 200
      DispatchQueue.main.async { completion(reachable) }
    }.resume()
  }

  private static func waitForKernelRecovery(until deadline: TimeInterval) {
    probeKernel { reachable in
      if reachable || ProcessInfo.processInfo.systemUptime >= deadline {
        kernelRecoveryInProgress = false
        return
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
        waitForKernelRecovery(until: deadline)
      }
    }
  }

  @objc func protectedDataDidBecomeUnavailable(_ notification: NSNotification!) {
    ViewController.syWebView.evaluateJavaScript(
      "window.lockscreenByMode && window.lockscreenByMode()")
  }

  private func printDynamicHTML(_ htmlContent: String) {
    let argument = htmlContent.split(separator: "​")
    self.printTitle = String(argument[0])
    printWebView = WKWebView()
    printWebView?.navigationDelegate = self
    printWebView?.loadHTMLString(String(argument[1]), baseURL: nil)
  }

  func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
    if webView == ViewController.syWebView {
      keyboardShowed = false
      keyboardEndFrame = nil
      view.setNeedsLayout()
      view.layoutIfNeeded()
    }
  }

  func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
    guard let url = webView.url,
      isLocalKernelURL(url), !isBootDocument(url)
    else {
      return
    }
    if webView == bootWebView {
      bootProgressMonitorActive = false
      bootProgressTask?.cancel()
      bootProgressTask = nil
      kernelBootCompleted = true
      mainPageNavigationStarted = false
      mainPageReady = false
      navigateToMainPage()
    } else if webView == ViewController.syWebView {
      mainPageNavigationStarted = true
      mainPageReady = false
      mainPageStartupStage = ""
      scheduleMainPageWatchdog()
    }
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    if webView == bootWebView {
      cancelWebViewRecovery()
      if let url = webView.url, isLocalKernelURL(url),
        !isBootDocument(url)
      {
        bootProgressMonitorActive = false
        bootProgressTask?.cancel()
        bootProgressTask = nil
        kernelBootCompleted = true
        mainPageNavigationStarted = false
        navigateToMainPage()
      }
    } else if webView == ViewController.syWebView {
      windowControlInsetsPayload = nil
      view.setNeedsLayout()
      cancelWebViewRecovery()
      if isReadyMainPage(webView.url) {
        Task { await IAPManager.shared.restoreAITransactions() }
        bootProgressMonitorActive = false
        bootProgressTask?.cancel()
        bootProgressTask = nil
        kernelBootCompleted = true
        mainPageNavigationStarted = true
        forceDefaultBootAppearance = false
      }
      ViewController.flushOIDCCallback()
    }
    // 确保是我们用于打印的那个 webView 实例完成了加载
    if webView == self.printWebView {
      initiatePrintInteraction()
    }
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    if webView == ViewController.syWebView || webView == bootWebView {
      scheduleWebViewRecovery(error: error)
    }
  }

  func webView(
    _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) {
    if webView == ViewController.syWebView || webView == bootWebView {
      scheduleWebViewRecovery(error: error)
    }
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    guard webView == ViewController.syWebView || webView == bootWebView else {
      return
    }
    let recoverLoadedPage = mainPageReady
    forceDefaultBootAppearance = !kernelBootCompleted
    mainPageNavigationStarted = false
    mainPageReady = false
    scheduleWebViewRecovery(recoverLoadedPage: recoverLoadedPage)
  }

  private func initiatePrintInteraction() {
    guard let printWebView = self.printWebView else { return }

    let printInteractionController = UIPrintInteractionController.shared
    printInteractionController.delegate = self
    printInteractionController.printFormatter = printWebView.viewPrintFormatter()

    let printInfo = UIPrintInfo(dictionary: nil)
    printInfo.outputType = .general
    printInfo.jobName = self.printTitle
    printInteractionController.printInfo = printInfo

    let completionHandler: UIPrintInteractionController.CompletionHandler = {
      [weak self] (controller, success, error) in
      self?.printTitle = ""
      self?.printWebView = nil
    }

    // 根据设备类型显示打印对话框，并传入完成处理程序
    if UIDevice.current.userInterfaceIdiom == .pad {
      printInteractionController.present(
        from: self.view.bounds, in: self.view, animated: true, completionHandler: completionHandler)
    } else {
      printInteractionController.present(animated: true, completionHandler: completionHandler)
    }
  }

  func sendNotification(
    channel: String, title: String, body: String, delayInSeconds: Int,
    completion: @escaping (Int64) -> Void
  ) {
    let center = UNUserNotificationCenter.current()
    let category = UNNotificationCategory(
      identifier: channel, actions: [], intentIdentifiers: [], options: [])
    center.setNotificationCategories([category])
    center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
      guard granted else {
        completion(-1)
        return
      }

      let notificationID = Int64(Date().timeIntervalSince1970 * 1000)
      let content = UNMutableNotificationContent()
      content.title = title
      content.body = body
      content.sound = .default
      content.categoryIdentifier = channel

      var trigger: UNNotificationTrigger? = nil
      if delayInSeconds > 0 {
        trigger = UNTimeIntervalNotificationTrigger(
          timeInterval: TimeInterval(delayInSeconds), repeats: false)
      }

      let request = UNNotificationRequest(
        identifier: String(notificationID), content: content, trigger: trigger)

      center.add(request) { error in
        completion(error == nil ? notificationID : -1)
      }
    }
  }

  func cancelNotification(id: Int) {
    let identifier = String(id)
    let center = UNUserNotificationCenter.current()
    center.removePendingNotificationRequests(withIdentifiers: [identifier])
    center.removeDeliveredNotifications(withIdentifiers: [identifier])
  }

  func saveExportFile(uri: String, requestID: String) {
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      self?.saveExportFileInBackground(uri: uri, requestID: requestID)
    }
  }

  func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
    return view.window ?? ASPresentationAnchor()
  }

  static func handleWorkspaceURL(_ url: URL) {
    pendingWorkspaceURLs.append(url.absoluteString)
    flushWorkspaceURLs()
  }

  // 认证页也会上报就绪，只有编辑器可以接收链接。逐条投递，页面重载时保留尚未接收的链接。
  private static func flushWorkspaceURLs(retry: Int = 0) {
    // 新页面可能先就绪，旧页面的回调随后才报告失败。记住这次通知，避免队首链接一直等待。
    if deliveringWorkspaceURL {
      workspaceURLFlushRequested = true
      return
    }
    guard let next = pendingWorkspaceURLs.first,
      let controller = syWebView.navigationDelegate as? ViewController, controller.mainPageReady,
      let url = syWebView.url, let page = controller.workspaceBridgePage(url), page != .signIn,
      let encoded = try? JSONEncoder().encode(next),
      let argument = String(data: encoded, encoding: .utf8)
    else { return }
    deliveringWorkspaceURL = true
    workspaceURLFlushRequested = false
    let script = """
      (() => {
        if (!window.siyuan?.isReady || typeof window.openFileByURL !== 'function') return false;
        window.openFileByURL(\(argument));
        return true;
      })()
      """
    syWebView.evaluateJavaScript(script) { result, error in
      deliveringWorkspaceURL = false
      if error == nil && result as? Bool == true {
        pendingWorkspaceURLs.removeFirst()
        flushWorkspaceURLs()
      } else if workspaceURLFlushRequested {
        flushWorkspaceURLs()
      } else if retry < 3 {
        // 编辑器刚就绪时桥接函数可能尚未挂载。重试仍须通过当前页面检查，未接收的链接留待下次就绪。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
          guard !deliveringWorkspaceURL, pendingWorkspaceURLs.first == next else { return }
          flushWorkspaceURLs(retry: retry + 1)
        }
      }
    }
  }

  static func handleOIDCCallback(_ url: URL) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async {
        ViewController.handleOIDCCallback(url)
      }
      return
    }
    guard url.scheme?.lowercased() == "siyuan", url.host == nil,
      url.path == "/oidc-callback"
    else {
      return
    }
    pendingOIDCCallback = url.absoluteString
    flushOIDCCallback()
  }

  private static func showOIDCAuthError(_ message: String) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async {
        ViewController.showOIDCAuthError(message)
      }
      return
    }
    guard let encoded = try? JSONEncoder().encode(message),
      let argument = String(data: encoded, encoding: .utf8)
    else {
      return
    }
    syWebView.evaluateJavaScript("window.handleOIDCAuthError && window.handleOIDCAuthError(\(argument))")
  }

  private static func flushOIDCCallback() {
    guard !oidcCallbackDelivering, let callback = pendingOIDCCallback,
      let encoded = try? JSONEncoder().encode(callback),
      let argument = String(data: encoded, encoding: .utf8)
    else {
      return
    }
    oidcCallbackDelivering = true
    let script = "(() => { if (typeof window.handleOIDCCallback !== 'function') { return false; } "
      + "window.handleOIDCCallback(\(argument)); return true; })()"
    syWebView.evaluateJavaScript(script) { result, error in
      oidcCallbackDelivering = false
      if error == nil && result as? Bool == true {
        pendingOIDCCallback = nil
      }
    }
  }

  private func exportCacheRoot() -> URL {
    return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("export", isDirectory: true)
  }

  private func cleanupStaleExportCache() {
    let fileManager = FileManager.default
    let cacheRoot = exportCacheRoot()
    try? fileManager.removeItem(at: cacheRoot)
    try? fileManager.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
  }

  private func saveExportFileInBackground(uri: String, requestID: String) {
    let leaseJSON = Iosk.MobileAcquireExportFile(uri)
    guard !leaseJSON.isEmpty,
      let leaseData = leaseJSON.data(using: .utf8),
      let lease = try? JSONSerialization.jsonObject(with: leaseData) as? [String: Any],
      let leaseID = lease["leaseID"] as? String,
      !leaseID.isEmpty,
      leaseID.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil
    else {
      Iosk.MobileShowMsg(Iosk.MobileLanguage(291), 5000)
      notifyExportFileResult(requestID: requestID, status: "error", name: "")
      return
    }
    var releaseLease = true
    var cleanupDir: URL?
    defer {
      if releaseLease {
        if let cleanupDir = cleanupDir {
          try? FileManager.default.removeItem(at: cleanupDir)
        }
        Iosk.MobileReleaseExportFile(leaseID)
      }
    }
    guard let srcPath = lease["path"] as? String, !srcPath.isEmpty,
      let expectedSize = (lease["size"] as? NSNumber)?.int64Value
    else {
      Iosk.MobileShowMsg(Iosk.MobileLanguage(291), 5000)
      notifyExportFileResult(requestID: requestID, status: "error", name: "")
      return
    }

    let fileManager = FileManager.default
    let rawName = (lease["name"] as? String) ?? "export"
    var fileName = (rawName as NSString).lastPathComponent
    if fileName.isEmpty || fileName == "." || fileName == ".." {
      fileName = "export"
    }
    let cacheDir = exportCacheRoot().appendingPathComponent(leaseID, isDirectory: true)
    cleanupDir = cacheDir
    let destURL = cacheDir.appendingPathComponent(fileName, isDirectory: false)
    do {
      try fileManager.createDirectory(at: cacheDir, withIntermediateDirectories: true)
      try fileManager.setAttributes(
        [.protectionKey: FileProtectionType.complete], ofItemAtPath: cacheDir.path)
      try fileManager.copyItem(at: URL(fileURLWithPath: srcPath), to: destURL)
      try fileManager.setAttributes(
        [.protectionKey: FileProtectionType.complete], ofItemAtPath: destURL.path)
      let sourceAttributes = try fileManager.attributesOfItem(atPath: srcPath)
      let destinationAttributes = try fileManager.attributesOfItem(atPath: destURL.path)
      let sourceSize = (sourceAttributes[.size] as? NSNumber)?.int64Value
      let destinationSize = (destinationAttributes[.size] as? NSNumber)?.int64Value
      guard sourceSize == expectedSize, destinationSize == expectedSize else {
        throw CocoaError(.fileReadCorruptFile)
      }
    } catch {
      Iosk.MobileShowMsg(Iosk.MobileLanguage(290), 5000)
      notifyExportFileResult(requestID: requestID, status: "error", name: "")
      return
    }

    releaseLease = false
    DispatchQueue.main.async { [weak self] in
      let cleanup = {
        try? fileManager.removeItem(at: cacheDir)
        Iosk.MobileReleaseExportFile(leaseID)
      }
      guard let self = self else {
        cleanup()
        return
      }
      guard self.presentedViewController == nil else {
        cleanup()
        Iosk.MobileShowMsg(Iosk.MobileLanguage(290), 5000)
        self.notifyExportFileResult(requestID: requestID, status: "error", name: "")
        return
      }
      let activityVC = UIActivityViewController(
        activityItems: [destURL], applicationActivities: nil)

      if UIDevice.current.userInterfaceIdiom == .pad {
        activityVC.popoverPresentationController?.sourceView = self.view
        activityVC.popoverPresentationController?.sourceRect = CGRect(
          x: self.view.bounds.midX, y: self.view.bounds.midY, width: 0, height: 0)
      }

      activityVC.completionWithItemsHandler = { [weak self] _, completed, _, error in
        cleanup()
        if error != nil {
          Iosk.MobileShowMsg(Iosk.MobileLanguage(290), 5000)
          self?.notifyExportFileResult(requestID: requestID, status: "error", name: "")
        } else if completed {
          self?.notifyExportFileResult(requestID: requestID, status: "success", name: fileName)
        } else {
          self?.notifyExportFileResult(requestID: requestID, status: "canceled", name: "")
        }
      }

      self.present(activityVC, animated: true)
    }
  }

  private func notifyExportFileResult(requestID: String, status: String, name: String) {
    guard !requestID.isEmpty else {
      return
    }
    var result = ["status": status]
    if !name.isEmpty {
      result["name"] = name
    }
    guard let resultData = try? JSONSerialization.data(withJSONObject: result),
      let resultJSON = String(data: resultData, encoding: .utf8),
      let argumentsData = try? JSONSerialization.data(withJSONObject: [requestID, resultJSON]),
      let argumentsJSON = String(data: argumentsData, encoding: .utf8)
    else {
      return
    }
    DispatchQueue.main.async {
      ViewController.syWebView.evaluateJavaScript(
        "window.handleSaveExportFileResult && window.handleSaveExportFileResult.apply(null, \(argumentsJSON));")
    }
  }
}

private enum PhotoPickerError: Error {
  case unavailable
  case tooLarge
  case cancelled
}

// 将加载完成和取消汇合到一次 continuation 恢复，兼容 Progress 晚于取消返回。
private final class PhotoProviderLoad<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<Value, Error>?
  private var pendingResult: Result<Value, Error>?
  private var progress: Progress?
  private var completed = false
  private var cancelled = false

  func setContinuation(_ continuation: CheckedContinuation<Value, Error>) -> Bool {
    lock.lock()
    if completed {
      let result = pendingResult!
      pendingResult = nil
      lock.unlock()
      continuation.resume(with: result)
      return false
    }
    self.continuation = continuation
    lock.unlock()
    return true
  }

  func setProgress(_ progress: Progress) {
    lock.lock()
    let shouldCancel = cancelled
    if !completed { self.progress = progress }
    lock.unlock()
    if shouldCancel { progress.cancel() }
  }

  func finish(_ result: Result<Value, Error>) {
    lock.lock()
    guard !completed else {
      lock.unlock()
      return
    }
    completed = true
    let continuation = self.continuation
    self.continuation = nil
    progress = nil
    if continuation == nil { pendingResult = result }
    lock.unlock()
    continuation?.resume(with: result)
  }

  func cancel() {
    lock.lock()
    guard !completed else {
      lock.unlock()
      return
    }
    completed = true
    cancelled = true
    let progress = self.progress
    let continuation = self.continuation
    self.progress = nil
    self.continuation = nil
    if continuation == nil { pendingResult = .failure(CancellationError()) }
    lock.unlock()
    progress?.cancel()
    continuation?.resume(throwing: CancellationError())
  }
}

// PhotoKit 分段交付原始资源，超过上限或取消时及时停止下载，不创建应用明文临时文件。
private final class PhotoResourceRead: @unchecked Sendable {
  private let lock = NSLock()
  private var bytes = Data()
  private var requestID: PHAssetResourceDataRequestID?
  private var failure: Error?

  func setRequestID(_ id: PHAssetResourceDataRequestID) {
    lock.lock()
    requestID = id
    let stopped = failure != nil
    lock.unlock()
    if stopped { PHAssetResourceManager.default().cancelDataRequest(id) }
  }

  func append(_ chunk: Data) {
    lock.lock()
    if failure == nil {
      if bytes.count + chunk.count > 64 * 1024 * 1024 {
        failure = PhotoPickerError.tooLarge
        bytes.removeAll()
      } else {
        bytes.append(chunk)
      }
    }
    let cancelID = failure != nil ? requestID : nil
    lock.unlock()
    if let id = cancelID { PHAssetResourceManager.default().cancelDataRequest(id) }
  }

  func cancel() {
    lock.lock()
    failure = PhotoPickerError.cancelled
    bytes.removeAll()
    let id = requestID
    lock.unlock()
    if let id = id { PHAssetResourceManager.default().cancelDataRequest(id) }
  }

  func finish(_ error: Error?) -> Result<Data, Error> {
    lock.lock()
    defer { lock.unlock() }
    if let error = failure ?? error { return .failure(error) }
    return .success(bytes)
  }
}

extension ViewController: PHPickerViewControllerDelegate {
  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    guard let requestID = photoPickerRequestID else { return }
    if results.isEmpty {
      finishPhotoPicker([], error: nil, requestID: requestID)
      return
    }
    let timeout = DispatchWorkItem { [weak self] in
      self?.finishPhotoPicker(nil, error: "Photo import timed out", requestID: requestID)
    }
    photoPickerTimeout = timeout
    DispatchQueue.main.asyncAfter(deadline: .now() + 120, execute: timeout)
    photoPickerTask = Task { @MainActor [weak self] in
      guard let self = self else { return }
      do {
        var files = [[String: String]]()
        var totalBytes = 0
        for result in results {
          try Task.checkCancellation()
          let provider = result.itemProvider
          if provider.canLoadObject(ofClass: PHLivePhoto.self) {
            let livePhoto = try await self.loadLivePhoto(provider)
            let resources = PHAssetResource.assetResources(for: livePhoto)
            guard let photo = resources.first(where: { $0.type == .photo }),
              let video = resources.first(where: { $0.type == .pairedVideo })
            else { throw PhotoPickerError.unavailable }
            let pair = UUID().uuidString
            for (resource, kind) in [(photo, "photo"), (video, "video")] {
              let data = try await self.readPhotoResource(resource)
              try Task.checkCancellation()
              totalBytes += data.count
              guard totalBytes <= 64 * 1024 * 1024 else { throw PhotoPickerError.tooLarge }
              files.append([
                "name": resource.originalFilename,
                "mimeType": UTType(resource.uniformTypeIdentifier)?.preferredMIMEType ?? "application/octet-stream",
                "data": data.base64EncodedString(), "pair": pair, "kind": kind,
              ])
            }
          } else {
            guard let identifier = provider.registeredTypeIdentifiers.first(where: {
              UTType($0)?.conforms(to: .image) == true
            }) else { throw PhotoPickerError.unavailable }
            let data = try await self.loadPhotoData(provider, identifier: identifier)
            try Task.checkCancellation()
            totalBytes += data.count
            guard totalBytes <= 64 * 1024 * 1024 else { throw PhotoPickerError.tooLarge }
            let type = UTType(identifier)
            var name = provider.suggestedName ?? UUID().uuidString
            if URL(fileURLWithPath: name).pathExtension.isEmpty {
              name += "." + (type?.preferredFilenameExtension ?? "jpg")
            }
            files.append([
              "name": name, "mimeType": type?.preferredMIMEType ?? "application/octet-stream",
              "data": data.base64EncodedString(), "pair": "", "kind": "photo",
            ])
          }
        }
        self.finishPhotoPicker(files, error: nil, requestID: requestID)
      } catch {
        self.finishPhotoPicker(nil, error: "Unable to import original photo resources", requestID: requestID)
      }
    }
  }

  private func loadLivePhoto(_ provider: NSItemProvider) async throws -> PHLivePhoto {
    let state = PhotoProviderLoad<PHLivePhoto>()
    return try await withTaskCancellationHandler(operation: {
      try await withCheckedThrowingContinuation { continuation in
        guard state.setContinuation(continuation) else { return }
        let progress = provider.loadObject(ofClass: PHLivePhoto.self) { object, error in
          if let photo = object as? PHLivePhoto {
            state.finish(.success(photo))
          } else {
            state.finish(.failure(error ?? PhotoPickerError.unavailable))
          }
        }
        state.setProgress(progress)
      }
    }, onCancel: { state.cancel() })
  }

  private func loadPhotoData(_ provider: NSItemProvider, identifier: String) async throws -> Data {
    let state = PhotoProviderLoad<Data>()
    return try await withTaskCancellationHandler(operation: {
      try await withCheckedThrowingContinuation { continuation in
        guard state.setContinuation(continuation) else { return }
        let progress = provider.loadDataRepresentation(forTypeIdentifier: identifier) { data, error in
          if let data = data, data.count <= 64 * 1024 * 1024 {
            state.finish(.success(data))
          } else {
            state.finish(.failure(error ?? PhotoPickerError.tooLarge))
          }
        }
        state.setProgress(progress)
      }
    }, onCancel: { state.cancel() })
  }

  private func readPhotoResource(_ resource: PHAssetResource) async throws -> Data {
    let state = PhotoResourceRead()
    return try await withTaskCancellationHandler(operation: {
      try await withCheckedThrowingContinuation { continuation in
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        let id = PHAssetResourceManager.default().requestData(for: resource, options: options,
          dataReceivedHandler: { state.append($0) }, completionHandler: { error in
            continuation.resume(with: state.finish(error))
          })
        state.setRequestID(id)
      }
    }, onCancel: { state.cancel() })
  }
}

extension UIColor {
  convenience init?(hexString: String?, isDarkMode: Bool) {
    let input = (hexString ?? "")
      .replacingOccurrences(of: "#", with: "")
      .uppercased()
    var alpha: CGFloat = 1.0
    var red: CGFloat = 0
    var green: CGFloat = 0
    var blue: CGFloat = 0
    switch input.count {
    case 3 /* #RGB */:
      red = Self.colorComponent(from: input, start: 0, length: 1)
      green = Self.colorComponent(from: input, start: 1, length: 1)
      blue = Self.colorComponent(from: input, start: 2, length: 1)
    case 4 /* #RGBA（CSS Color 4，alpha 在末尾，与 8 位 RRGGBBAA 一致）*/:
      red = Self.colorComponent(from: input, start: 0, length: 1)
      green = Self.colorComponent(from: input, start: 1, length: 1)
      blue = Self.colorComponent(from: input, start: 2, length: 1)
      alpha = Self.colorComponent(from: input, start: 3, length: 1)
    case 6 /* #RRGGBB */:
      red = Self.colorComponent(from: input, start: 0, length: 2)
      green = Self.colorComponent(from: input, start: 2, length: 2)
      blue = Self.colorComponent(from: input, start: 4, length: 2)
    case 8 /* #RRGGBBAA（siyuan rgbaToHex 输出格式）*/:
      red = Self.colorComponent(from: input, start: 0, length: 2)
      green = Self.colorComponent(from: input, start: 2, length: 2)
      blue = Self.colorComponent(from: input, start: 4, length: 2)
      alpha = Self.colorComponent(from: input, start: 6, length: 2)
    default:
      // 非法/空值：退化为与外观方向一致的中性色（亮=白、暗=#1e1e1e）
      let fallback = isDarkMode ? "1e1e1e" : "ffffff"
      red = Self.colorComponent(from: fallback, start: 0, length: 2)
      green = Self.colorComponent(from: fallback, start: 2, length: 2)
      blue = Self.colorComponent(from: fallback, start: 4, length: 2)
    }
    self.init(red: red, green: green, blue: blue, alpha: alpha)
  }

  static func colorComponent(from string: String!, start: Int, length: Int) -> CGFloat {
    let substring = (string as NSString)
      .substring(with: NSRange(location: start, length: length))
    let fullHex = length == 2 ? substring : "\(substring)\(substring)"
    var hexComponent: UInt64 = 0
    Scanner(string: fullHex)
      .scanHexInt64(&hexComponent)
    return CGFloat(Double(hexComponent) / 255.0)
  }
}

extension ViewController: WKUIDelegate {
  @available(iOS 15.0, *)
  func webView(
    _ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
    initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
    decisionHandler: @escaping (WKPermissionDecision) -> Void
  ) {
    let trusted = webView === ViewController.syWebView && frame.isMainFrame
      && origin.protocol == "http" && origin.host == "127.0.0.1" && origin.port == 6806
      && frame.securityOrigin.protocol == origin.protocol && frame.securityOrigin.host == origin.host
      && frame.securityOrigin.port == origin.port
      && webView.url.map { isLocalKernelURL($0) } == true
    let microphoneGranted: Bool
    if #available(iOS 17.0, *) {
      microphoneGranted = AVAudioApplication.shared.recordPermission == .granted
    } else {
      microphoneGranted = AVAudioSession.sharedInstance().recordPermission == .granted
    }
    decisionHandler(trusted && type == .microphone && microphoneGranted ? .grant : .prompt)
  }

  @available(iOS 16.4, *)
  func webView(_ webView: WKWebView, willPresentEditMenuWithAnimator animator: UIEditMenuInteractionAnimating) {
    guard webView === ViewController.syWebView else { return }
    webEditMenuVisible = true
    notifyNativeTextMenuWillPresent()
  }

  @available(iOS 16.4, *)
  func webView(_ webView: WKWebView, willDismissEditMenuWithAnimator animator: UIEditMenuInteractionAnimating) {
    guard webView === ViewController.syWebView else { return }
    webEditMenuVisible = false
  }
}

@available(iOS 16.0, *)
extension ViewController: UIEditMenuInteractionDelegate {
  func editMenuInteraction(
    _ interaction: UIEditMenuInteraction, targetRectFor configuration: UIEditMenuConfiguration
  ) -> CGRect {
    return textMenuRect
  }

  func editMenuInteraction(
    _ interaction: UIEditMenuInteraction, willPresentMenuFor configuration: UIEditMenuConfiguration,
    animator: UIEditMenuInteractionAnimating
  ) {
    textMenuVisible = true
    notifyNativeTextMenuWillPresent()
  }

  func editMenuInteraction(
    _ interaction: UIEditMenuInteraction, willDismissMenuFor configuration: UIEditMenuConfiguration,
    animator: UIEditMenuInteractionAnimating
  ) {
    textMenuVisible = false
  }
}

private final class InputAccessoryHackHelper: NSObject {
  @objc var inputAccessoryView: AnyObject? { return nil }
}

extension WKWebView {
  func hack_removeInputAccessory() {
    guard
      let target = scrollView.subviews.first(where: {
        String(describing: type(of: $0)).hasPrefix("WKContent")
      }), let superclass = target.superclass
    else {
      return
    }

    let noInputAccessoryViewClassName = "\(superclass)_NoInputAccessoryView"
    var newClass: AnyClass? = NSClassFromString(noInputAccessoryViewClassName)

    if newClass == nil, let targetClass = object_getClass(target),
      let classNameCString = noInputAccessoryViewClassName.cString(using: .ascii)
    {
      newClass = objc_allocateClassPair(targetClass, classNameCString, 0)

      if let newClass = newClass {
        objc_registerClassPair(newClass)
      }
    }

    guard let noInputAccessoryClass = newClass,
      let originalMethod = class_getInstanceMethod(
        InputAccessoryHackHelper.self,
        #selector(getter: InputAccessoryHackHelper.inputAccessoryView))
    else {
      return
    }
    class_addMethod(
      noInputAccessoryClass.self, #selector(getter: InputAccessoryHackHelper.inputAccessoryView),
      method_getImplementation(originalMethod), method_getTypeEncoding(originalMethod))
    object_setClass(target, noInputAccessoryClass)
  }
}

private struct WorkspaceChoice: Decodable {
  let name: String
  let recent: Bool
}

private struct WorkspacePicker: View {
  enum Target {
    case registered(String)
    case defaultWorkspace
  }

  let choices: [WorkspaceChoice]
  let reload: () -> Void
  let choose: (Target) -> Void

  var body: some View {
    ScrollView {
      VStack(spacing: 32) {
        Image("WorkspaceLogo")
          .resizable().scaledToFit().frame(width: 72, height: 72)
          .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
          .accessibilityLabel(Text("workspaceChoice"))
        VStack(spacing: 0) {
          if choices.isEmpty {
            Text("workspaceChoiceError").padding()
            Button("workspaceDefault") { choose(.defaultWorkspace) }
              .frame(minHeight: 48)
            Button("startupReload", action: reload)
              .frame(minHeight: 48)
          }
          ForEach(choices, id: \.name) { choice in
            if choice.name != choices.first?.name {
              Divider().padding(.leading, 56)
            }
            Button {
              choose(.registered(choice.name))
            } label: {
              HStack(spacing: 12) {
                Image(systemName: "folder").frame(width: 24).foregroundColor(.blue)
                  .accessibilityHidden(true)
                Text(verbatim: choice.name).foregroundColor(.primary).multilineTextAlignment(.leading)
                  .frame(maxWidth: .infinity, alignment: .leading)
                if choice.recent {
                  Text("workspaceRecent").font(.caption.weight(.medium)).foregroundColor(.blue)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Color.blue.opacity(0.12), in: Capsule())
                }
                Image(systemName: "chevron.forward").font(.footnote.weight(.semibold))
                  .foregroundColor(.secondary).accessibilityHidden(true)
              }
              .padding(.horizontal, 16).padding(.vertical, 14)
              .frame(minHeight: 68).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
          }
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
      }
      .frame(maxWidth: 520)
      .padding(.horizontal, 18).padding(.top, 64).padding(.bottom, 32)
      .frame(maxWidth: .infinity)
    }
    .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
  }
}
