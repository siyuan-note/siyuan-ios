const assert = require("node:assert/strict");
const {readFileSync} = require("node:fs");
const {join} = require("node:path");
const {test} = require("node:test");
const {runInNewContext} = require("node:vm");

const source = readFileSync(join(__dirname, "../siyuan-ios/ViewController.swift"), "utf8");
const monitor = source.slice(source.indexOf("private func pollMainPageReadiness"));
const script = monitor.match(/evaluateJavaScript\("""([\s\S]*?)"""\)/)[1];
const status = (isReady, failed, pathname = "/stage/build/mobile/", stage = "") => JSON.parse(JSON.stringify(runInNewContext(script, {
    window: {siyuan: isReady === undefined ? undefined : {isReady}},
    location: {pathname},
    document: {documentElement: {getAttribute: name => name === "data-startup-stage" ? stage : failed ? "failed" : "loading"}},
})));

test("HTML navigation alone does not acknowledge frontend startup", () => {
    assert.deepEqual(status(undefined, false), {ready: false, failed: false, stage: ""});
    assert.deepEqual(status(false, false), {ready: false, failed: false, stage: ""});
    const navigation = source.slice(source.indexOf("func webView(_ webView: WKWebView, didFinish"),
        source.indexOf("func webView(_ webView: WKWebView, didFail"));
    assert.doesNotMatch(navigation, /removeBootWebView\(/, "the original boot page remains until the readiness poll succeeds");
});

test("frontend completion and visible failure stop native startup monitoring separately", () => {
    assert.deepEqual(status(true, false), {ready: true, failed: false, stage: ""});
    assert.deepEqual(status(false, true), {ready: false, failed: true, stage: ""});
});

test("the authentication page can be used before application initialization", () => {
    assert.deepEqual(status(undefined, false, "/check-auth"), {ready: true, failed: false, stage: ""});
});

test("startup progress is available for renewing the native deadline", () => {
    assert.deepEqual(status(false, false, "/stage/build/mobile/", "engine"), {ready: false, failed: false, stage: "engine"});
});

test("foreground activation and manual retry share the recovery gate after cold boot", () => {
    const manualRetry = source.slice(source.indexOf("case .startKernelFast:"), source.indexOf("case .changeStatusBar:"));
    const foreground = source.slice(source.indexOf("@objc func willEnterForeground"), source.indexOf("private func recoverKernelIfNeeded"));
    const recovery = source.slice(source.indexOf("private func recoverKernelIfNeeded"), source.indexOf("private static func probeKernel"));
    assert.match(manualRetry, /recoverKernelIfNeeded\(\)/);
    assert.match(foreground, /recoverKernelIfNeeded\(\)/);
    assert.match(recovery, /guard kernelBootCompleted, !ViewController\.kernelRecoveryInProgress else \{ return \}\s+ViewController\.kernelRecoveryInProgress = true\s+ViewController\.probeKernel/);
    assert.match(recovery, /guard !reachable else \{\s+ViewController\.kernelRecoveryInProgress = false\s+return\s+\}[\s\S]*Iosk\.MobileStartKernelFast/);
    assert.equal((source.match(/Iosk\.MobileStartKernelFast\(/g) || []).length, 1);
});

test("recovery waits for the asynchronous listener or a deadline before accepting another retry", () => {
    const recovery = source.slice(source.indexOf("private func recoverKernelIfNeeded"), source.indexOf("@objc func protectedDataDidBecomeUnavailable"));
    const wait = recovery.slice(recovery.indexOf("private static func waitForKernelRecovery"));
    assert.match(recovery, /Iosk\.MobileStartKernelFast[^\n]+\n\s+ViewController\.waitForKernelRecovery\(until: ProcessInfo\.processInfo\.systemUptime \+ \d+\)/);
    assert.match(wait, /if reachable \|\| ProcessInfo\.processInfo\.systemUptime >= deadline \{\s+kernelRecoveryInProgress = false\s+return\s+\}/);
    assert.match(wait, /DispatchQueue\.main\.asyncAfter[\s\S]*waitForKernelRecovery\(until: deadline\)/);
});

test("cold launch waits for a workspace before starting the kernel and startup deadline", () => {
    const startup = source.slice(source.indexOf("override func viewDidLoad"), source.indexOf("override func viewDidLayoutSubviews"));
    assert.ok(startup.includes("prepareWorkspace(url)"));
    assert.ok(startup.indexOf("MobileWorkspaceChoices") < startup.indexOf("initKernel()"));
    assert.match(startup, /case \.registered\(let name\):\s+selected = Iosk\.MobileChooseWorkspace\("ios", base, name\)/);
    assert.match(startup, /case \.defaultWorkspace:\s+selected = Iosk\.MobileChooseDefaultWorkspace\("ios", base\)/);
    assert.match(startup, /if selected \{\s+self\.removeWorkspacePicker\(\)\s+self\.beginWorkspaceBoot\(url\)\s+\} else \{[\s\S]*?self\?\.reloadWorkspaces\(url\)/);
    assert.match(startup, /if retry \|\| choices\?\.isEmpty != true \{/);
    assert.match(startup, /private func reloadWorkspaces[\s\S]*?prepareWorkspace\(url, retry: true\)/);
    assert.match(source, /if choices\.isEmpty \{[\s\S]*?Button\("workspaceDefault"\) \{ choose\(\.defaultWorkspace\) \}[\s\S]*?Button\("startupReload", action: reload\)/);
    const begin = startup.slice(startup.indexOf("private func beginWorkspaceBoot"));
    assert.match(begin, /startupStartedAt = Date\(\)[\s\S]+?!Iosk\.MobileIsHttpServing\(\)[\s\S]+?initKernel\(\)[\s\S]+?loadBootPage\(url\)[\s\S]+?startBootProgressMonitor\(\)/);
});

test("links wait for the workspace editor on both cold launch and activation", () => {
    const scene = readFileSync(join(__dirname, "../siyuan-ios/SceneDelegate.swift"), "utf8");
    const routing = scene.slice(scene.indexOf("willConnectTo session:"), scene.indexOf("private func isOIDCCallback"));
    assert.match(routing, /ViewController\.handleWorkspaceURL\(context\.url\)/);
    assert.match(routing, /ViewController\.handleWorkspaceURL\(url\)/);
    assert.doesNotMatch(routing, /asyncAfter|openFileByURL/);
    const delivery = source.slice(source.indexOf("static func handleWorkspaceURL"), source.indexOf("static func handleOIDCCallback"));
    assert.match(delivery, /pendingWorkspaceURLs\.append\(url\.absoluteString\)\s+flushWorkspaceURLs\(\)/);
    assert.match(delivery, /if deliveringWorkspaceURL \{\s*workspaceURLFlushRequested = true[\s\S]*controller\.mainPageReady[\s\S]*workspaceBridgePage\(url\), page != \.signIn/);
    assert.match(monitor, /self\.mainPageReady = result\["ready"\][\s\S]*?ViewController\.flushWorkspaceURLs\(\)/);
    assert.match(delivery, /if error == nil && result as\? Bool == true \{\s+pendingWorkspaceURLs\.removeFirst\(\)\s+flushWorkspaceURLs\(\)/);
    assert.match(delivery, /else if workspaceURLFlushRequested \{\s*flushWorkspaceURLs\(\)/);
    assert.match(delivery, /else if retry < 3[\s\S]*?pendingWorkspaceURLs\.first == next[\s\S]*?flushWorkspaceURLs\(retry: retry \+ 1\)/);
    const url = "siyuan://blocks/20261219160103-abcdefg?focus=1&x=%22";
    const dispatch = delivery.match(/let script = """([\s\S]*?)"""/)[1].replace("\\(argument)", JSON.stringify(url));
    const opened = [];
    const window = {openFileByURL: link => opened.push(link)};
    assert.equal(runInNewContext(dispatch, {window}), false);
    window.siyuan = {isReady: false};
    assert.equal(runInNewContext(dispatch, {window}), false);
    assert.deepEqual(opened, []);
    window.siyuan.isReady = true;
    assert.equal(runInNewContext(dispatch, {window}), true);
    assert.deepEqual(opened, [url]);
});

test("the picker uses the complete workspace name and the kernel's recent marker", () => {
    assert.match(source, /decode\(\[WorkspaceChoice\]\.self/);
    assert.match(source, /ForEach\(choices, id: \\\.name\)[\s\S]*choose\(\.registered\(choice\.name\)\)[\s\S]*if choice\.recent/);
});
