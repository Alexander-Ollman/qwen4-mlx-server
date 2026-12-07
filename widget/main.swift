import AppKit
import Foundation
import ServiceManagement

// MARK: - Config

// Config: env vars override ~/Library/Application Support/QwenKV/config.json,
// which overrides built-in defaults.
let appSupport = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/QwenKV")
let configFromDisk =
    (try? Data(contentsOf: appSupport.appendingPathComponent("config.json")))
    .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }

let env = ProcessInfo.processInfo.environment
func configValue(_ configKey: String, _ envKey: String, _ fallback: String) -> String {
    env[envKey] ?? (configFromDisk?[configKey] as? String) ?? fallback
}

let BASE = configValue("base_path", "OMLX_BASE", NSHomeDirectory() + "/.local/share/qwen4-omlx")
let SETTINGS_PATH = BASE + "/settings.json"
let RUNTIME_PY = BASE + "/runtime/bin/python"
let SERVER_URL = configValue("server_url", "OMLX_URL", "http://127.0.0.1:8084")
let POLL_INTERVAL: TimeInterval = 5.0
let CTX_PER_SESSION = configFromDisk?["context_per_session"] as? Int ?? 32_768 // settings.json sampling.max_context_window

// MARK: - Formatting helpers

func gbString(_ bytes: Double) -> String { String(format: "%.1f GB", bytes / 1_000_000_000) }

func tokString(_ t: Int) -> String {
    if t >= 1_000_000 { return String(format: "%.1fM", Double(t) / 1_000_000) }
    if t >= 1_000 { return String(format: "%.0fK", Double(t) / 1_000) }
    return "\(t)"
}

func blockGauge(_ frac: Double, width: Int = 8) -> String {
    let filled = max(0, min(width, Int((frac * Double(width)).rounded())))
    return String(repeating: "▰", count: filled) + String(repeating: "▱", count: width - filled)
}

// MARK: - Small process helpers

@discardableResult
func runProcess(_ path: String, _ args: [String], capture: Bool = false) -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = capture ? Pipe() : nil
    if capture { p.standardOutput = pipe; p.standardError = Pipe() }
    do {
        try p.run()
        p.waitUntilExit()
        guard capture, let pipe else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    } catch { return nil }
}

extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }

// MARK: - App delegate

final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var pollTimer: Timer?
    var adminToken: String?

    // Last poll results
    var serverUp = false
    var modelId = ""
    var modelLoaded = false
    var pressureCurrent = 0.0
    var pressureSoft = 0.0
    var pressureHard = 0.0
    var pressureLevel = "?"
    var cacheEfficiency = 0.0
    var sessions: [(id: String, prompt: Int, gen: Int, tps: Double)] = []
    var liveContextTokens = 0
    var startInFlight = false

    // Calibration: bytes-per-context-token slope, persisted
    var slopeSamples: [(tokens: Double, bytes: Double)] = []
    var bytesPerToken: Double? {
        get {
            let v = UserDefaults.standard.double(forKey: "kv.bytesPerToken")
            return v > 0 ? v : nil
        }
        set { UserDefaults.standard.set(newValue ?? 0, forKey: "kv.bytesPerToken") }
    }

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "Q4 …"
        rebuildMenu(serverUp: false, forcerRefresh: false)
        poll()
        pollTimer = Timer.scheduledTimer(withTimeInterval: POLL_INTERVAL, repeats: true) { [weak self] _ in
            self?.poll()
        }
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    // MARK: Polling

    func poll() {
        // Server liveness via public health endpoint
        guard let healthURL = URL(string: SERVER_URL + "/health") else { return }
        var req = URLRequest(url: healthURL)
        req.timeoutInterval = 3
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, _ in
            let up = (resp as? HTTPURLResponse)?.statusCode == 200
            DispatchQueue.main.async { self?.handleHealth(data: data, up: up) }
        }.resume()
    }

    func handleHealth(data: Data?, up: Bool) {
        if up != serverUp {
            serverUp = up
            rebuildMenu(serverUp: up, forcerRefresh: false)
        }
        if up {
            if let d = try? JSONSerialization.jsonObject(with: data ?? Data()) as? [String: Any],
               let pool = d["engine_pool"] as? [String: Any] {
                modelId = (d["default_model"] as? String) ?? modelId
                modelLoaded = (pool["loaded_count"] as? Int ?? 0) > 0
            }
            fetchPublicStatus()
            fetchAdminStats()
        } else {
            sessions = []
            liveContextTokens = 0
            updateTitle(serverUp: false)
        }
    }

    func fetchPublicStatus() {
        guard let url = URL(string: SERVER_URL + "/api/status") else { return }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self, let d = try? JSONSerialization.jsonObject(with: data ?? Data()) as? [String: Any] else { return }
            DispatchQueue.main.async {
                self.cacheEfficiency = d["cache_efficiency"] as? Double ?? 0
            }
        }.resume()
    }

    // Admin stats: mint itsdangerous session token via the omlx runtime python
    func mintAdminToken() -> String? {
        if let t = adminToken { return t }
        let code = """
        import json
        from itsdangerous import URLSafeTimedSerializer
        key = json.load(open('\(SETTINGS_PATH)'))['auth']['secret_key']
        print(URLSafeTimedSerializer(key).dumps({'admin': True, 'remember': True}))
        """
        guard let token = runProcess(RUNTIME_PY, ["-c", code], capture: true)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else { return nil }
        adminToken = token
        return token
    }

    func fetchAdminStats() {
        guard let token = mintAdminToken(), let url = URL(string: SERVER_URL + "/admin/api/stats") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 4
        req.setValue("omlx_admin_session=\(token)", forHTTPHeaderField: "Cookie")
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, _ in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            DispatchQueue.main.async {
                guard let self else { return }
                if code == 401 { self.adminToken = nil; return } // re-mint next poll
                guard code == 200,
                      let d = try? JSONSerialization.jsonObject(with: data ?? Data()) as? [String: Any],
                      let am = d["active_models"] as? [String: Any],
                      let mp = am["memory_pressure"] as? [String: Any] else { return }
                self.pressureCurrent = mp["current_bytes"] as? Double ?? 0
                self.pressureSoft = mp["soft_bytes"] as? Double ?? 0
                self.pressureHard = mp["hard_bytes"] as? Double ?? 0
                self.pressureLevel = mp["pressure_level"] as? String ?? "?"
                self.parseSessions(am["models"] as? [[String: Any]] ?? [])
                self.calibrate()
                self.updateTitle(serverUp: true)
                self.rebuildMenu(serverUp: true, forcerRefresh: false)
            }
        }.resume()
    }

    func parseSessions(_ models: [[String: Any]]) {
        var out: [(String, Int, Int, Double)] = []
        for m in models {
            let gen = m["generating"] as? [[String: Any]] ?? []
            let pre = m["prefilling"] as? [[String: Any]] ?? []
            let wait = m["waiting"] as? [[String: Any]] ?? []
            for g in gen {
                out.append((shortId(g["request_id"]),
                            g["prompt_tokens"] as? Int ?? 0,
                            g["generated_tokens"] as? Int ?? 0,
                            g["tokens_per_second"] as? Double ?? 0))
            }
            for p in pre {
                out.append((shortId(p["request_id"]), p["prompt_tokens"] as? Int ?? 0, 0, 0))
            }
            for w in wait {
                out.append((shortId(w["request_id"]), w["prompt_tokens"] as? Int ?? 0, 0, 0))
            }
        }
        sessions = out
        liveContextTokens = out.map { $0.1 + $0.2 }.reduce(0, +)
    }

    func shortId(_ v: Any?) -> String {
        guard let s = v as? String else { return "?" }
        return String(s.prefix(8))
    }

    // Learn GB-per-context-token from observed (live tokens, footprint) spread
    func calibrate() {
        guard liveContextTokens > 0, pressureCurrent > 0 else { return }
        slopeSamples.append((Double(liveContextTokens), pressureCurrent))
        if slopeSamples.count > 240 { slopeSamples.removeFirst(slopeSamples.count - 240) }
        guard let lo = slopeSamples.min(by: { $0.tokens < $1.tokens }),
              let hi = slopeSamples.max(by: { $0.tokens < $1.tokens }),
              hi.tokens - lo.tokens >= 30_000 else { return }
        let slope = (hi.bytes - lo.bytes) / (hi.tokens - lo.tokens)
        if slope > 100 && slope < 100_000 { bytesPerToken = slope }
    }

    // MARK: Title

    func updateTitle(serverUp: Bool) {
        guard serverUp else {
            statusItem.button?.title = "Q4 ⏻"
            statusItem.button?.contentTintColor = .systemGray
            return
        }
        let frac = pressureSoft > 0 ? min(1.0, pressureCurrent / pressureSoft) : 0
        let pct = Int((frac * 100).rounded())
        statusItem.button?.title = "Q4 \(blockGauge(frac)) \(pct)%"
        let color: NSColor
        if pressureLevel == "ok" && frac < 0.70 { color = .systemGreen }
        else if frac < 0.85 { color = .systemYellow }
        else { color = .systemRed }
        statusItem.button?.contentTintColor = color
    }

    // MARK: Menu

    @objc func refreshNow() { poll() }

    @objc func openDashboard() {
        NSWorkspace.shared.open(URL(string: SERVER_URL + "/admin")!)
    }

    @objc func toggleLaunchAtLogin() {
        let svc = SMAppService.mainApp
        do {
            if svc.status == .enabled { try svc.unregister() }
            else { try svc.register() }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Launch at Login failed"
            alert.informativeText = String(describing: error)
            alert.runModal()
        }
        rebuildMenu(serverUp: serverUp, forcerRefresh: false)
    }

    var launchAtLoginEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    @objc func toggleModel() {
        let path = modelLoaded ? "/v1/models/\(modelId)/unload" : "/v1/models/\(modelId)/load"
        guard let url = URL(string: SERVER_URL + path) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 120
        URLSession.shared.dataTask(with: req) { [weak self] _, _, _ in
            DispatchQueue.main.async { self?.poll() }
        }.resume()
    }

    @objc func stopServer() {
        // Find listening PID, SIGTERM it
        if let pidStr = runProcess("/usr/sbin/lsof", ["-ti", "tcp:8084", "-sTCP:LISTEN"], capture: true),
           let first = pidStr.split(separator: "\n").first.flatMap({ Int($0) }),
           let pid = Int32(exactly: first) {
            kill(pid, SIGTERM)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.rebuildMenu(serverUp: false, forcerRefresh: false)
            self?.poll()
        }
    }

    @objc func startServer() {
        guard !startInFlight else { return }
        startInFlight = true
        rebuildMenu(serverUp: serverUp, forcerRefresh: false)
        DispatchQueue.global().async { [weak self] in
            let cmd = "cd '\(BASE)' && nohup runtime/bin/python serve.py >> logs/server.log 2>&1 & disown"
            runProcess("/bin/sh", ["-c", cmd])
            DispatchQueue.main.async {
                self?.startInFlight = false
                self?.poll()
            }
        }
    }

    func item(_ title: String, _ action: Selector?, enabled: Bool = true) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: action, keyEquivalent: "")
        mi.target = self
        mi.isEnabled = enabled
        return mi
    }

    func rebuildMenu(serverUp: Bool, forcerRefresh: Bool) {
        let menu = NSMenu()
        menu.autoenablesItems = false

        if !serverUp {
            let head = NSMenuItem(title: "oMLX server — OFF", action: nil, keyEquivalent: "")
            menu.addItem(head)
            menu.addItem(.separator())
            menu.addItem(item(startInFlight ? "Starting…" : "Start Server", #selector(startServer), enabled: !startInFlight))
            menu.addItem(.separator())
            let login = item("Launch at Login", #selector(toggleLaunchAtLogin))
            login.state = launchAtLoginEnabled ? .on : .off
            menu.addItem(login)
            menu.addItem(item("Refresh", #selector(refreshNow)))
            statusItem.menu = menu
            updateTitle(serverUp: false)
            return
        }

        let head = NSMenuItem(title: "Qwen4 KV Pressure — \(pressureLevel.uppercased())", action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)

        let line1 = NSMenuItem(title: "Footprint \(gbString(pressureCurrent))  ·  soft \(gbString(pressureSoft))  ·  hard \(gbString(pressureHard))", action: nil, keyEquivalent: "")
        line1.isEnabled = false
        menu.addItem(line1)

        let ctxLine = "Live context: \(tokString(liveContextTokens)) tok across \(sessions.count) session\(sessions.count == 1 ? "" : "s")"
        let ctxItem = NSMenuItem(title: ctxLine, action: nil, keyEquivalent: "")
        ctxItem.isEnabled = false
        menu.addItem(ctxItem)

        var headroomLine = "Headroom: \(gbString(max(0, pressureHard - pressureCurrent))) to hard line"
        if let bpt = bytesPerToken, bpt > 0 {
            let tokLeft = Int((pressureHard - pressureCurrent) / bpt)
            let sessionsLeft = max(0, tokLeft / CTX_PER_SESSION)
            headroomLine += "  ≈ \(tokString(max(0, tokLeft))) tok  (~\(sessionsLeft) × 32K sessions)"
        } else {
            headroomLine += "  (calibrating tok estimate…)"
        }
        let hrItem = NSMenuItem(title: headroomLine, action: nil, keyEquivalent: "")
        hrItem.isEnabled = false
        menu.addItem(hrItem)

        let effItem = NSMenuItem(title: String(format: "Prefix-cache efficiency: %.0f%%", cacheEfficiency), action: nil, keyEquivalent: "")
        effItem.isEnabled = false
        menu.addItem(effItem)

        if !sessions.isEmpty {
            menu.addItem(.separator())
            for s in sessions.sorted(by: { ($0.prompt + $0.gen) > ($1.prompt + $1.gen) }) {
                let gen = s.gen > 0 ? " + \(tokString(s.gen)) gen" : ""
                let tps = s.tps > 0 ? String(format: "  · %.0f tok/s", s.tps) : ""
                let si = NSMenuItem(title: "  \(s.id) — \(tokString(s.prompt))\(gen)\(tps)", action: nil, keyEquivalent: "")
                si.isEnabled = false
                menu.addItem(si)
            }
        }

        menu.addItem(.separator())
        let modelLabel = modelLoaded ? "Unload Model (free KV + weights)" : "Load Model"
        menu.addItem(item("\(modelLabel)  [\(modelId.isEmpty ? "…" : String(modelId.prefix(12)))…]", #selector(toggleModel)))
        menu.addItem(item("Stop Server (kill omlx)", #selector(stopServer)))
        menu.addItem(.separator())
        let login = item("Launch at Login", #selector(toggleLaunchAtLogin))
        login.state = launchAtLoginEnabled ? .on : .off
        menu.addItem(login)
        menu.addItem(item("Refresh", #selector(refreshNow)))

        statusItem.menu = menu
        updateTitle(serverUp: true)
    }
}

// MARK: - Main

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()