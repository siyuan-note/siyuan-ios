const assert = require("node:assert/strict");
const {execFileSync, spawnSync} = require("node:child_process");
const {readFileSync, writeFileSync, mkdtempSync, realpathSync, rmSync} = require("node:fs");
const {tmpdir} = require("node:os");
const path = require("node:path");
const {test} = require("node:test");

const source = readFileSync(path.join(__dirname, "../siyuan-ios/ViewController.swift"), "utf8").replaceAll("\r\n", "\n");
const compiler = process.env.SWIFTC || "swiftc";
const available = spawnSync(compiler, ["--version"], {windowsHide: true}).status === 0;

function extract(kind, name) {
    const match = source.match(new RegExp(`${kind} ${name}\\b[^]*?\\n${kind.endsWith("enum") ? "" : "  "}}`));
    assert.ok(match, name);
    return match[0];
}

test("both workspace script message dispatchers authorize before handling requests", () => {
    const names = [...extract("private enum", "ScriptMessageName").matchAll(/\bcase (\w+)/g)]
        .map(match => match[1]).sort();
    const registered = [...source.matchAll(/self, (?:contentWorld: \.page, )?name: ScriptMessageName\.(\w+)\.rawValue\)/g)]
        .map(match => match[1]).sort();
    assert.deepEqual(registered, names);

    const dispatchers = [...source.matchAll(/  func userContentController\([^]*?\n  }/g)].map(match => match[0]);
    assert.equal(dispatchers.length, 2);
    for (const dispatcher of dispatchers) {
        assert.match(dispatcher, /\) \{\n\s*guard let name = ScriptMessageName\(rawValue: message\.name\),\s*(?:let page = )?authorizedWorkspaceBridgePage\(message, name: name\)/);
    }
    assert.match(dispatchers[0], /replyHandler\(nil, "Unsupported native bridge source"\)\s+return/);
    assert.match(dispatchers[1], /case \.purchase:[^]*?guard page == \.mobileEditor,/);
});

test("workspace authorization checks the WebView, frame, origin and exact trusted pages", () => {
    const authorization = extract("private func", "authorizedWorkspaceBridgePage");
    assert.match(authorization, /let frame = message\.frameInfo\s+let origin = frame\.securityOrigin/);
    assert.match(authorization, /guard message\.webView === ViewController\.syWebView, frame\.isMainFrame,/);
    assert.match(authorization, /let frameURL = frame\.request\.url, let page = workspaceBridgePage\(frameURL\)/);
    assert.match(authorization, /workspaceBridgePage\(currentURL\) == page/);
    assert.match(authorization, /origin\.protocol == frameURL\.scheme, origin\.host == frameURL\.host, origin\.port == frameURL\.port/);
    assert.match(authorization, /if page == \.signIn \{\s*switch name \{\s*case \.changeStatusBar, \.openAuthURL, \.exit:\s*break\s*default:\s*return nil/);

    const pages = extract("private func", "workspaceBridgePage");
    assert.match(pages, /guard isLocalKernelURL\(url\), url\.user == nil, url\.password == nil/);
    assert.match(pages, /switch components\.percentEncodedPath/);
    assert.deepEqual([...pages.matchAll(/"([^"]+)"/g)].map(match => match[1]), [
        "/stage/build/mobile", "/stage/build/mobile/", "/stage/build/mobile/index.html",
        "/stage/build/desktop", "/stage/build/desktop/", "/stage/build/desktop/index.html",
        "/check-auth",
    ]);
    assert.match(pages, /default:\s*return nil/);
    assert.match(extract("private func", "isLocalKernelURL"), /url\.scheme == "http" && url\.host == "127\.0\.0\.1" && url\.port == 6806/);
});

test("the production Swift bridge policy allows the expected page and frame only", {
    skip: available ? false : "Swift compiler unavailable",
}, () => {
    // 用生产授权逻辑和 Foundation URL 解析验证来源，WebKit 对象由测试提供。
    const program = `import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
${extract("private enum", "ScriptMessageName")}
${extract("private enum", "WorkspaceBridgePage")}

struct WKSecurityOrigin {
  let \`protocol\`: String
  let host: String
  let port: Int
}
struct WKFrameInfo {
  let isMainFrame: Bool
  let request: URLRequest
  let securityOrigin: WKSecurityOrigin
}
final class WKWebView {
  var url: URL?
  var navigationDelegate: AnyObject?
  var scripts: [String] = []
  var callbacks: [(Any?, Error?) -> Void] = []

  func evaluateJavaScript(_ script: String, completionHandler: @escaping (Any?, Error?) -> Void) {
    scripts.append(script)
    callbacks.append(completionHandler)
  }
}
struct WKScriptMessage {
  let webView: WKWebView?
  let frameInfo: WKFrameInfo
}
final class ViewController {
  static let syWebView = WKWebView()
  var mainPageReady = false
  private static var pendingWorkspaceURLs: [String] = []
  private static var deliveringWorkspaceURL = false
  private static var workspaceURLFlushRequested = false
  static func notifyReady() { flushWorkspaceURLs() }
  ${extract("static func", "handleWorkspaceURL")}
  ${extract("private static func", "flushWorkspaceURLs")}
  ${extract("private func", "workspaceBridgePage")}
  ${extract("private func", "authorizedWorkspaceBridgePage")}
  ${extract("private func", "isLocalKernelURL")}

  func allows(_ name: String, _ message: WKScriptMessage) -> Bool {
    guard let name = ScriptMessageName(rawValue: name) else { return false }
    return authorizedWorkspaceBridgePage(message, name: name) != nil
  }
}

let controller = ViewController()
let workspace = ViewController.syWebView
let base = "http://127.0.0.1:6806"
let mobile = base + "/stage/build/mobile/"
let desktop = base + "/stage/build/desktop/index.html"
let signIn = base + "/check-auth?r=%2Fstage%2Fbuild%2Fmobile%2F"
let kernelOrigin = WKSecurityOrigin(protocol: "http", host: "127.0.0.1", port: 6806)

func message(
  _ caller: String?, _ mainFrame: Bool = true, _ webView: WKWebView? = workspace,
  _ origin: WKSecurityOrigin = kernelOrigin
) -> WKScriptMessage {
  var request = URLRequest(url: URL(string: "about:blank")!)
  request.url = caller.flatMap { URL(string: $0) }
  return WKScriptMessage(webView: webView, frameInfo: WKFrameInfo(
    isMainFrame: mainFrame, request: request, securityOrigin: origin))
}

workspace.url = URL(string: mobile + "?r=1")
for name in ["openMarkdownEditor", "startKernelFast", "changeStatusBar", "setClipboard", "openLink",
             "saveExportFile", "saveExportFileV2", "purchase", "print", "exit", "sendNotification",
             "cancelNotification", "vibrate", "openAuthURL", "finishKeyboardComposition", "showTextMenu", "pickPhotos"] {
  precondition(controller.allows(name, message(mobile + "?r=2#selection")), name)
  precondition(!controller.allows(name, message(mobile, false)), name)
  precondition(!controller.allows(name, message(mobile, true, WKWebView())), name)
  precondition(!controller.allows(name, message(mobile, true, nil)), name)
}
precondition(!controller.allows("unknown", message(mobile)))
precondition(!controller.allows("setClipboard", message(nil)))
for caller in [base + "/assets/example.html", base + "/appearance/boot/index.html",
               base + "/stage/build/mobile/other.html", base + "/stage/build/%6dobile/",
               "http://user@127.0.0.1:6806/stage/build/mobile/",
               "http://127.0.0.1:6807/stage/build/mobile/", "https://example.test/editor",
               "http://localhost:6806/stage/build/mobile/", desktop, signIn] {
  precondition(!controller.allows("setClipboard", message(caller)), caller)
}
for origin in [WKSecurityOrigin(protocol: "https", host: "127.0.0.1", port: 6806),
               WKSecurityOrigin(protocol: "http", host: "127.0.0.1", port: 6807),
               WKSecurityOrigin(protocol: "http", host: "localhost", port: 6806)] {
  precondition(!controller.allows("setClipboard", message(mobile, true, workspace, origin)))
}

workspace.url = URL(string: desktop)
for name in ["setClipboard", "startKernelFast", "showTextMenu", "pickPhotos"] {
  precondition(controller.allows(name, message(desktop)), name)
}
precondition(!controller.allows("openMarkdownEditor", message(desktop)))

workspace.url = URL(string: signIn)
for name in ["changeStatusBar", "openAuthURL", "exit"] {
  precondition(controller.allows(name, message(signIn)), name)
}
for name in ["setClipboard", "openLink", "purchase", "finishKeyboardComposition", "pickPhotos", "openMarkdownEditor"] {
  precondition(!controller.allows(name, message(signIn)), name)
}
workspace.url = URL(string: base + "/appearance/boot/index.html")
precondition(!controller.allows("startKernelFast", message(base + "/appearance/boot/index.html")))
workspace.url = nil
precondition(!controller.allows("setClipboard", message(mobile)))

// 选择工作空间及认证期间不消费链接。前端就绪后逐个投递，编辑器重载后重试未接收的链接。
ViewController.handleWorkspaceURL(URL(string: "siyuan://blocks/20261219160103-abcdefg")!)
workspace.navigationDelegate = controller
workspace.url = URL(string: mobile)
ViewController.notifyReady()
precondition(workspace.scripts.isEmpty)
workspace.url = URL(string: signIn)
controller.mainPageReady = true
ViewController.handleWorkspaceURL(URL(string: "siyuan://blocks/20261219160104-hijklmn")!)
precondition(workspace.scripts.isEmpty)
workspace.url = URL(string: mobile)
ViewController.notifyReady()
ViewController.notifyReady()
precondition(workspace.scripts.count == 1 && workspace.scripts[0].contains("abcdefg"))
// 新编辑器的就绪回调已到达，旧页面此时才报告投递失败。无需再发送就绪通知。
workspace.callbacks.removeFirst()(false, nil)
precondition(workspace.scripts.count == 2 && workspace.scripts[1].contains("abcdefg"))
workspace.callbacks.removeFirst()(true, nil)
precondition(workspace.scripts.count == 3 && workspace.scripts[2].contains("hijklmn"))
workspace.callbacks.removeFirst()(true, nil)
ViewController.notifyReady()
precondition(workspace.callbacks.isEmpty && workspace.scripts.count == 3)

// 旧页面先失败时，等待新编辑器就绪。延迟重试不能重复投递已经接收的链接。
ViewController.handleWorkspaceURL(URL(string: "siyuan://blocks/20261219160105-xyzabcd")!)
controller.mainPageReady = false
workspace.callbacks.removeFirst()(false, nil)
precondition(workspace.scripts.count == 4)
controller.mainPageReady = true
ViewController.notifyReady()
precondition(workspace.scripts.count == 5)
workspace.callbacks.removeFirst()(true, nil)
RunLoop.main.run(until: Date().addingTimeInterval(0.35))
precondition(workspace.scripts.count == 5 && workspace.callbacks.isEmpty)

ViewController.handleWorkspaceURL(URL(string: "siyuan://blocks/20261219160106-retryme")!)
workspace.callbacks.removeFirst()(false, nil)
RunLoop.main.run(until: Date().addingTimeInterval(0.35))
precondition(workspace.scripts.count == 7 && workspace.scripts[6].contains("retryme"))
workspace.callbacks.removeFirst()(true, nil)
`;
    const root = realpathSync(tmpdir());
    const prefix = "siyuan-ios-workspace-bridge-";
    const temporary = mkdtempSync(path.join(root, prefix));
    try {
        const input = path.join(temporary, "main.swift");
        const app = path.join(temporary, process.platform === "win32" ? "verify.exe" : "verify");
        writeFileSync(input, program, "utf8");
        execFileSync(compiler, ["-swift-version", "5", input, "-o", app]);
        execFileSync(app);
    } finally {
        const resolved = realpathSync(temporary);
        if (path.dirname(resolved) !== root || !path.basename(resolved).startsWith(prefix)) {
            throw new Error("Unexpected Swift test directory");
        }
        rmSync(resolved, {recursive: true, force: true});
    }
});
