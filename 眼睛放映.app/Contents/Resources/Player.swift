// Rebuild on macOS from the eye directory:
// swiftc -O 眼睛放映.app/Contents/Resources/Player.swift -o 眼睛放映.app/Contents/MacOS/EyePlayer
// codesign --force --sign - 眼睛放映.app
import AppKit
import WebKit

import Network

// This listener is local to this application session. Chrome opens the same control.html
// as the built-in control window. No Chrome window-management permission is involved.
final class ChromeControl {
    private let listener: NWListener
    private let identity = "eye-" + UUID().uuidString
    private let page: URL
    private let ticket = FileManager.default.temporaryDirectory.appendingPathComponent("Eye-\(UUID().uuidString).html")
    private(set) var connected = false
    private var clients: [ObjectIdentifier:NWConnection] = [:]
    private var connections = Set<ObjectIdentifier>()
    private var expiry: DispatchWorkItem?
    var ready: (() -> Void)?
    var failed: (() -> Void)?
    var changed: (() -> Void)?
    var message: (([String:Any]) -> Void)?
    var inactive: (() -> Void)?

    init(folder: URL) throws {
        page = folder.appendingPathComponent("control.html")
        let webSocket = NWProtocolWebSocket.Options()
        let secret = identity
        webSocket.autoReplyPing = true
        webSocket.maximumMessageSize = 2 * 1024 * 1024
        webSocket.setClientRequestHandler(.main) { protocols, headers in
            let fileOrigin = headers.contains { $0.name.lowercased() == "origin" && $0.value == "null" }
            guard fileOrigin && protocols == [secret] else { return .init(status:.reject, subprotocol:nil) }
            return .init(status:.accept, subprotocol:secret)
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host:"127.0.0.1",port:.any)
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at:0)
        listener = try NWListener(using:parameters)
    }

    func listen() {
        listener.newConnectionHandler = { [weak self] in self?.connect($0) }
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.ready?()
            case .failed: self.failed?()
            default: break
            }
        }
        listener.start(queue:.main)
    }

    // Launch Services strips fragments from file URLs. A one-use local redirect lets
    // Chrome keep its usual file URL and leaves the project folder untouched.
    func controllerURL() throws -> URL {
        guard let port = listener.port else { throw CocoaError(.fileNoSuchFile) }
        let target = page.absoluteString + "#eye=\(port.rawValue).\(identity)"
        let pageURL = try JSONEncoder().encode(target)
        let source = """
        <!doctype html><meta charset="utf-8"><title>眼睛控制</title><style>body{background:#000}</style>
        <script>location.replace(\(String(decoding:pageURL,as:UTF8.self)))</script>
        """
        try Data(source.utf8).write(to:ticket,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:ticket.path)
        return ticket
    }

    private func connect(_ client: NWConnection) {
        guard clients.count < 8 else { client.cancel(); return }
        let id = ObjectIdentifier(client)
        clients[id] = client
        client.stateUpdateHandler = { [weak self, weak client] state in
            guard let self, let client else { return }
            switch state {
            case .ready:
                self.expiry?.cancel()
                self.connected = true
                try? FileManager.default.removeItem(at:self.ticket)
                self.connections.insert(id)
                self.changed?()
                self.read(client)
            case .failed, .cancelled: self.remove(client)
            default: break
            }
        }
        client.start(queue:.main)
        DispatchQueue.main.asyncAfter(deadline:.now()+5) { [weak self, weak client] in
            if let self, let client, !self.connections.contains(id) { self.remove(client) }
        }
    }

    private func remove(_ client: NWConnection) {
        let id = ObjectIdentifier(client)
        guard clients.removeValue(forKey:id) != nil else { return }
        client.cancel()
        if connections.remove(id) != nil && connections.isEmpty {
            // Page reloads briefly disconnect. Keep the projector on until reconnection.
            let task = DispatchWorkItem { [weak self] in
                if let self, self.connections.isEmpty { self.inactive?() }
            }
            expiry = task
            DispatchQueue.main.asyncAfter(deadline:.now()+12,execute:task)
        }
    }

    private func read(_ client: NWConnection) {
        client.receiveMessage { [weak self, weak client] data, context, _, error in
            guard let self, let client else { return }
            guard error == nil, let info = context?.protocolMetadata(definition:NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata, info.opcode != .close else {
                self.remove(client); return
            }
            if info.opcode == .text, let data, let msg = (try? JSONSerialization.jsonObject(with:data)) as? [String:Any] {
                self.message?(msg)
            }
            if self.connections.contains(ObjectIdentifier(client)) { self.read(client) }
        }
    }

    func send(_ msg: [String:Any]) {
        guard !connections.isEmpty, let data = try? JSONSerialization.data(withJSONObject:msg) else { return }
        for id in connections {
            guard let client = clients[id] else { continue }
            let meta = NWProtocolWebSocket.Metadata(opcode:.text)
            let context = NWConnection.ContentContext(identifier:"eye",metadata:[meta])
            client.send(content:data,contentContext:context,isComplete:true,completion:.contentProcessed { [weak self,weak client] error in
                if error != nil, let client { self?.remove(client) }
            })
        }
    }

    func close() {
        expiry?.cancel()
        listener.cancel()
        for client in clients.values { client.cancel() }
        clients.removeAll()
        connections.removeAll()
        try? FileManager.default.removeItem(at:ticket)
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
    var builtIn: Bool { CGDisplayIsBuiltin(displayID) != 0 }
}

// Keep key events with the operator. The single-screen view also needs keyboard focus.
final class ProjectionWindow: NSWindow {
    var localControls = false
    override var canBecomeKey: Bool { localControls }
}

final class Player: NSObject, NSApplicationDelegate, NSWindowDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    let folder = Bundle.main.bundleURL.deletingLastPathComponent()
    let store = WKWebsiteDataStore.default()
    private var chrome: ChromeControl?
    private var chromeURL: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier:"com.google.Chrome") }
    var desk: NSWindow!
    var control: WKWebView!
    var screenWindow: NSWindow?
    var stage: WKWebView?
    var projectionID: CGDirectDisplayID?
    var lastPacket: [String: Any]?
    var singleScreen: Bool { screenWindow != nil && stage == nil }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let item = menu.addItem(withTitle: "眼睛放映", action: nil, keyEquivalent: "")
        let appMenu = NSMenu()
        appMenu.addItem(withTitle:"打开控制页", action:#selector(openControls), keyEquivalent:"o")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle:"退出眼睛放映", action:#selector(NSApplication.terminate(_:)), keyEquivalent:"q")
        item.submenu = appMenu
        NSApp.mainMenu = menu
        for file in ["control.html","eye.html"] where !FileManager.default.fileExists(atPath:folder.appendingPathComponent(file).path) {
            let alert = NSAlert()
            alert.messageText = "请将眼睛放映和 control.html、eye.html 放在同一文件夹。"
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        if chromeURL != nil && !NSEvent.modifierFlags.contains(.option) {
            do {
                let link = try ChromeControl(folder:folder)
                chrome = link
                link.ready = { [weak self] in self?.openControls() }
                link.failed = { [weak self] in self?.useBuiltIn() }
                link.changed = { [weak self] in self?.browserStatus() }
                link.message = { [weak self] in self?.handleBrowser($0) }
                link.inactive = { NSApp.terminate(nil) }
                link.listen()
                return
            } catch {}
        }
        useBuiltIn()
    }

    @objc func openControls() {
        guard chrome != nil else {
            desk?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps:true)
            return
        }
        guard let url = chromeURL, let ticket = try? chrome?.controllerURL() else { useBuiltIn(); return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([ticket], withApplicationAt:url, configuration:configuration) { [weak self] _, error in
            if error != nil { DispatchQueue.main.async { self?.useBuiltIn() } }
        }
        // Chrome can be unavailable or unable to reach the local connection. In that
        // case the original control window still works without browser permissions.
        DispatchQueue.main.asyncAfter(deadline:.now()+12) { [weak self] in
            if let self, let chrome = self.chrome, !chrome.connected { self.useBuiltIn() }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if chrome != nil || !flag { openControls() }
        return true
    }

    private func browserStatus(_ error: String = "") {
        chrome?.send(["kind":"status","mode":stage == nil ? "idle" : "external",
                      "extended":output() != nil,"error":error])
    }

    private func handleBrowser(_ data: [String:Any]) {
        guard let kind = data["kind"] as? String else { return }
        switch kind {
        case "start":
            if let packet = data["packet"] as? [String:Any] { lastPacket = packet }
            if screenWindow == nil { start() } else { browserStatus() }
        case "stop":
            if screenWindow != nil { stop() } else { browserStatus() }
        case "relay":
            if let packet = data["packet"] as? [String:Any], packet["state"] is [String:Any] {
                lastPacket = packet
                deliver(packet,to:stage)
            }
        case "status": browserStatus()
        default: break
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        chrome?.close()
    }

    private func useBuiltIn() {
        if screenWindow != nil { stop() }
        chrome?.close()
        chrome = nil
        guard desk == nil else { return }
        let initial = NSScreen.screens.first(where: { $0.builtIn }) ?? NSScreen.screens[0]
        let area = initial.visibleFrame
        let size = NSSize(width:min(1240,area.width * 0.92), height:min(800,area.height * 0.88))
        let rect = NSRect(x: area.midX - size.width/2, y: area.midY - size.height/2, width:size.width, height:size.height)
        desk = NSWindow(contentRect:rect, styleMask:[.titled, .closable, .miniaturizable, .resizable], backing:.buffered, defer:false)
        desk.title = "眼睛控制"
        desk.isReleasedWhenClosed = false
        desk.delegate = self
        desk.backgroundColor = .black
        desk.contentMinSize = NSSize(width:680, height:440)
        control = webView()
        desk.contentView = control
        load(control, "control.html")
        desk.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
    }

    func webView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        config.userContentController.add(self, name:"eyeHost")
        let view = WKWebView(frame:.zero, configuration:config)
        view.navigationDelegate = self
        view.underPageBackgroundColor = .black
        view.autoresizingMask = [.width,.height]
        return view
    }

    func load(_ view: WKWebView, _ name: String) {
        view.loadFileURL(folder.appendingPathComponent(name), allowingReadAccessTo: folder)
    }

    func webView(_ view: WKWebView, decidePolicyFor request: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let file = view === control ? "control.html" : "eye.html"
        let allowed = request.request.url?.standardizedFileURL == folder.appendingPathComponent(file).standardizedFileURL
        decisionHandler(allowed ? .allow : .cancel)
    }

    func notify(_ mode: String, error: String = "") {
        if chrome != nil { browserStatus(error); return }
        control.callAsyncJavaScript("window.eyePresentation?.(mode, error)",arguments:["mode":mode,"error":error],in:nil,in:.page,completionHandler:nil)
    }

    func deliver(_ packet: [String:Any], to receiver: WKWebView?) {
        receiver?.callAsyncJavaScript("window.eyeReceive?.(packet)",arguments:["packet":packet],in:nil,in:.page,completionHandler:nil)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let view = message.webView,
              view === control || view === stage, let data = message.body as? [String:Any],
              let kind = data["kind"] as? String else { return }
        switch kind {
        case "start" where view === control: start()
        case "stop" where view === control: stop()
        case "relay":
            guard let packet = data["packet"] as? [String:Any] else { return }
            if view === control {
                lastPacket = packet
                deliver(packet,to:stage)
            } else {
                if let chrome { chrome.send(["kind":"relay", "packet":packet]) }
                else { deliver(packet,to:control) }
            }
        default: break
        }
    }

    // NSScreen only lists separate desktops. Sidecar is a virtual display, not a cable connection.
    func output() -> NSScreen? {
        let options = NSScreen.screens.filter { CGDisplayMirrorsDisplay($0.displayID) == kCGNullDirectDisplay }
        let local = desk?.screen?.displayID ?? options.first(where:{ $0.builtIn })?.displayID ?? NSScreen.main?.displayID
        guard options.count > 1 else { return nil }
        if let desk, let laptop = options.first(where: { $0.builtIn }), local != laptop.displayID {
            let rect = laptop.visibleFrame
            desk.setFrameOrigin(NSPoint(x: rect.midX - desk.frame.width/2, y:rect.midY - desk.frame.height/2))
        }
        return options.first { !$0.builtIn && $0.displayID != local }
            ?? options.first { !$0.builtIn } ?? options.first { $0.displayID != local }
    }

    func start() {
        guard screenWindow == nil else { return }
        let second = output()
        if chrome != nil && second == nil { browserStatus(); return }
        guard let screen = second ?? desk?.screen ?? NSScreen.main else { notify("idle",error:"没有可用的显示器。"); return }
        let window = ProjectionWindow(contentRect:screen.frame, styleMask:.borderless, backing:.buffered, defer:false)
        window.localControls = (second == nil)
        window.isReleasedWhenClosed = false
        window.backgroundColor = .black
        window.isOpaque = true
        window.hasShadow = false
        window.level = NSWindow.Level(rawValue:NSWindow.Level.statusBar.rawValue + 1)
        window.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary,.stationary,.ignoresCycle]
        window.setFrame(screen.frame, display:false)
        screenWindow = window
        projectionID = screen.displayID
        if second != nil {
            let view = webView()
            stage = view
            window.contentView = view
            window.orderFrontRegardless()
            load(view, "eye.html")
            notify("external")
        } else {
            // Single display keeps the hidden hold-to-exit control on the local projection.
            control.callAsyncJavaScript("window.eyePresentation('local')",arguments:[:],in:nil,in:.page) { [weak self, weak window] _ in
                guard let self = self, let window = window, window === self.screenWindow else { return }
                self.desk.contentView = nil
                window.contentView = self.control
                window.makeKeyAndOrderFront(nil)
                window.makeFirstResponder(self.control)
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === stage, let packet = lastPacket { deliver(packet,to:stage) }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if webView === stage { stop("放映页载入失败，请检查 eye.html。") }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if webView === stage { stop("无法打开放映页，请检查 eye.html。") }
    }

    func webViewWebContentProcessDidTerminate(_ view: WKWebView) {
        if view === stage { stop("放映页已停止，请重新放映。") }
        if view === control { stop(); load(control,"control.html") }
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        guard let window = screenWindow else { browserStatus(); return }
        guard let target = NSScreen.screens.first(where: { $0.displayID == projectionID }) else {
            stop("扩展屏已断开。重新连接后可再次放映。")
            return
        }
        window.setFrame(target.frame, display:true)
    }

    func stop(_ error: String = "") {
        guard let window = screenWindow else { return }
        let local = singleScreen
        screenWindow = nil
        projectionID = nil
        window.orderOut(nil)
        if local {
            window.contentView = nil
            desk.contentView = control
            desk.makeKeyAndOrderFront(nil)
            desk.makeFirstResponder(control)
        }
        stage?.configuration.userContentController.removeScriptMessageHandler(forName:"eyeHost")
        stage?.stopLoading()
        stage = nil
        window.close()
        notify("idle", error:error)
    }

    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === desk { NSApp.terminate(nil) }
    }
}

let app = NSApplication.shared
let player = Player()
app.setActivationPolicy(.regular)
app.delegate = player
app.run()
