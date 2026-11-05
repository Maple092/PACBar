import Cocoa
import Network
import SystemConfiguration
import CFNetwork
import UniformTypeIdentifiers

let pacURL = "http://127.0.0.1:18792/gpt-v2-http.pac"
let appID = "local.pacbar.manager"
let flags = [("HTTPEnable", "-setwebproxystate"), ("HTTPSEnable", "-setsecurewebproxystate"), ("SOCKSEnable", "-setsocksfirewallproxystate"), ("ProxyAutoConfigEnable", "-setautoproxystate"), ("ProxyAutoDiscoveryEnable", "-setproxyautodiscovery")]
func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
func appleQuote(_ text: String) -> String { "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: "\\n") + "\"" }
func isOn(_ config: [String: Any], _ key: String) -> Bool { (config[key] as? NSNumber)?.boolValue ?? false }
func configURL(_ filename: String) -> String {
    var parts = URLComponents(); parts.scheme = "http"; parts.host = "127.0.0.1"; parts.port = 18792; parts.path = "/" + filename
    return parts.url!.absoluteString
}
func ours(_ config: [String: Any]) -> Bool {
    guard isOn(config, "ProxyAutoConfigEnable"), let text = config["ProxyAutoConfigURLString"] as? String, let url = URL(string: text) else { return false }
    return url.scheme == "http" && url.host == "127.0.0.1" && url.port == 18792 && url.path.lowercased().hasSuffix(".pac")
}
func correct(_ config: [String: Any], url: String = pacURL) -> Bool { ours(config) && (config["ProxyAutoConfigURLString"] as? String) == url && !["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoDiscoveryEnable"].contains { isOn(config, $0) } }
func chainSystemReminder(config: [String: Any]?, selectedURL: String) -> String? {
    guard let config = config else { return "系统 PAC 状态未知" }
    guard isOn(config, "ProxyAutoConfigEnable") else { return "所选 PAC 未启用" }
    guard (config["ProxyAutoConfigURLString"] as? String) == selectedURL else { return "系统正使用其他 PAC" }
    guard correct(config, url: selectedURL) else { return "其他代理设置仍开启" }
    return nil
}
func restoreCommands(_ name: String, _ config: [String: Any]) -> [String] {
    let base = "/usr/sbin/networksetup "
    var lines: [String] = []
    if let url = config["ProxyAutoConfigURLString"] as? String, !url.isEmpty {
        lines.append(base + "-setautoproxyurl " + quote(name) + " " + quote(url))
    }
    lines += flags.map { base + $0.1 + " " + quote(name) + " " + (isOn(config, $0.0) ? "on" : "off") }
    return lines
}
func enableCommands(_ name: String, url: String = pacURL) -> [String] {
    let base = "/usr/sbin/networksetup "
    return [base + "-setautoproxyurl " + quote(name) + " " + quote(url), base + "-setautoproxystate " + quote(name) + " on"] + flags.filter { $0.0 != "ProxyAutoConfigEnable" }.map { base + $0.1 + " " + quote(name) + " off" }
}
struct Service {
    let id: String
    let name: String
    let config: [String: Any]
}
func services() -> [Service] {
    guard let prefs = SCPreferencesCreate(nil, "PACBar" as CFString, nil), let list = SCNetworkServiceCopyAll(prefs) as? [SCNetworkService] else { return [] }
    return list.filter { SCNetworkServiceGetEnabled($0) }.map { service in
        let config = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies).flatMap { SCNetworkProtocolGetConfiguration($0) as? [String: Any] } ?? [:]
        return Service(id: SCNetworkServiceGetServiceID(service).map { $0 as String } ?? "", name: (SCNetworkServiceGetName(service) as String?) ?? "网络连接", config: config)
    }
}
func activeID() -> String? {
    guard let store = SCDynamicStoreCreate(nil, "PACBar" as CFString, nil, nil) else { return nil }
    for key in ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"] {
        if let value = SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any], let id = value["PrimaryService"] as? String { return id }
    }
    return nil
}
func runAdmin(_ lines: [String], rollback: [String]) throws {
    let shell = "set -e\nrollback() {\nset +e\n" + rollback.joined(separator: "\n") + "\n}\ntrap rollback EXIT\n" + lines.joined(separator: "\n") + "\ntrap - EXIT\n"
    let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    process.arguments = ["-e", "do shell script " + appleQuote(shell) + " with administrator privileges"]
    let pipe = Pipe(); process.standardError = pipe; process.standardOutput = pipe
    try process.run()
    let output = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
    if process.terminationStatus != 0 { throw NSError(domain: appID, code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: String(data: output, encoding: .utf8) ?? "管理员操作未完成"]) }
}
func portOpen(_ port: UInt16) -> Bool {
    let queue = DispatchQueue(label: "PACBar.probe.\(port)")
    let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
    let semaphore = DispatchSemaphore(value: 0)
    var success = false
    connection.stateUpdateHandler = { state in
        switch state { case .ready: success = true; semaphore.signal(); case .failed, .cancelled: semaphore.signal(); default: break }
    }
    connection.start(queue: queue)
    _ = semaphore.wait(timeout: .now() + 0.8)
    connection.cancel()
    return success
}
func fetchPAC(url: String = pacURL) -> Data? {
    let config = URLSessionConfiguration.ephemeral
    config.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0, "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0]
    config.timeoutIntervalForRequest = 2; config.timeoutIntervalForResource = 2
    let session = URLSession(configuration: config)
    var request = URLRequest(url: URL(string: url)!); request.setValue("PACBar-health", forHTTPHeaderField: "User-Agent")
    request.cachePolicy = .reloadIgnoringLocalCacheData
    let semaphore = DispatchSemaphore(value: 0); var result: Data?
    session.dataTask(with: request) { data, response, _ in
        if (response as? HTTPURLResponse)?.statusCode == 200 { result = data }
        semaphore.signal()
    }.resume()
    _ = semaphore.wait(timeout: .now() + 3); session.invalidateAndCancel()
    return result
}

let defaultCorePort: UInt16 = 7892
func corePortValue(_ text: String) -> UInt16? {
    guard let port = UInt16(text.trimmingCharacters(in: .whitespacesAndNewlines)), port != 0, port != 18792 else { return nil }
    return port
}
// A PAC route is a semicolon-separated list in a JavaScript string literal.
let pacStringTokens = try! NSRegularExpression(pattern: #"/\*[\s\S]*?\*/|//[^\r\n]*|'(?:\\[\s\S]|[^'\\])*'|"(?:\\[\s\S]|[^"\\])*"|`(?:\\[\s\S]|[^`\\])*`"#)
let pacProxyPorts = try! NSRegularExpression(
    pattern: #"(?:^|;)\s*PROXY[ \t]+(?:\[[0-9A-Fa-f:.%a-zA-Z_-]+\]|[^\s:;'"\\`]+):([0-9]+)(?=\s*(?:;|$))"#,
    options: [.caseInsensitive]
)
func rewriteProxyPorts(_ data: Data, port: UInt16) throws -> (data: Data, count: Int) {
    guard let script = String(data: data, encoding: .utf8) else {
        throw NSError(domain: appID, code: 30, userInfo: [NSLocalizedDescriptionKey: "PAC 不是 UTF-8 文件"])
    }
    let source = script as NSString
    let result = NSMutableString(string: script)
    var count = 0
    for token in pacStringTokens.matches(in: script, range: NSRange(location: 0, length: source.length)).reversed() {
        guard !source.substring(with: token.range).hasPrefix("/") else { continue }
        let literal = source.substring(with: NSRange(location: token.range.location + 1, length: token.range.length - 2))
        for match in pacProxyPorts.matches(in: literal, range: NSRange(location: 0, length: (literal as NSString).length)).reversed() {
            let portRange = match.range(at: 1)
            let range = NSRange(location: token.range.location + 1 + portRange.location, length: portRange.length)
            guard source.substring(with: range) != String(port) else { continue }
            result.replaceCharacters(in: range, with: String(port))
            count += 1
        }
    }
    return (count == 0 ? data : Data((result as String).utf8), count)
}

func bundledPAC(port: UInt16) throws -> Data {
    let url = Bundle.main.url(forResource: "gpt-v2-http", withExtension: "pac")!
    return try rewriteProxyPorts(Data(contentsOf: url), port: port).data
}

struct PACPortEdit {
    let name: String
    let url: URL
    let original: Data?
    let replacement: Data
    let count: Int
}
func storedPAC(at url: URL) throws -> Data? {
    do { return try Data(contentsOf: url) }
    catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return nil }
}
func savePortEdits(_ edits: [PACPortEdit]) throws {
    for edit in edits {
        guard try storedPAC(at: edit.url) == edit.original else {
            throw NSError(domain: appID, code: 32, userInfo: [NSLocalizedDescriptionKey: "预览期间文件已更改：\(edit.url.lastPathComponent)。请重新预览。"])
        }
    }
    var written: [PACPortEdit] = []
    do {
        for edit in edits {
            try edit.replacement.write(to: edit.url, options: .atomic)
            written.append(edit)
        }
    } catch {
        var failed: [String] = []
        for edit in written.reversed() {
            do {
                if let original = edit.original { try original.write(to: edit.url, options: .atomic) }
                else { try FileManager.default.removeItem(at: edit.url) }
            } catch { failed.append(edit.url.lastPathComponent) }
        }
        if !failed.isEmpty {
            throw NSError(domain: appID, code: 33, userInfo: [NSLocalizedDescriptionKey: "部分文件无法恢复：\(failed.joined(separator: "、"))"])
        }
        throw error
    }
}

func validatedPAC(_ data: Data) throws -> Data {
    guard !data.isEmpty, data.count <= 2 * 1024 * 1024, let script = String(data: data, encoding: .utf8) else {
        throw NSError(domain: appID, code: 30, userInfo: [NSLocalizedDescriptionKey: "请选择不超过 2 MB 的 UTF-8 PAC 文件"])
    }
    var error: Unmanaged<CFError>?
    let result = CFNetworkCopyProxiesForAutoConfigurationScript(script as CFString, URL(string: "https://chatgpt.com/")! as CFURL, &error)?.takeRetainedValue() as? [[String: Any]]
    let failure = error?.takeRetainedValue()
    guard failure == nil, let routes = result, !routes.isEmpty else {
        throw NSError(domain: appID, code: 31, userInfo: [NSLocalizedDescriptionKey: "PAC 脚本无法执行 FindProxyForURL，请检查语法和返回值"])
    }
    return data
}

enum LogKind: String {
    case app = "应用", service = "服务", core = "核心", system = "系统"
    case config = "配置", request = "请求", test = "测试", notice = "提示", error = "错误"
}
func logText(_ text: String) -> String {
    text.components(separatedBy: .controlCharacters.union(.newlines)).joined(separator: " ")
}
struct StateLog {
    private var values: [String: String] = [:]
    mutating func changed(_ key: String, to value: String) -> Bool {
        guard values[key] != value else { return false }
        values[key] = value
        return true
    }
}
func systemPACSummary(_ config: [String: Any], selectedURL: String) -> String {
    guard isOn(config, "ProxyAutoConfigEnable") else { return "未启用" }
    guard (config["ProxyAutoConfigURLString"] as? String) == selectedURL else { return "使用其他配置" }
    return correct(config, url: selectedURL) ? "所选配置已启用" : "所选配置已启用 · 其他代理开启"
}

final class PACServer {
    let queue = DispatchQueue(label: "PACBar.server")
    var listener: NWListener?
    var peers: [UUID: NWConnection] = [:]
    private var files: [String: Data]
    var log: (LogKind, String) -> Void
    var state: (Bool, String) -> Void
    init(pac: Data, filename: String = "gpt-v2-http.pac", log: @escaping (LogKind, String) -> Void, state: @escaping (Bool, String) -> Void) { self.files = ["/" + filename: pac]; self.log = log; self.state = state }
    func updatePAC(_ data: Data, filename: String = "gpt-v2-http.pac") { queue.async { self.files["/" + filename] = data } }
    func updatePACs(_ updates: [String: Data]) {
        queue.async { for (filename, data) in updates { self.files["/" + filename] = data } }
    }
    func removePAC(filename: String) { queue.async { self.files.removeValue(forKey: "/" + filename) } }
    func start(port: UInt16 = 18792) {
        queue.async { [self] in
            guard self.listener == nil else { return }
            do {
                let params = NWParameters.tcp
                params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
                params.allowLocalEndpointReuse = true
                let listener = try NWListener(using: params)
                self.listener = listener
                listener.stateUpdateHandler = { [weak self, weak listener] value in
                    guard let self = self, self.listener === listener else { return }
                    switch value {
                    case .ready: self.state(true, "正常运行")
                    case .failed(let error): self.state(false, "端口不可用：\(error.localizedDescription)"); listener?.cancel(); self.listener = nil
                    default: break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
                listener.start(queue: self.queue)
            } catch { self.state(false, error.localizedDescription) }
        }
    }
    func stop() {
        queue.async {
            self.listener?.cancel(); self.listener = nil
            let peers = self.peers; self.peers.removeAll(); peers.values.forEach { $0.cancel() }
            self.state(false, "已停止")
        }
    }
    func accept(_ connection: NWConnection) {
        if peers.count >= 64 { connection.cancel(); return }
        let id = UUID(); peers[id] = connection
        connection.stateUpdateHandler = { [weak self] value in
            switch value { case .failed, .cancelled: self?.peers.removeValue(forKey: id); default: break }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 10) { [weak self, weak connection] in if self?.peers[id] != nil { connection?.cancel(); self?.peers.removeValue(forKey: id) } }
        receive(connection, id: id, buffer: Data())
    }
    func receive(_ connection: NWConnection, id: UUID, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, complete, error in
            guard let self = self else { return }
            var bytes = buffer; if let data = data { bytes.append(data) }
            if bytes.first == 0x16 { self.log(.request, "收到 TLS 连接，未处理 · PAC 地址需使用 http://"); connection.cancel(); return }
            if bytes.count > 16384 { connection.cancel(); return }
            if bytes.range(of: Data("\r\n\r\n".utf8)) != nil { self.respond(connection, data: bytes); return }
            if complete || error != nil { connection.cancel(); return }
            self.receive(connection, id: id, buffer: bytes)
        }
    }
    func respond(_ connection: NWConnection, data: Data) {
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.components(separatedBy: "\r\n")
        let words = (lines.first ?? "").split(separator: " ")
        guard words.count == 3 else { connection.cancel(); return }
        let method = String(words[0]); let path = String(words[1]).components(separatedBy: "?")[0]
        let ua = lines.dropFirst().first { $0.lowercased().hasPrefix("user-agent:") }.map { String($0.dropFirst(11)).trimmingCharacters(in: .whitespaces) } ?? "未提供"
        let validMethod = method == "GET" || method == "HEAD"
        let file = files[path.removingPercentEncoding ?? path]
        let isPAC = file != nil
        let isHealth = path == "/health"
        let code = !validMethod ? "405 Method Not Allowed" : (isPAC || isHealth ? "200 OK" : "404 Not Found")
        let body = validMethod && isPAC ? file! : Data((isHealth ? "PACBar is running.\n" : "Not found.\n").utf8)
        let mime = validMethod && isPAC ? "application/x-ns-proxy-autoconfig; charset=utf-8" : "text/plain; charset=utf-8"
        var response = Data("HTTP/1.1 \(code)\r\nContent-Type: \(mime)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store, no-cache, must-revalidate\r\nConnection: close\r\n\r\n".utf8)
        if method != "HEAD" { response.append(body) }
        if ua != "PACBar-health" && !isHealth {
            let safeUA = logText(String(ua.prefix(180)))
            log(.request, "\(method) \(isPAC ? logText(path.removingPercentEncoding ?? path) : "其他路径") · HTTP \(code.prefix(3)) · UA: \(safeUA)")
        }
        connection.send(content: response, completion: .contentProcessed { [weak self] error in
            if error != nil && ua != "PACBar-health" { self?.log(.request, "响应未完成 · 请求方已断开") }
            connection.cancel()
        })
    }
}

struct PACHealth {
    private(set) var revision = 0
    private(set) var result: Bool?

    mutating func invalidate() {
        revision += 1
        result = nil
    }
    mutating func finish(revision: Int, expected: Data, received: Data?) -> Bool {
        guard revision == self.revision else { return false }
        result = received == expected
        return true
    }
    func status(ownReady: Bool) -> String {
        switch result {
        case nil: return "检查中…"
        case true?: return ownReady ? "正常运行" : "外部服务可用"
        case false?: return ownReady ? "检查失败" : "不可用"
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var item: NSStatusItem!
    let popover = NSPopover()
    let title = NSTextField(labelWithString: "PAC 服务")
    let coreLabel = NSTextField(labelWithString: "正在检查代理核心…")
    let systemLabel = NSTextField(wrappingLabelWithString: "正在读取系统 PAC…")
    let notice = NSTextField(wrappingLabelWithString: "")
    let testResult = NSTextField(wrappingLabelWithString: "")
    var chainReminder: String?
    var testing = false
    let picker = NSPopUpButton()
    let address = NSTextField(wrappingLabelWithString: "")
    let configPicker = NSPopUpButton()
    let openConfigButton = NSButton(title: "打开", target: nil, action: nil)
    let deleteConfigButton = NSButton(title: "删除", target: nil, action: nil)
    let portButton = NSButton(title: "核心端口…", target: nil, action: nil)
    var corePort = defaultCorePort
    var configName = ""
    var configNames: [String] = []
    let logs = NSTextView()
    var buttons: [NSButton] = []
    var server: PACServer!
    var ownReady = false
    var pacHealth = PACHealth()
    var health: Bool { pacHealth.result == true }
    var core = false
    var busy = false
    var polling = false
    var settingsRevision = 0
    var allServices: [Service] = []
    var selectedID: String?
    var expected = false
    var entries: [String] = []
    var timer: Timer?
    var pac = Data()
    var stateLog = StateLog()
    var testProfileName = ""
    var testProxyDescription: String?
    let dataDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("PACBar", isDirectory: true)
    var filename: String { configName.isEmpty ? "gpt-v2-http.pac" : configName }
    var pacURL: String { configURL(filename) }
    var configsDir: URL { dataDir.appendingPathComponent("Configurations", isDirectory: true) }
    var defaultConfigURL: URL { dataDir.appendingPathComponent("Default.pac") }
    func defaultPAC() throws -> Data {
        if let data = try storedPAC(at: defaultConfigURL) { return data }
        return try bundledPAC(port: corePort)
    }
    var backupURL: URL { dataDir.appendingPathComponent("last-backup.json") }
    var logURL: URL { dataDir.appendingPathComponent("requests.log") }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        corePort = corePortValue(UserDefaults.standard.string(forKey: "corePort") ?? "") ?? defaultCorePort
        pac = (try? defaultPAC()) ?? Data()
        configName = UserDefaults.standard.string(forKey: "configName") ?? ""
        if !configName.isEmpty {
            do { pac = try validatedPAC(Data(contentsOf: configsDir.appendingPathComponent(configName))) }
            catch { configName = ""; UserDefaults.standard.removeObject(forKey: "configName") }
        }
        expected = UserDefaults.standard.bool(forKey: "expectedPAC")
        selectedID = UserDefaults.standard.string(forKey: "serviceID")
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menuIcon = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.white.setStroke(); NSColor.white.setFill()
            let route = NSBezierPath(); route.lineWidth = 1.7; route.lineCapStyle = .round; route.lineJoinStyle = .round
            route.move(to: NSPoint(x: 3.5, y: 9)); route.line(to: NSPoint(x: 7.2, y: 9)); route.curve(to: NSPoint(x: 13.8, y: 14), controlPoint1: NSPoint(x: 10.5, y: 9), controlPoint2: NSPoint(x: 10.5, y: 14)); route.stroke()
            let lower = NSBezierPath(); lower.lineWidth = 1.7; lower.lineCapStyle = .round
            lower.move(to: NSPoint(x: 7.2, y: 9)); lower.curve(to: NSPoint(x: 13.8, y: 4), controlPoint1: NSPoint(x: 10.5, y: 9), controlPoint2: NSPoint(x: 10.5, y: 4)); lower.stroke()
            for p in [NSPoint(x: 3.2, y: 9), NSPoint(x: 14.3, y: 14), NSPoint(x: 14.3, y: 4)] { NSBezierPath(ovalIn: NSRect(x: p.x-1.8, y: p.y-1.8, width: 3.6, height: 3.6)).fill() }
            return true
        }
        menuIcon.isTemplate = false; menuIcon.accessibilityDescription = "PAC 管理"
        item.button?.image = menuIcon
        item.button?.target = self; item.button?.action = #selector(toggle)
        makeUI()
        if let existing = try? String(contentsOf: logURL, encoding: .utf8) { entries = Array(existing.components(separatedBy: "\n").filter { !$0.isEmpty }.suffix(500)); logs.string = entries.joined(separator: "\n") }
        server = PACServer(pac: pac, filename: filename, log: { [weak self] kind, line in DispatchQueue.main.async { self?.append(line, kind: kind) } }, state: { [weak self] ready, text in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.ownReady = ready
                self.pacHealth.invalidate()
                if !ready && text != "已停止" { self.append("服务启动失败 · " + text, kind: .error) }
                self.paint(); self.refresh()
            }
        })
        let bundled = try? defaultPAC()
        if let bundled = bundled { server.updatePAC(bundled) }
        for name in configNames {
            if let data = try? Data(contentsOf: configsDir.appendingPathComponent(name)) { server.updatePAC(data, filename: name) }
        }
        // Register selected content last (an imported file may have the default filename).
        server.updatePAC(pac, filename: filename)
        append("已启动 · 当前配置：" + filename, kind: .app)
        server.start()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.refresh() }
        refresh()
    }
    func label(_ text: String, size: CGFloat = 13) -> NSTextField { let v = NSTextField(labelWithString: text); v.font = .systemFont(ofSize: size); return v }
    func makeUI() {
        let controller = NSViewController(); controller.view = NSView(frame: NSRect(x: 0, y: 0, width: 575, height: 560))
        let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 9; stack.translatesAutoresizingMaskIntoConstraints = false
        controller.view.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor, constant: 20), stack.trailingAnchor.constraint(equalTo: controller.view.trailingAnchor, constant: -20), stack.topAnchor.constraint(equalTo: controller.view.topAnchor, constant: 18), stack.bottomAnchor.constraint(equalTo: controller.view.bottomAnchor, constant: -18)])
        for v in [title, coreLabel, systemLabel] { v.font = .systemFont(ofSize: 13); stack.addArrangedSubview(v); v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        address.stringValue = "PAC URL：" + pacURL; address.font = .systemFont(ofSize: 13); address.isSelectable = true; stack.addArrangedSubview(address)
        address.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
        portButton.target = self; portButton.action = #selector(changeCorePort)
        let serviceRow = NSStackView(views: [label("网络连接"), picker, portButton]); serviceRow.spacing = 10; stack.addArrangedSubview(serviceRow)
        picker.target = self; picker.action = #selector(selectService)
        openConfigButton.target = self; openConfigButton.action = #selector(openConfig)
        deleteConfigButton.target = self; deleteConfigButton.action = #selector(deleteConfig)
        let configRow = NSStackView(views: [label("PAC 配置"), configPicker, NSButton(title: "添加…", target: self, action: #selector(addConfig)), NSButton(title: "导入…", target: self, action: #selector(importConfig)), openConfigButton, deleteConfigButton]); configRow.spacing = 10
        configPicker.widthAnchor.constraint(equalToConstant: 205).isActive = true
        configPicker.target = self; configPicker.action = #selector(selectConfig)
        stack.addArrangedSubview(configRow); reloadConfigs()
        let row = NSStackView(); row.spacing = 8
        for (name, action) in [("启动服务", #selector(startService)), ("停止服务", #selector(stopService)), ("启用系统 PAC", #selector(enablePAC)), ("停用系统 PAC", #selector(disablePAC))] {
            let b = NSButton(title: name, target: self, action: action); b.bezelStyle = .rounded; buttons.append(b); row.addArrangedSubview(b)
        }
        stack.addArrangedSubview(row)
        let row2 = NSStackView(); row2.spacing = 8
        let undo = NSButton(title: "恢复上次设置", target: self, action: #selector(undoPAC)); undo.bezelStyle = .rounded; buttons.append(undo)
        row2.addArrangedSubview(undo); row2.addArrangedSubview(NSButton(title: "刷新状态", target: self, action: #selector(refreshClicked)))
        row2.addArrangedSubview(NSButton(title: "清除日志", target: self, action: #selector(clearLogs)))
        row2.addArrangedSubview(NSButton(title: "退出", target: self, action: #selector(quit))); stack.addArrangedSubview(row2)
        let testRow = NSStackView(views: [NSButton(title: "测试 PAC 链路", target: self, action: #selector(testChain)), NSButton(title: "Safari 打开", target: self, action: #selector(openSafari))]); testRow.spacing = 8; stack.addArrangedSubview(testRow)
        testResult.maximumNumberOfLines = 1; testResult.lineBreakMode = .byTruncatingTail
        testResult.font = .systemFont(ofSize: 13); stack.addArrangedSubview(testResult); testResult.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
        logs.isEditable = false; logs.isSelectable = true; logs.font = .systemFont(ofSize: 13)
        logs.isVerticallyResizable = true; logs.isHorizontallyResizable = false; logs.autoresizingMask = [.width]; logs.textContainer?.widthTracksTextView = true
        scroll.documentView = logs; stack.addArrangedSubview(scroll)
        scroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true; scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true
        popover.contentViewController = controller; popover.behavior = .transient; popover.contentSize = controller.view.frame.size
    }
    @objc func toggle() { if popover.isShown { popover.performClose(nil) } else { popover.show(relativeTo: item.button!.bounds, of: item.button!, preferredEdge: .minY); NSApp.activate(ignoringOtherApps: true); refresh() } }
    func append(_ line: String, kind: LogKind = .notice) {
        let stamp = DateFormatter(); stamp.dateFormat = "MM-dd HH:mm:ss"
        entries.append("[\(stamp.string(from: Date()))] [\(kind.rawValue)] \(logText(line))"); if entries.count > 500 { entries.removeFirst(entries.count - 500) }
        logs.string = entries.joined(separator: "\n"); logs.scrollToEndOfDocument(nil)
        // Persist a bounded local log; never record cookies, authorization or query strings.
        try? entries.joined(separator: "\n").write(to: logURL, atomically: true, encoding: .utf8)
    }
    var selected: Service? { allServices.first { $0.id == selectedID } }
    @objc func selectService() { selectedID = picker.selectedItem?.representedObject as? String; UserDefaults.standard.set(selectedID, forKey: "serviceID"); paint() }
    func reloadConfigs() {
        configNames = ((try? FileManager.default.contentsOfDirectory(atPath: configsDir.path)) ?? []).filter { $0.lowercased().hasSuffix(".pac") }.sorted()
        configPicker.removeAllItems(); configPicker.addItem(withTitle: "gpt-v2-http.pac（默认）")
        configNames.forEach { configPicker.addItem(withTitle: $0) }
        configPicker.selectItem(at: configNames.firstIndex(of: configName).map { $0 + 1 } ?? 0)
        updateConfigButtons()
    }
    func updateConfigButtons() {
        let editable = !busy && !testing
        openConfigButton.isEnabled = editable
        deleteConfigButton.isEnabled = editable && !configName.isEmpty
        portButton.isEnabled = !busy && !testing
    }
    func activateConfig(_ name: String) throws {
        let data = try name.isEmpty ? defaultPAC() : Data(contentsOf: configsDir.appendingPathComponent(name))
        applyConfig(try validatedPAC(data), name: name)
        append("已选用 · " + filename + (ownReady ? "" : " · 启动本应用服务后提供此配置"), kind: .config)
    }
    func applyConfig(_ data: Data, name: String) {
        pac = data; configName = name
        UserDefaults.standard.set(name, forKey: "configName")
        server?.updatePAC(data, filename: filename)
        address.stringValue = "PAC URL：" + pacURL; pacHealth.invalidate(); testResult.stringValue = ""; testResult.toolTip = nil; showTestReminder(nil)
        reloadConfigs(); paint(); refresh()
    }
    @objc func changeCorePort() {
        guard !busy, !testing else { return }
        popover.performClose(nil); NSApp.activate(ignoringOtherApps: true)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = String(corePort)
        let alert = NSAlert()
        alert.messageText = "设置代理核心端口"
        alert.informativeText = "扫描默认配置及所有导入的 PAC，预览将更新的 PROXY 端口。"
        alert.accessoryView = field
        alert.addButton(withTitle: "预览"); alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field
        while alert.runModal() == .alertFirstButtonReturn {
            guard let port = corePortValue(field.stringValue) else {
                alert.informativeText = "请输入 1–65535 的整数；18792 是 PAC 服务端口。"
                continue
            }
            do { try previewCorePort(port) }
            catch { warn("未能应用端口更改：" + error.localizedDescription) }
            return
        }
    }
    func previewCorePort(_ port: UInt16) throws {
        reloadConfigs()
        var edits: [PACPortEdit] = []
        for name in [""] + configNames {
            let url = name.isEmpty ? defaultConfigURL : configsDir.appendingPathComponent(name)
            let original = try storedPAC(at: url)
            let data = try original ?? (name.isEmpty ? bundledPAC(port: corePort) : Data(contentsOf: url))
            let change = try rewriteProxyPorts(data, port: port)
            if change.count > 0 {
                do { _ = try validatedPAC(change.data) }
                catch {
                    let label = name.isEmpty ? "默认配置" : name
                    throw NSError(domain: appID, code: 34, userInfo: [NSLocalizedDescriptionKey: label + "：" + error.localizedDescription])
                }
                edits.append(PACPortEdit(name: name, url: url, original: original, replacement: change.data, count: change.count))
            }
        }
        let total = edits.reduce(0) { $0 + $1.count }
        let preview = NSAlert()
        preview.messageText = "端口 \(port)：将修改 \(total) 处 PROXY"
        preview.informativeText = "共 \(edits.count) 个文件。应用后将保存脚本并重新加载；撤销会放弃本次更改。"
        if !edits.isEmpty {
            let lines = edits.map { ($0.name.isEmpty ? "gpt-v2-http.pac（默认）" : $0.name) + "：\($0.count) 处" }
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 390, height: CGFloat(min(150, lines.count * 22 + 10))))
            scroll.hasVerticalScroller = true
            let list = NSTextView(frame: scroll.bounds); list.isEditable = false
            list.string = lines.joined(separator: "\n"); list.font = .systemFont(ofSize: 13)
            list.isVerticallyResizable = true; list.autoresizingMask = [.width]
            list.textContainer?.widthTracksTextView = true
            scroll.documentView = list; preview.accessoryView = scroll
        }
        preview.addButton(withTitle: "应用"); preview.addButton(withTitle: "撤销")
        guard preview.runModal() == .alertFirstButtonReturn else { return }
        try savePortEdits(edits)
        corePort = port; core = false
        UserDefaults.standard.set(String(port), forKey: "corePort")
        var updates: [String: Data] = [:]
        for edit in edits {
            updates[edit.name.isEmpty ? "gpt-v2-http.pac" : edit.name] = edit.replacement
        }
        if let selectedEdit = edits.first(where: { $0.name == configName }) {
            updates[filename] = selectedEdit.replacement
            pac = selectedEdit.replacement; pacHealth.invalidate()
        } else if updates[filename] != nil {
            // An imported profile may share the default route. Keep the selected contents.
            updates[filename] = pac
        }
        server?.updatePACs(updates)
        testResult.stringValue = ""; testResult.toolTip = nil; showTestReminder(nil)
        append("端口已更新 · \(port) · \(edits.count) 个配置，\(total) 处 PROXY", kind: .config)
        paint(); refresh()
        let done = NSAlert(); done.messageText = "端口已应用"
        done.informativeText = "已修改 \(edits.count) 个文件的 \(total) 处 PROXY。"
        done.addButton(withTitle: "完成"); done.runModal()
    }
    @objc func openConfig() {
        guard !busy, !testing else { return }
        let name = configName
        let url = name.isEmpty ? defaultConfigURL : configsDir.appendingPathComponent(name)
        do {
            let source = try name.isEmpty ? String(decoding: defaultPAC(), as: UTF8.self) : String(contentsOf: url, encoding: .utf8)
            if name.isEmpty {
                editPAC(title: "gpt-v2-http.pac（默认）", source: source, hint: "默认配置（只读）")
                return
            }
            editPAC(title: name, source: source) { data in
                try data.write(to: url, options: .atomic)
                self.applyConfig(data, name: name)
                self.append("已保存 · " + self.filename, kind: .config)
            }
        } catch { warn("打开失败：" + error.localizedDescription) }
    }
    @objc func addConfig() {
        guard !busy, !testing else { return }
        popover.performClose(nil); NSApp.activate(ignoringOtherApps: true)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "例如：自定义.pac"
        let alert = NSAlert(); alert.messageText = "添加 PAC 配置"
        alert.informativeText = "输入新配置的文件名。"
        alert.accessoryView = field
        alert.addButton(withTitle: "继续"); alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field
        while alert.runModal() == .alertFirstButtonReturn {
            let input = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasExtension = input.lowercased().hasSuffix(".pac")
            let stem = hasExtension ? String(input.dropLast(4)) : input
            let name = hasExtension ? input : input + ".pac"
            let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:"))
            guard !stem.trimmingCharacters(in: .whitespaces).isEmpty, !name.hasPrefix("."),
                  name.rangeOfCharacter(from: forbidden) == nil, name.utf8.count <= 255 else {
                alert.informativeText = "请输入有效的文件名，不含斜杠、冒号或控制字符。"
                continue
            }
            let url = configsDir.appendingPathComponent(name)
            let existingNames = (try? FileManager.default.contentsOfDirectory(atPath: configsDir.path)) ?? []
            guard !((["gpt-v2-http.pac"] + existingNames).contains { $0.caseInsensitiveCompare(name) == .orderedSame }) else {
                alert.informativeText = "已有同名配置，请换一个文件名。"
                continue
            }
            editPAC(title: "新建 " + name, source: "", hint: "编写 FindProxyForURL(url, host) 函数，保存后自动选中新配置。") { data in
                try FileManager.default.createDirectory(at: self.configsDir, withIntermediateDirectories: true)
                try data.write(to: url, options: .withoutOverwriting)
                self.applyConfig(data, name: name)
                self.append("已新建并选用 · " + name, kind: .config)
            }
            return
        }
    }
    func editPAC(title: String, source: String, hint: String = "保存后立即更新本应用提供的 PAC 脚本。", save: ((Data) throws -> Void)? = nil) {
        popover.performClose(nil); NSApp.activate(ignoringOtherApps: true)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 640, height: 350))
        scroll.hasVerticalScroller = true; scroll.borderType = .bezelBorder
        let editor = NSTextView(frame: scroll.bounds)
        editor.isEditable = save != nil; editor.isSelectable = true
        editor.isRichText = false; editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false; editor.isAutomaticTextReplacementEnabled = false
        editor.isVerticallyResizable = true; editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        editor.string = source; scroll.documentView = editor
        let alert = NSAlert(); alert.messageText = title
        alert.informativeText = hint; alert.accessoryView = scroll
        guard let save = save else {
            alert.addButton(withTitle: "确认")
            alert.runModal()
            return
        }
        alert.addButton(withTitle: "保存"); alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = editor
        while alert.runModal() == .alertFirstButtonReturn {
            do {
                try save(validatedPAC(Data(editor.string.utf8)))
                return
            } catch { alert.informativeText = "未保存：" + error.localizedDescription }
        }
    }
    @objc func deleteConfig() {
        guard !configName.isEmpty, !busy, !testing else { return }
        let name = configName, url = pacURL
        popover.performClose(nil); NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert(); alert.alertStyle = .warning
        alert.messageText = "删除 \(name)？"
        alert.informativeText = "导入的副本将移到废纸篓，并切换回默认配置。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "删除")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        guard !services().contains(where: { ours($0.config) && ($0.config["ProxyAutoConfigURLString"] as? String) == url }) else {
            warn("系统仍在使用此配置。请先启用其他配置或停用系统 PAC，再删除。")
            return
        }
        do {
            let data = try defaultPAC()
            try FileManager.default.trashItem(at: configsDir.appendingPathComponent(name), resultingItemURL: nil)
            server?.removePAC(filename: name)
            applyConfig(data, name: "")
            append("已移到废纸篓 · " + name + " · 已选用默认配置", kind: .config)
        } catch { warn("删除失败：" + error.localizedDescription) }
    }
    @objc func selectConfig() {
        guard !testing, !busy else { reloadConfigs(); return }
        let index = configPicker.indexOfSelectedItem
        do { try activateConfig(index > 0 ? configNames[index - 1] : "") }
        catch { reloadConfigs(); warn("配置加载失败：" + error.localizedDescription) }
    }
    @objc func importConfig() {
        guard !testing, !busy else { return }
        popover.performClose(nil); NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel(); panel.title = "导入 PAC 配置"; panel.allowedContentTypes = [UTType(filenameExtension: "pac") ?? .plainText]; panel.allowsMultipleSelection = false; panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try validatedPAC(Data(contentsOf: url))
            try FileManager.default.createDirectory(at: configsDir, withIntermediateDirectories: true)
            // Import a managed copy; reimporting the same filename updates that configuration.
            try data.write(to: configsDir.appendingPathComponent(url.lastPathComponent), options: .atomic)
            applyConfig(data, name: url.lastPathComponent)
            append("已导入并选用 · " + filename, kind: .config)
        } catch { warn("配置导入失败：" + error.localizedDescription) }
    }
    @objc func clearLogs() {
        do {
            try "".write(to: logURL, atomically: true, encoding: .utf8)
            entries.removeAll(); logs.string = ""
        } catch { warn("日志清除失败：" + error.localizedDescription) }
    }
    @objc func refreshClicked() { refresh() }
    func refresh() {
        guard !polling, !busy else { return }; polling = true
        let checkedURL = pacURL, checkedPort = corePort, checkedData = pac, revision = pacHealth.revision, checkedSettingsRevision = settingsRevision
        DispatchQueue.global(qos: .utility).async {
            let list = services(); let active = activeID(); let core = portOpen(checkedPort); let actual = fetchPAC(url: checkedURL)
            DispatchQueue.main.async {
                self.polling = false
                guard !self.busy, checkedSettingsRevision == self.settingsRevision, checkedPort == self.corePort,
                      self.pacHealth.finish(revision: revision, expected: checkedData, received: actual) else {
                    self.refresh()
                    return
                }
                self.allServices = list; self.core = core
                if !list.contains(where: { $0.id == self.selectedID }) { self.selectedID = active ?? list.first(where: { $0.name == "Wi-Fi" })?.id ?? list.first?.id }
                self.picker.removeAllItems()
                for s in list { self.picker.addItem(withTitle: s.name + (s.id == active ? "（当前）" : "")); self.picker.lastItem?.representedObject = s.id }
                if let index = list.firstIndex(where: { $0.id == self.selectedID }) { self.picker.selectItem(at: index) }
                self.paint()
                self.recordStateChanges()
            }
        }
    }
    func recordStateChanges() {
        guard pacHealth.result != nil else { return }
        if stateLog.changed("service", to: title.stringValue) { append(pacHealth.status(ownReady: ownReady), kind: .service) }
        if stateLog.changed("core", to: coreLabel.stringValue) { append("127.0.0.1:\(corePort) · " + (core ? "可连接" : "无法连接"), kind: .core) }
        if stateLog.changed("system", to: systemLabel.stringValue) { append(systemLabel.stringValue.replacingOccurrences(of: "系统 PAC：", with: ""), kind: .system) }
    }
    func paint() {
        title.stringValue = "PAC 服务：" + pacHealth.status(ownReady: ownReady)
        coreLabel.stringValue = core ? "代理核心：可连接 · 127.0.0.1:\(corePort)" : "代理核心：无法连接 · 127.0.0.1:\(corePort)"
        coreLabel.textColor = core ? .systemGreen : .systemOrange
        if let s = selected {
            if correct(s.config, url: pacURL) && !expected { expected = true; UserDefaults.standard.set(true, forKey: "expectedPAC") }
            systemLabel.stringValue = "系统 PAC：" + systemPACSummary(s.config, selectedURL: pacURL) + " · " + s.name
            systemLabel.textColor = correct(s.config, url: pacURL) ? .systemGreen : (isOn(s.config, "ProxyAutoConfigEnable") ? .systemOrange : .secondaryLabelColor)
        } else { systemLabel.stringValue = "系统 PAC：无法读取网络设置"; systemLabel.textColor = .systemOrange }
        notice.stringValue = busy ? "正在等待 macOS 授权或验证设置…" : (!ownReady && health ? "当前复用外部服务；它的请求日志不会出现在这里。停止旧 Python 服务后点“启动服务”，即可使用本应用日志。" : "关闭面板后应用仍在菜单栏运行；不需要 Python 或终端。")
        buttons.forEach { $0.isEnabled = !busy }; picker.isEnabled = !busy
        item.button?.contentTintColor = nil
        configPicker.isEnabled = !busy && !testing
        updateConfigButtons()
        item.button?.toolTip = title.stringValue + "\n" + systemLabel.stringValue
    }
    @objc func openSafari() {
        NSWorkspace.shared.open([URL(string: "https://chatgpt.com/")!], withApplicationAt: URL(fileURLWithPath: "/Applications/Safari.app"), configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if let error = error { DispatchQueue.main.async { self.append("无法打开 Safari · " + error.localizedDescription, kind: .error) } }
        }
    }
    func showTestReminder(_ reminder: String?) { chainReminder = reminder }
    func finishChainResult() {
        if let reminder = chainReminder {
            testResult.stringValue += " · 提醒：" + reminder
        }
        testResult.toolTip = testResult.stringValue
        let route = testProxyDescription.map { " · 代理：" + $0 } ?? ""
        append(testProfileName + " · " + testResult.stringValue + route, kind: .test)
    }
    @objc func testChain() {
        guard !testing, !busy else { return }; testing = true
        testResult.stringValue = "测试中…"; testResult.textColor = .secondaryLabelColor
        showTestReminder(nil); testResult.toolTip = nil
        testProfileName = filename; testProxyDescription = nil
        append("开始 · " + testProfileName + " → chatgpt.com", kind: .test)
        let expectedPAC = pac
        let expectedURL = pacURL
        DispatchQueue.global(qos: .utility).async {
            let activeConfig = activeID().flatMap { id in services().first(where: { $0.id == id })?.config }
            let reminder = chainSystemReminder(config: activeConfig, selectedURL: expectedURL)
            DispatchQueue.main.async {
                self.showTestReminder(reminder)
            }
            do {
                guard let data = fetchPAC(url: expectedURL) else {
                    throw NSError(domain: appID, code: 10, userInfo: [NSLocalizedDescriptionKey: "无法从所选 PAC 地址获取文件"])
                }
                guard data == expectedPAC, let script = String(data: data, encoding: .utf8) else {
                    throw NSError(domain: appID, code: 11, userInfo: [NSLocalizedDescriptionKey: "服务返回的内容与所选 PAC 不一致"])
                }
                let target = URL(string: "https://chatgpt.com/")!
                var cfError: Unmanaged<CFError>?
                let resolved = CFNetworkCopyProxiesForAutoConfigurationScript(script as CFString, target as CFURL, &cfError)?.takeRetainedValue() as? [[String: Any]]
                let evaluationError = cfError?.takeRetainedValue()
                guard evaluationError == nil, let proxy = resolved?.first, let type = proxy[kCFProxyTypeKey as String] as? String else {
                    throw NSError(domain: appID, code: 12, userInfo: [NSLocalizedDescriptionKey: "PAC 已获取，但无法解析 ChatGPT 的代理规则"])
                }
                guard [kCFProxyTypeHTTP as String, kCFProxyTypeHTTPS as String].contains(type) else {
                    let route = type == kCFProxyTypeNone as String ? "DIRECT" : (type == kCFProxyTypeSOCKS as String ? "SOCKS" : "其他类型")
                    DispatchQueue.main.async {
                        self.testing = false
                        self.testResult.stringValue = "PAC 已读取 · \(route) · 未测试 HTTP 代理"
                        self.testResult.textColor = .secondaryLabelColor
                        self.finishChainResult()
                    }
                    return
                }
                guard let host = proxy[kCFProxyHostNameKey as String] as? String, !host.isEmpty,
                      let port = (proxy[kCFProxyPortNumberKey as String] as? NSNumber)?.intValue, (1...65535).contains(port) else {
                    throw NSError(domain: appID, code: 13, userInfo: [NSLocalizedDescriptionKey: "PAC 已解析，但返回的 HTTP 代理地址或端口无效"])
                }
                DispatchQueue.main.async { self.testProxyDescription = "HTTP \(host):\(port)" }
                let config = URLSessionConfiguration.ephemeral
                // Use the route returned by the actual downloaded PAC, with no direct fallback.
                config.connectionProxyDictionary = ["HTTPEnable": 1, "HTTPProxy": host, "HTTPPort": port, "HTTPSEnable": 1, "HTTPSProxy": host, "HTTPSPort": port, "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0]
                config.timeoutIntervalForRequest = 15; config.timeoutIntervalForResource = 20
                let session = URLSession(configuration: config)
                var request = URLRequest(url: target); request.setValue("PACBar-chain-test", forHTTPHeaderField: "User-Agent"); request.cachePolicy = .reloadIgnoringLocalCacheData
                session.dataTask(with: request) { _, response, error in
                    session.finishTasksAndInvalidate()
                    DispatchQueue.main.async {
                        self.testing = false
                        if let error = error { self.testResult.stringValue = "测试失败 · " + error.localizedDescription; self.testResult.textColor = .systemRed }
                        else if let http = response as? HTTPURLResponse {
                            if (200..<400).contains(http.statusCode) { self.testResult.stringValue = "代理可达 · HTTP \(http.statusCode)"; self.testResult.textColor = .systemGreen }
                            else { self.testResult.stringValue = "已收到响应 · HTTP \(http.statusCode)"; self.testResult.textColor = .systemOrange }
                        } else { self.testResult.stringValue = "测试失败 · 无有效 HTTP 响应"; self.testResult.textColor = .systemRed }
                        self.finishChainResult()
                    }
                }.resume()
            } catch {
                DispatchQueue.main.async { self.testing = false; self.testResult.stringValue = "测试失败 · " + error.localizedDescription; self.testResult.textColor = .systemRed; self.finishChainResult() }
            }
        }
    }
    @objc func startService() { server.start(); refresh() }
    func warn(_ text: String) { append(text, kind: .notice); let alert = NSAlert(); alert.messageText = "PAC 管理"; alert.informativeText = text; alert.addButton(withTitle: "知道了"); alert.runModal() }
    func hasOurPAC() -> Bool { services().contains { ours($0.config) } }
    @objc func stopService() {
        if hasOurPAC() { warn("有网络连接仍在使用此 PAC 地址。请先停用系统 PAC 或恢复上次设置，再停止服务，避免后续 PAC 下载失败。"); return }
        if !ownReady { warn("当前服务不是本应用启动的，不会结束未知进程。请在原终端用 Control+C 停止旧服务。"); return }
        server.stop()
    }
    @objc func enablePAC() {
        guard pacHealth.result != nil else { warn("正在检查所选 PAC，请稍后再试。"); return }
        guard health else { warn("请先启动或检查 PAC 服务。代理核心未启动不会阻止启用，但 GPT 在核心启动前无法通过代理连接。"); return }
        perform(.enable)
    }
    @objc func disablePAC() { perform(.disable) }
    @objc func undoPAC() { perform(.undo) }
    enum Operation { case enable, disable, undo }
    func perform(_ operation: Operation) {
        guard !busy, let s = selected else { return }
        if operation == .enable && correct(s.config, url: pacURL) { refresh(); return }
        if operation == .disable && !ours(s.config) { warn("所选连接没有启用本应用的 PAC，不会停用其他 PAC 配置。"); return }
        let requestedURL = pacURL
        busy = true; paint()
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                guard let before = services().first(where: { $0.id == s.id }) else { throw NSError(domain: appID, code: 1, userInfo: [NSLocalizedDescriptionKey: "网络连接已变化，请重新选择"]) }
                if operation == .disable && !ours(before.config) { throw NSError(domain: appID, code: 6, userInfo: [NSLocalizedDescriptionKey: "系统 PAC 已变化，不会停用其他配置，请刷新后重试"]) }
                var target = before.config
                var lines: [String]
                var name = before.name; var id = before.id
                if operation == .enable {
                    target["ProxyAutoConfigURLString"] = requestedURL
                    for flag in flags { target[flag.0] = flag.0 == "ProxyAutoConfigEnable" ? 1 : 0 }
                    lines = enableCommands(name, url: requestedURL)
                } else if operation == .disable {
                    target["ProxyAutoConfigEnable"] = 0
                    lines = ["/usr/sbin/networksetup -setautoproxystate " + quote(name) + " off"]
                } else {
                    let value = try JSONSerialization.jsonObject(with: Data(contentsOf: self.backupURL)) as? [String: Any]
                    guard let saved = value, let savedID = saved["id"] as? String, let config = saved["config"] as? [String: Any], let current = services().first(where: { $0.id == savedID }) else { throw NSError(domain: appID, code: 2, userInfo: [NSLocalizedDescriptionKey: "没有可恢复的备份，或备份的网络连接已不存在"]) }
                    target = config; name = current.name; id = current.id; lines = restoreCommands(name, config)
                    if ours(config) && fetchPAC(url: config["ProxyAutoConfigURLString"] as! String) == nil { throw NSError(domain: appID, code: 3, userInfo: [NSLocalizedDescriptionKey: "备份依赖本机 PAC，请先启动服务"]) }
                }
                guard let original = services().first(where: { $0.id == id }) else { throw NSError(domain: appID, code: 4) }
                let record: [String: Any] = ["id": id, "name": name, "config": original.config, "time": Date().description]
                let backup = try JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys])
                let archive = self.dataDir.appendingPathComponent("backup-\(UUID().uuidString).json")
                try backup.write(to: archive, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archive.path)
                try runAdmin(lines, rollback: restoreCommands(name, original.config))
                guard let after = services().first(where: { $0.id == id }), flags.allSatisfy({ isOn(after.config, $0.0) == isOn(target, $0.0) }), !isOn(target, "ProxyAutoConfigEnable") || (after.config["ProxyAutoConfigURLString"] as? String) == (target["ProxyAutoConfigURLString"] as? String) else {
                    let current = services().first { $0.id == id }?.config ?? [:]
                    try runAdmin(restoreCommands(name, original.config), rollback: restoreCommands(name, current))
                    throw NSError(domain: appID, code: 5, userInfo: [NSLocalizedDescriptionKey: "设置验证失败，已尝试回滚；请检查系统代理页面"])
                }
                if operation != .undo { try backup.write(to: self.backupURL, options: .atomic); try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: self.backupURL.path) }
                DispatchQueue.main.async {
                    self.busy = false; self.settingsRevision += 1; self.expected = ours(target); self.selectedID = id
                    UserDefaults.standard.set(self.expected, forKey: "expectedPAC"); UserDefaults.standard.set(id, forKey: "serviceID")
                    let summary = systemPACSummary(after.config, selectedURL: self.pacURL) + " · " + name
                    self.append((operation == .undo ? "已恢复 · " : "") + summary, kind: .system)
                    _ = self.stateLog.changed("system", to: "系统 PAC：" + summary)
                    self.refresh()
                }
            } catch {
                DispatchQueue.main.async { self.busy = false; self.settingsRevision += 1; self.paint(); self.warn("操作未完成 · " + error.localizedDescription); self.refresh() }
            }
        }
    }
    @objc func quit() {
        if busy { warn("代理设置操作尚未完成，请稍后退出。"); return }
        if ownReady && hasOurPAC() { warn("系统仍在使用本应用的 PAC。请先停用系统 PAC 或恢复上次设置，再退出。"); return }
        NSApp.terminate(nil)
    }
    func applicationWillTerminate(_ notification: Notification) { server?.stop() }
}

if CommandLine.arguments.contains("--test-pac-resolution") {
    let source = try String(contentsOf: Bundle.main.url(forResource: "gpt-v2-http", withExtension: "pac")!, encoding: .utf8)
    for (address, kind) in [("https://chatgpt.com/", kCFProxyTypeHTTPS), ("https://canvas.cityu.edu.hk/", kCFProxyTypeNone)] {
        var error: Unmanaged<CFError>?
        guard let result = CFNetworkCopyProxiesForAutoConfigurationScript(source as CFString, URL(string: address)! as CFURL, &error)?.takeRetainedValue() as? [[String: Any]], let first = result.first else { print("PAC resolution failed"); exit(1) }
        if (first[kCFProxyTypeKey as String] as? String) != kind as String { print("Unexpected proxy type"); exit(1) }
    }
    print("PASS: native CFNetwork PAC resolution for ChatGPT and Canvas"); exit(0)
}
if CommandLine.arguments.contains("--configuration-test") {
    let valid = Data("function FindProxyForURL(url, host) { return 'DIRECT'; }".utf8)
    let validated = try validatedPAC(valid); precondition(validated == valid)
    for invalid in [Data(), Data("function FindProxyForURL( {".utf8), Data([0xff, 0xfe]), Data(repeating: 65, count: 2 * 1024 * 1024 + 1)] {
        do { _ = try validatedPAC(invalid); fatalError("Invalid PAC was accepted") } catch { }
    }
    print("PASS: valid PAC, invalid syntax, empty file, encoding and size limits"); exit(0)
}
if CommandLine.arguments.contains("--port-edit-test") {
    let source = Data("""
    // 'PROXY comment.test:1000'
    /* "PROXY comment.test:2000" */
    function FindProxyForURL(url, host) {
        if (host === "测试") return 'PROXY 127.0.0.1:7892; PROXY [::1]:80; DIRECT';
        return "proxy example.test:8080; PROXY already.test:10809; SOCKS5 other.test:7892; HTTPS other.test:7892";
    }
    """.utf8)
    let rewritten = try rewriteProxyPorts(source, port: 10809)
    precondition(rewritten.count == 3)
    let expected = String(decoding: source, as: UTF8.self)
        .replacingOccurrences(of: "127.0.0.1:7892", with: "127.0.0.1:10809")
        .replacingOccurrences(of: "[::1]:80", with: "[::1]:10809")
        .replacingOccurrences(of: "example.test:8080", with: "example.test:10809")
    precondition(rewritten.data == Data(expected.utf8))
    let repeated = try rewriteProxyPorts(rewritten.data, port: 10809)
    precondition(repeated.count == 0 && repeated.data == rewritten.data)
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let imported = dir.appendingPathComponent("imported.pac")
    let standard = dir.appendingPathComponent("Default.pac")
    try source.write(to: imported)
    let edit = PACPortEdit(name: "imported.pac", url: imported, original: source, replacement: rewritten.data, count: 3)
    let new = PACPortEdit(name: "", url: standard, original: nil, replacement: rewritten.data, count: 3)
    let bad = PACPortEdit(name: "bad", url: dir.appendingPathComponent("missing/file.pac"), original: nil, replacement: rewritten.data, count: 3)
    do { try savePortEdits([edit, new, bad]); fatalError("Expected write failure") } catch { }
    let rolledBack = try storedPAC(at: imported), removed = try storedPAC(at: standard)
    precondition(rolledBack == source && removed == nil)
    try savePortEdits([edit, new])
    let saved = try storedPAC(at: imported), created = try storedPAC(at: standard)
    precondition(saved == rewritten.data && created == rewritten.data)
    do { try savePortEdits([edit]); fatalError("Expected stale preview rejection") } catch { }
    print("PASS: proxy matching and counts, comments and other directives preserved, save/rollback and stale preview protection")
}
if CommandLine.arguments.contains("--port-edit-test") { exit(0) }
if CommandLine.arguments.contains("--log-test") {
    var states = StateLog()
    precondition(states.changed("service", to: "正常运行"))
    for _ in 0..<10 { precondition(!states.changed("service", to: "正常运行")) }
    precondition(states.changed("system", to: "未启用"))
    precondition(!states.changed("service", to: "正常运行"))
    precondition(states.changed("service", to: "检查失败"))
    precondition(states.changed("service", to: "正常运行"))
    precondition(logText("GET /测试\n[伪造]\r\t") == "GET /测试 [伪造]  ")
    let enabled: [String: Any] = ["ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": pacURL]
    precondition(systemPACSummary(enabled, selectedURL: pacURL) == "所选配置已启用")
    precondition(systemPACSummary(enabled, selectedURL: configURL("other.pac")) == "使用其他配置")
    var mixed = enabled; mixed["HTTPEnable"] = 1
    precondition(systemPACSummary(mixed, selectedURL: pacURL) == "所选配置已启用 · 其他代理开启")
    precondition(systemPACSummary([:], selectedURL: pacURL) == "未启用")
    print("PASS: unchanged states suppressed, transitions retained, log lines sanitized, system summaries distinct")
    exit(0)
}
if CommandLine.arguments.contains("--health-test") {
    var state = PACHealth()
    let old = Data("old".utf8), current = Data("current".utf8)
    let previous = state.revision
    precondition(state.finish(revision: previous, expected: old, received: old))
    precondition(state.status(ownReady: true) == "正常运行")
    state.invalidate()
    precondition(state.status(ownReady: true) == "检查中…")
    precondition(!state.finish(revision: previous, expected: old, received: nil))
    precondition(state.result == nil)
    precondition(state.finish(revision: state.revision, expected: current, received: current))
    precondition(state.status(ownReady: true) == "正常运行")
    precondition(state.finish(revision: state.revision, expected: current, received: old))
    precondition(state.status(ownReady: true) == "检查失败")
    precondition(state.finish(revision: state.revision, expected: current, received: nil))
    precondition(state.status(ownReady: false) == "不可用")
    print("PASS: pending state, stale probe discarded, successful and genuine failed probes")
    exit(0)
}
if CommandLine.arguments.contains("--self-test") {
    let test: [String: Any] = ["ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": pacURL, "HTTPEnable": 0]
    let customURL = configURL("配置 新 #?.pac")
    precondition(URL(string: customURL)!.path == "/配置 新 #?.pac")
    precondition(URL(string: customURL)!.query == nil)
    let custom: [String: Any] = ["ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": customURL]
    precondition(ours(custom) && correct(custom, url: customURL) && !correct(custom))
    precondition(enableCommands("Wi-Fi", url: customURL).first!.contains(quote(customURL)))
    precondition(corePortValue(" 10809 ") == 10809)
    for invalid in ["0", "65536", "-1", "text", "18792"] { precondition(corePortValue(invalid) == nil) }
    let customPAC = try bundledPAC(port: 10809)
    precondition(String(decoding: customPAC, as: UTF8.self).contains("PROXY 127.0.0.1:10809"))
    precondition(chainSystemReminder(config: test, selectedURL: pacURL) == nil)
    precondition(chainSystemReminder(config: test, selectedURL: customURL) == "系统正使用其他 PAC")
    precondition(chainSystemReminder(config: ["ProxyAutoConfigEnable": 0], selectedURL: pacURL) == "所选 PAC 未启用")
    precondition(chainSystemReminder(config: nil, selectedURL: pacURL) != nil)
    var mixed = test; mixed["HTTPEnable"] = 1
    precondition(chainSystemReminder(config: mixed, selectedURL: pacURL) != nil)
    precondition(correct(test)); precondition(!correct(["HTTPEnable": 1]))
    precondition(!correct(["ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": "http://elsewhere/pac"]))
    precondition(enableCommands("Wi-Fi'; echo injected").count == 6)
    precondition(restoreCommands("Wi-Fi", test).count == 6)
    precondition(quote("a'b") == "'a'\\''b'")
    print("PASS: proxy state, apply/restore command generation, quoting")
    exit(0)
}
if let index = CommandLine.arguments.firstIndex(of: "--server-test"), CommandLine.arguments.count > index + 1 {
    let pac = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[index + 1]))
    let server = PACServer(pac: pac, filename: URL(fileURLWithPath: CommandLine.arguments[index + 1]).lastPathComponent, log: { kind, text in print("[\(kind.rawValue)] \(text)"); fflush(stdout) }, state: { ready, message in print("READY=\(ready) \(message)"); fflush(stdout) })
    server.start(port: 18793)
    if CommandLine.arguments.count > index + 2 {
        let replacement = try validatedPAC(Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[index + 2])))
        let name = URL(fileURLWithPath: CommandLine.arguments[index + 2]).lastPathComponent
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { server.updatePAC(replacement, filename: name) }
        if CommandLine.arguments.count > index + 3 {
            let edited = try validatedPAC(Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[index + 3])))
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { server.updatePAC(edited, filename: name) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { server.removePAC(filename: name) }
        }
    }
    RunLoop.current.run(); exit(0)
}
if let index = CommandLine.arguments.firstIndex(of: "--render-preview"), CommandLine.arguments.count > index + 1 {
    let app = NSApplication.shared; app.setActivationPolicy(.prohibited)
    let preview = AppDelegate(); preview.makeUI()
    preview.title.stringValue = "PAC 服务：正常运行"
    preview.coreLabel.stringValue = "代理核心：可连接 · 127.0.0.1:7892"
    preview.coreLabel.textColor = .systemGreen
    preview.systemLabel.stringValue = "系统 PAC：所选配置已启用 · Wi-Fi"
    preview.systemLabel.textColor = .systemGreen
    preview.notice.stringValue = "关闭面板后应用仍在菜单栏运行；不需要 Python 或终端。"
    preview.picker.addItem(withTitle: "Wi-Fi（当前）")
    preview.configName = "示例.pac"
    preview.configPicker.addItem(withTitle: preview.configName)
    preview.configPicker.selectItem(withTitle: preview.configName)
    preview.address.stringValue = "PAC URL：" + preview.pacURL
    preview.updateConfigButtons()
    preview.showTestReminder(nil)
    preview.testResult.stringValue = "代理可达 · HTTP 200"; preview.testResult.textColor = .systemGreen
    preview.logs.string = "[11-05 14:30:02] [应用] 已启动 · 当前配置：示例.pac\n[11-05 14:30:03] [服务] 正常运行\n[11-05 14:30:03] [核心] 127.0.0.1:7892 · 可连接\n[11-05 14:30:03] [系统] 所选配置已启用 · Wi-Fi\n[11-05 14:31:18] [请求] GET /示例.pac · HTTP 200 · UA: CFNetwork\n[11-05 14:32:01] [测试] 开始 · 示例.pac → chatgpt.com\n[11-05 14:32:02] [测试] 示例.pac · 代理可达 · HTTP 200 · 代理：HTTP 127.0.0.1:7892"
    let view = preview.popover.contentViewController!.view
    let window = NSWindow(contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: .aqua)
    window.contentView = view
    view.wantsLayer = true; view.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    view.layoutSubtreeIfNeeded()
    guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(1) }
    view.cacheDisplay(in: view.bounds, to: bitmap)
    try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[index + 1]))
    print("Rendered preview without starting service or modifying system settings")
    exit(0)
}
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
