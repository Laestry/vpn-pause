// VPN Pause: menu bar app that pauses chosen apps when the VPN drops
// and resumes them when it's back. Pausing = SIGSTOP / SIGCONT.

import AppKit
import Darwin
import Network
import UniformTypeIdentifiers

// MARK: - Settings

struct Settings: Codable {
    var apps: [String] = []          // app bundle paths, e.g. /Applications/Claude.app
    var allowed: [String] = []       // "1.2.3.4" exact, "1.2.3." prefix
    var countries: [String] = []     // ISO codes like "DE": any IP located there is allowed
    var enabled = true
    var notify = true
    var killAfter = 0                // seconds, 0 = never

    init() {}

    // Tolerate missing keys so settings from older versions still load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        apps = try c.decodeIfPresent([String].self, forKey: .apps) ?? []
        allowed = try c.decodeIfPresent([String].self, forKey: .allowed) ?? []
        countries = try c.decodeIfPresent([String].self, forKey: .countries) ?? []
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        notify = try c.decodeIfPresent(Bool.self, forKey: .notify) ?? true
        killAfter = try c.decodeIfPresent(Int.self, forKey: .killAfter) ?? 0
    }

    var hasRules: Bool { !allowed.isEmpty || !countries.isEmpty }

    // VPN_PAUSE_SETTINGS overrides the location (used for testing).
    static let file = ProcessInfo.processInfo.environment["VPN_PAUSE_SETTINGS"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/vpn-pause/settings.json")
    static let dir = file.deletingLastPathComponent()

    static func load() -> Settings {
        if let data = try? Data(contentsOf: file),
           let s = try? JSONDecoder().decode(Settings.self, from: data) { return s }
        var s = Settings()
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        s.apps = ["Claude.app", "Antigravity.app"].compactMap { name in
            ["/Applications/\(name)", "\(home)/Applications/\(name)"]
                .first { FileManager.default.fileExists(atPath: $0) }
        }
        return s
    }

    func save() {
        try? FileManager.default.createDirectory(at: Settings.dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(self).write(to: Settings.file)
    }

    func ipMatches(_ ip: String?) -> Bool {
        guard let ip else { return false }
        return allowed.contains { $0.hasSuffix(".") ? ip.hasPrefix($0) : ip == $0 }
    }

    func isAllowed(_ ip: String?, country: String?) -> Bool {
        if ipMatches(ip) { return true }
        guard let country else { return false }
        return countries.contains(country)
    }
}

// MARK: - Processes

enum Procs {
    /// PIDs of processes running from the given app bundles, plus all their descendants.
    static func find(apps: [String]) -> [pid_t] {
        guard !apps.isEmpty else { return [] }
        let me = getpid()
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 128)
        let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard n > 0 else { return [] }

        let prefixes = apps.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        var children: [pid_t: [pid_t]] = [:]
        var roots: [pid_t] = []
        var buf = [CChar](repeating: 0, count: 4096)

        for pid in pids.prefix(Int(n)) where pid > 0 && pid != me {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { continue }
            children[pid_t(info.pbi_ppid), default: []].append(pid)
            if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 {
                let path = String(cString: buf)
                if prefixes.contains(where: { path.hasPrefix($0) }) { roots.append(pid) }
            }
        }

        var result = Set<pid_t>()
        var queue = roots
        while let p = queue.popLast() {
            guard p != me, result.insert(p).inserted else { continue }
            queue.append(contentsOf: children[p] ?? [])
        }
        return Array(result)
    }
}

// MARK: - IP lookup

enum PublicIP {
    static let services = [
        "https://api.ipify.org",
        "https://ipv4.icanhazip.com",
        "https://checkip.amazonaws.com",
    ]
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 2
        c.timeoutIntervalForResource = 3
        c.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        c.connectionProxyDictionary = [:]
        return URLSession(configuration: c)
    }()

    /// Blocking GET returning the body as trimmed text. Call off the main thread.
    static func get(_ url: String) -> String? {
        guard let u = URL(string: url) else { return nil }
        let sem = DispatchSemaphore(value: 0)
        var result: String?
        session.dataTask(with: u) { data, resp, _ in
            if let data, (resp as? HTTPURLResponse)?.statusCode == 200 {
                result = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            sem.signal()
        }.resume()
        sem.wait()
        return result
    }

    /// Current public IPv4. Blocking; call off the main thread.
    static func fetch() -> String? {
        for s in services {
            if let ip = get(s), isIPv4(ip) { return ip }
        }
        return nil
    }

    // Country per IP, looked up once and cached for an hour (keeps us far below free-tier limits).
    // Only touched from the single in-flight check, so no locking needed.
    static var countryCache: [String: (code: String, at: Date)] = [:]

    /// ISO country code ("DE") for an IP, or nil if no service answered. Blocking.
    static func country(for ip: String) -> String? {
        if let hit = countryCache[ip], Date().timeIntervalSince(hit.at) < 3600 { return hit.code }
        var code: String?
        if let c = get("https://ipinfo.io/\(ip)/country"), isCountryCode(c) {
            code = c
        } else if let json = get("https://api.country.is/\(ip)"),
                  let data = json.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let c = obj["country"] as? String, isCountryCode(c) {
            code = c
        }
        if let code { countryCache[ip] = (code, Date()) }
        return code
    }

    static func isCountryCode(_ s: String) -> Bool {
        s.count == 2 && s.allSatisfy { $0.isASCII && $0.isUppercase }
    }

    static func countryName(_ code: String) -> String {
        Locale.current.localizedString(forRegionCode: code) ?? code
    }

    static func flag(_ code: String) -> String {
        code.unicodeScalars.compactMap { UnicodeScalar(127397 + $0.value) }.map(String.init).joined()
    }

    static func isIPv4(_ s: String) -> Bool {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { UInt8($0) != nil }
    }

    /// Accepts "1.2.3.4" or a prefix ending in a dot, like "1.2.3." or "1.2.".
    static func isValidRule(_ s: String) -> Bool {
        if isIPv4(s) { return true }
        guard s.hasSuffix(".") else { return false }
        let parts = s.dropLast().split(separator: ".", omittingEmptySubsequences: false)
        return (1...3).contains(parts.count) && parts.allSatisfy { UInt8($0) != nil }
    }
}

// MARK: - Login item

enum LoginItem {
    static let label = "local.vpn-pause.app"
    static let plist = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents/\(label).plist")

    static var isEnabled: Bool { FileManager.default.fileExists(atPath: plist.path) }

    static func enable() {
        guard let exe = Bundle.main.executablePath else { return }
        let dict: [String: Any] = [
            "Label": label,
            "ProgramArguments": [exe],
            "RunAtLoad": true,
            "ProcessType": "Interactive",
        ]
        try? FileManager.default.createDirectory(at: plist.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        (dict as NSDictionary).write(to: plist, atomically: true)
    }

    static func disable() { try? FileManager.default.removeItem(at: plist) }
}

// MARK: - App

enum State { case idle, ok, checking, frozen, killed }

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var settings = Settings.load()
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let menu = NSMenu()
    let pathMonitor = NWPathMonitor()

    var state: State = .idle
    var lastIP: String?
    var lastCountry: String?
    var frozen = Set<pid_t>()
    var frozenSince: Date?
    var checkInFlight = false
    var timer: Timer?
    var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ note: Notification) {
        // Logout, `kill`, Ctrl+C: quit cleanly so paused apps get resumed.
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { NSApp.terminate(nil) }
            src.resume()
            signalSources.append(src)
        }

        // If a previous run crashed while apps were paused, let them go.
        for pid in Procs.find(apps: settings.apps) { kill(pid, SIGCONT) }

        // Keep the login item pointing at wherever the app lives now.
        if LoginItem.isEnabled { LoginItem.enable() }

        menu.delegate = self
        statusItem.menu = menu
        updateIcon()

        pathMonitor.pathUpdateHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.networkChanged() }
        }
        pathMonitor.start(queue: .global(qos: .userInitiated))

        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.check() }
        check()

        if !settings.hasRules {
            notify("Connect your VPN, then click the menu bar icon → Allow current IP.")
        }
    }

    func applicationWillTerminate(_ note: Notification) { unfreeze() }

    var isActive: Bool { settings.enabled && settings.hasRules && !settings.apps.isEmpty }

    // MARK: Monitoring

    func networkChanged() {
        // Pause first, then confirm the IP. If it's still fine, apps resume within a second.
        guard isActive, state == .ok else { return }
        freeze()
        state = .checking
        updateIcon()
        check()
    }

    func check() {
        if !isActive && state != .idle { unfreeze(); state = .idle; updateIcon() }
        if isActive && state == .killed { quitApps() }   // keep closing anything reopened while the VPN is down
        // Always look up the IP, even before setup, so the menu can offer "Allow current IP".
        guard !checkInFlight else { return }
        checkInFlight = true
        DispatchQueue.global(qos: .userInitiated).async {
            let ip = PublicIP.fetch()
            // Country is looked up once per new IP (cached), so this adds no load on steady checks.
            let country = ip.flatMap { PublicIP.country(for: $0) }
            DispatchQueue.main.async {
                self.checkInFlight = false
                self.handle(ip: ip, country: country)
            }
        }
    }

    func handle(ip: String?, country: String?) {
        lastIP = ip
        lastCountry = country
        guard isActive else { return }
        if settings.isAllowed(ip, country: country) {
            let wasBad = state == .frozen || state == .killed
            if state != .ok && state != .idle || !frozen.isEmpty { unfreeze() }
            if wasBad { notify("VPN is back (\(ip!)). Apps resumed.") }
            state = .ok
            frozenSince = nil
        } else {
            let place = country.map { " (\(PublicIP.countryName($0)))" } ?? ""
            let reason = ip.map { "IP \($0)\(place) is not allowed" } ?? "No internet / IP unknown"
            if state == .ok || state == .checking || state == .idle {
                state = .frozen
                frozenSince = Date()
                notify("\(reason). Apps paused.")
            }
            if state == .frozen {
                freeze()
                if settings.killAfter > 0, let since = frozenSince,
                   Date().timeIntervalSince(since) >= Double(settings.killAfter) {
                    notify("VPN still down. Quitting apps.")
                    quitApps()
                    state = .killed
                }
            }
        }
        updateIcon()
    }

    func freeze() {
        for pid in Procs.find(apps: settings.apps) where kill(pid, SIGSTOP) == 0 {
            frozen.insert(pid)
        }
    }

    func unfreeze() {
        for pid in frozen.union(Procs.find(apps: settings.apps)) { kill(pid, SIGCONT) }
        frozen.removeAll()
    }

    func quitApps() {
        let pids = Procs.find(apps: settings.apps)
        guard !pids.isEmpty else { return }
        for pid in pids { kill(pid, SIGCONT) }
        for pid in pids {
            if let app = NSRunningApplication(processIdentifier: pid) { app.terminate() }
            else { kill(pid, SIGTERM) }
        }
        frozen.removeAll()
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            for pid in pids { kill(pid, SIGKILL) }
        }
    }

    func notify(_ text: String) {
        guard settings.notify else { return }
        let escaped = text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "display notification \"\(escaped)\" with title \"VPN Pause\""]
        try? p.run()
    }

    // MARK: UI

    func updateIcon() {
        let (symbol, tip): (String, String)
        switch state {
        case _ where !settings.enabled: (symbol, tip) = ("shield.slash", "Protection off")
        case _ where !settings.hasRules: (symbol, tip) = ("shield", "Not set up")
        case .ok: (symbol, tip) = ("lock.shield.fill", "Protected")
        case .checking: (symbol, tip) = ("shield.lefthalf.filled", "Checking…")
        case .frozen: (symbol, tip) = ("pause.circle.fill", "Apps paused")
        case .killed: (symbol, tip) = ("xmark.octagon.fill", "Apps closed")
        case .idle: (symbol, tip) = ("shield", "Idle")
        }
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        img?.isTemplate = true
        statusItem.button?.image = img
        statusItem.button?.toolTip = "VPN Pause: \(tip)"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        menu.addItem(disabled(statusLine()))
        let where_ = lastCountry.map { "  \(PublicIP.flag($0)) \(PublicIP.countryName($0))" } ?? ""
        menu.addItem(disabled("Public IP: \(lastIP ?? "unknown")\(where_)"))
        menu.addItem(.separator())

        // Apps
        menu.addItem(header("Protected apps"))
        if settings.apps.isEmpty { menu.addItem(disabled("   None yet")) }
        for path in settings.apps {
            let item = NSMenuItem(title: FileManager.default.displayName(atPath: path)
                                    .replacingOccurrences(of: ".app", with: ""),
                                  action: nil, keyEquivalent: "")
            let icon = NSWorkspace.shared.icon(forFile: path)
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
            let sub = NSMenu()
            sub.addItem(action("Remove", #selector(removeApp(_:)), path))
            item.submenu = sub
            menu.addItem(item)
        }
        menu.addItem(action("Add Application…", #selector(addApp), nil))
        menu.addItem(.separator())

        // Allowed IPs
        menu.addItem(header("Allowed VPN IPs"))
        if settings.allowed.isEmpty { menu.addItem(disabled("   None")) }
        for rule in settings.allowed {
            let item = NSMenuItem(title: rule.hasSuffix(".") ? "\(rule)*" : rule, action: nil, keyEquivalent: "")
            let sub = NSMenu()
            sub.addItem(action("Remove", #selector(removeIP(_:)), rule))
            item.submenu = sub
            menu.addItem(item)
        }
        if let ip = lastIP {
            if !settings.ipMatches(ip) {
                menu.addItem(action("Allow current IP (\(ip))", #selector(allowCurrent), nil))
            }
        } else {
            menu.addItem(disabled("Allow current IP (looking it up…)"))
        }
        menu.addItem(action("Add IP or range…", #selector(addIP), nil))
        menu.addItem(.separator())

        // Allowed countries
        menu.addItem(header("Allowed countries (any IP there)"))
        if settings.countries.isEmpty { menu.addItem(disabled("   None")) }
        for code in settings.countries {
            let item = NSMenuItem(title: "\(PublicIP.flag(code)) \(PublicIP.countryName(code)) (\(code))",
                                  action: nil, keyEquivalent: "")
            let sub = NSMenu()
            sub.addItem(action("Remove", #selector(removeCountry(_:)), code))
            item.submenu = sub
            menu.addItem(item)
        }
        if let c = lastCountry, !settings.countries.contains(c) {
            menu.addItem(action("Allow current country (\(PublicIP.flag(c)) \(PublicIP.countryName(c)))",
                                #selector(allowCurrentCountry), nil))
        }
        menu.addItem(action("Add country…", #selector(addCountry), nil))
        menu.addItem(.separator())

        // Options
        let enabled = action("Protection on", #selector(toggleEnabled), nil)
        enabled.state = settings.enabled ? .on : .off
        menu.addItem(enabled)

        let killItem = NSMenuItem(title: "If VPN stays down", action: nil, keyEquivalent: "")
        let killMenu = NSMenu()
        for (label, secs) in [("Keep apps paused", 0), ("Quit apps after 30 s", 30),
                              ("Quit apps after 1 min", 60), ("Quit apps after 5 min", 300)] {
            let i = action(label, #selector(setKillAfter(_:)), secs)
            i.state = settings.killAfter == secs ? .on : .off
            killMenu.addItem(i)
        }
        killItem.submenu = killMenu
        menu.addItem(killItem)

        let notifyItem = action("Notifications", #selector(toggleNotify), nil)
        notifyItem.state = settings.notify ? .on : .off
        menu.addItem(notifyItem)

        let login = action("Launch at login", #selector(toggleLogin), nil)
        login.state = LoginItem.isEnabled ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())
        menu.addItem(action("Resume all apps now", #selector(resumeNow), nil))
        menu.addItem(action("Quit VPN Pause", #selector(quit), nil, key: "q"))
    }

    func statusLine() -> String {
        if !settings.enabled { return "Protection is off" }
        if !settings.hasRules { return "Not set up: allow your VPN IP below" }
        if settings.apps.isEmpty { return "No apps added yet" }
        switch state {
        case .ok: return "✅ VPN OK, apps running"
        case .checking: return "⏳ Network changed, checking…"
        case .frozen: return "⏸ VPN down, apps paused"
        case .killed: return "⛔ VPN down, apps closed"
        case .idle: return "Starting…"
        }
    }

    func disabled(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    func header(_ title: String) -> NSMenuItem {
        let i = disabled(title)
        i.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.boldSystemFont(ofSize: NSFont.smallSystemFontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        return i
    }

    func action(_ title: String, _ sel: Selector, _ obj: Any?, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        i.target = self
        i.representedObject = obj
        return i
    }

    func changed() {
        settings.save()
        updateIcon()
        check()
    }

    // MARK: Actions

    @objc func addApp() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = "Choose apps to pause when the VPN drops"
        panel.prompt = "Add"
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK else { return }
        let me = Bundle.main.bundlePath
        for url in panel.urls where url.path != me && !settings.apps.contains(url.path) {
            settings.apps.append(url.path)
        }
        if state == .frozen { freeze() }
        changed()
    }

    @objc func removeApp(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        for pid in Procs.find(apps: [path]) { kill(pid, SIGCONT); frozen.remove(pid) }
        settings.apps.removeAll { $0 == path }
        changed()
    }

    @objc func allowCurrent() {
        guard let ip = lastIP else { return }
        settings.allowed.append(ip)
        changed()
    }

    @objc func addIP() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Allow a VPN IP"
        alert.informativeText = "Exact address like 203.0.113.7, or a range ending with a dot like 203.0.113. to allow every address that starts with it."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "203.0.113.7"
        alert.accessoryView = field
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let rule = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard PublicIP.isValidRule(rule) else {
            let bad = NSAlert()
            bad.messageText = "“\(rule)” isn't a valid IPv4 address or range."
            bad.runModal()
            return
        }
        if !settings.allowed.contains(rule) { settings.allowed.append(rule) }
        changed()
    }

    @objc func allowCurrentCountry() {
        guard let c = lastCountry, !settings.countries.contains(c) else { return }
        settings.countries.append(c)
        changed()
    }

    @objc func addCountry() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Allow a country"
        alert.informativeText = "Two-letter country code, e.g. DE for Germany, NL for the Netherlands, US for the United States. Any IP located in that country will be allowed."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        field.placeholderString = "DE"
        alert.accessoryView = field
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let code = field.stringValue.trimmingCharacters(in: .whitespaces).uppercased()
        guard PublicIP.isCountryCode(code), Locale.current.localizedString(forRegionCode: code) != nil else {
            let bad = NSAlert()
            bad.messageText = "“\(code)” isn't a known two-letter country code."
            bad.runModal()
            return
        }
        if !settings.countries.contains(code) { settings.countries.append(code) }
        changed()
    }

    @objc func removeCountry(_ sender: NSMenuItem) {
        guard let code = sender.representedObject as? String else { return }
        settings.countries.removeAll { $0 == code }
        changed()
    }

    @objc func removeIP(_ sender: NSMenuItem) {
        guard let rule = sender.representedObject as? String else { return }
        settings.allowed.removeAll { $0 == rule }
        changed()
    }

    @objc func toggleEnabled() {
        settings.enabled.toggle()
        if !settings.enabled { unfreeze(); state = .idle } else { state = .ok }
        changed()
    }

    @objc func setKillAfter(_ sender: NSMenuItem) {
        settings.killAfter = sender.representedObject as? Int ?? 0
        changed()
    }

    @objc func toggleNotify() {
        settings.notify.toggle()
        settings.save()
    }

    @objc func toggleLogin() {
        if LoginItem.isEnabled { LoginItem.disable() } else { LoginItem.enable() }
    }

    @objc func resumeNow() {
        // Emergency override: resume and switch protection off until turned back on.
        settings.enabled = false
        unfreeze()
        state = .idle
        changed()
    }

    @objc func quit() { NSApp.terminate(nil) }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
