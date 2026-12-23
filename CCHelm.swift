// CCHelm: menu bar list of live Claude Code sessions; a click raises the session's window.
// Build: ./build.sh (see README.md)
import AppKit
import ApplicationServices
import ServiceManagement
import UserNotifications

// MARK: - Data

struct Session { let pid: Int32; let id, cwd, name, status, waitingFor, tty, host: String }

let home = FileManager.default.homeDirectoryForCurrentUser.path

/// Runs `/usr/bin/env <args>`; stdout only. A login-item app has no shell PATH, so set one.
func sh(_ args: [String]) -> Data {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = args
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
    p.environment = env
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return Data() }
    let d = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return d
}

struct Proc { let ppid: Int32; let tty, comm: String }

func processTable() -> [Int32: Proc] {
    var t: [Int32: Proc] = [:]
    for line in String(decoding: sh(["ps", "-axo", "pid=,ppid=,tty=,comm="]), as: UTF8.self).split(separator: "\n") {
        // comm may contain spaces, so split into at most 4 fields
        let f = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
        guard f.count == 4, let pid = Int32(f[0]), let ppid = Int32(f[1]) else { continue }
        t[pid] = Proc(ppid: ppid, tty: String(f[2]), comm: String(f[3]))
    }
    return t
}

func hostOf(pid: Int32, tty: String, _ table: [Int32: Proc]) -> String {
    var p = pid
    while p > 1, let e = table[p] {
        if e.comm.contains("/Visual Studio Code.app/") { return tty == "??" ? "vscode-panel" : "vscode-term" }
        if e.comm.contains("/Terminal.app/") { return "terminal" }
        p = e.ppid
    }
    return "other"
}

func loadSessions() -> [Session] {
    guard let arr = (try? JSONSerialization.jsonObject(with: sh(["claude", "agents", "--json"]))) as? [[String: Any]] else { return [] }
    let table = processTable()
    return arr.compactMap { o in
        guard let n = o["pid"] as? Int else { return nil }
        let pid = Int32(n)
        let tty = table[pid]?.tty ?? "??"
        func s(_ k: String) -> String { o[k] as? String ?? "" }
        return Session(pid: pid, id: s("sessionId"), cwd: s("cwd"), name: s("name"), status: s("status"),
                       waitingFor: s("waitingFor"), tty: tty, host: hostOf(pid: pid, tty: tty, table))
    }
}

func folderName(_ path: String) -> String { (path as NSString).lastPathComponent }

struct Group { let title: String; let window: String?; let sessions: [Session] }

func statusRank(_ s: Session) -> Int { ["waiting": 0, "busy": 1][s.status] ?? 2 }

/// Waiting first, then busy, then idle; otherwise keeps the input order.
func byStatus(_ ss: [Session]) -> [Session] {
    ss.enumerated().sorted { (statusRank($0.element), $0.offset) < (statusRank($1.element), $1.offset) }.map(\.element)
}

/// VS Code sessions by the window that holds them (by cwd when none does): groups with a waiting
/// session first, then by title. Terminal and Other come last.
func groups(_ ss: [Session], wins: [VSWin]) -> [Group] {
    var byKey: [String: (title: String, window: String?, sessions: [Session])] = [:]
    for s in ss where s.host.hasPrefix("vscode") {
        let w = windowLabel(for: s.cwd, in: wins)
        let key = w.map { "win:" + $0 } ?? "cwd:" + s.cwd
        byKey[key, default: (w ?? folderName(s.cwd), w, [])].sessions.append(s)
    }
    func waits(_ g: [Session]) -> Bool { g.contains { $0.status == "waiting" } }
    var out = byKey.values
        .sorted { a, b in
            if waits(a.sessions) != waits(b.sessions) { return waits(a.sessions) }
            return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
        }
        .map { Group(title: $0.title, window: $0.window, sessions: byStatus($0.sessions)) }
    let term = ss.filter { $0.host == "terminal" }, other = ss.filter { $0.host == "other" }
    if !term.isEmpty { out.append(Group(title: "Terminal", window: nil, sessions: byStatus(term))) }
    if !other.isEmpty { out.append(Group(title: "Other", window: nil, sessions: byStatus(other))) }
    return out
}

func displayName(_ s: Session) -> String { s.name.isEmpty ? "\(folderName(s.cwd)) · \(s.id.prefix(8))" : s.name }

func waitText(_ seconds: TimeInterval) -> String {
    let m = Int(seconds) / 60
    return m < 1 ? "<1m" : m < 60 ? "\(m)m" : "\(m / 60)h \(m % 60)m"
}

// MARK: - VS Code windows

struct VSWin { let label: String; let roots: [String] }

func resolved(_ p: String) -> String { URL(fileURLWithPath: p).standardizedFileURL.resolvingSymlinksInPath().path }

func vscodeState() -> (wins: [VSWin], profiles: Set<String>) {
    let url = URL(fileURLWithPath: home + "/Library/Application Support/Code/User/globalStorage/storage.json")
    guard let d = try? Data(contentsOf: url),
          let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return ([], []) }
    let profiles = Set(((j["userDataProfiles"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String })
    let ws = j["windowsState"] as? [String: Any] ?? [:]
    var entries = (ws["openedWindows"] as? [[String: Any]]) ?? []
    if let last = ws["lastActiveWindow"] as? [String: Any] { entries.append(last) }
    var wins: [VSWin] = []
    for e in entries {
        if let f = e["folder"] as? String, let u = URL(string: f), u.isFileURL {
            let p = resolved(u.path)
            wins.append(VSWin(label: folderName(p), roots: [p]))
        } else if let wi = e["workspaceIdentifier"] as? [String: Any], let c = wi["configURIPath"] as? String,
                  let u = URL(string: c), u.isFileURL, let wd = try? Data(contentsOf: u),
                  let wj = (try? JSONSerialization.jsonObject(with: wd, options: .json5Allowed)) as? [String: Any] {
            let base = u.deletingLastPathComponent()
            let roots = ((wj["folders"] as? [[String: Any]]) ?? []).compactMap { f -> String? in
                if let p = f["path"] as? String { return URL(fileURLWithPath: p, relativeTo: base).standardizedFileURL.resolvingSymlinksInPath().path }
                if let s = f["uri"] as? String, let fu = URL(string: s), fu.isFileURL { return resolved(fu.path) }
                return nil
            }
            wins.append(VSWin(label: (u.lastPathComponent as NSString).deletingPathExtension + " (Workspace)", roots: roots))
        }
    }
    return (wins, profiles)
}

/// The label of the one window whose deepest root holds cwd; nil if none or a tie.
func windowLabel(for cwd: String, in wins: [VSWin]) -> String? {
    let c = resolved(cwd)
    var score: [String: Int] = [:]
    for w in wins {
        for r in w.roots where c == r || c.hasPrefix(r + "/") { score[w.label] = max(score[w.label] ?? 0, r.count) }
    }
    guard let top = score.values.max() else { return nil }
    let winners = score.filter { $0.value == top }
    return winners.count == 1 ? winners.first!.key : nil
}

/// `file — folder — profile` → `folder`.
func titleLabel(_ t: String, _ profiles: Set<String>) -> String {
    var parts = t.components(separatedBy: " — ")
    if parts.count > 1, profiles.contains(parts.last!) { parts.removeLast() }
    return parts.last ?? t
}

func ax(_ e: AXUIElement, _ a: String) -> AnyObject? {
    var v: AnyObject?
    return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
}

struct Target { let app: NSRunningApplication; let appEl: AXUIElement; let win: AXUIElement; let title: String }

func vscodeWindow(for cwd: String, note: (String) -> Void) -> Target? {
    let st = vscodeState()
    guard let label = windowLabel(for: cwd, in: st.wins) else {
        note("no single window in storage.json holds \(cwd) (windows: \(st.wins.map(\.label)))"); return nil
    }
    return vscodeWindow(label: label, profiles: st.profiles, note: note)
}

func vscodeWindow(label: String, profiles: Set<String>, note: (String) -> Void) -> Target? {
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.microsoft.VSCode").first else {
        note("VS Code not running"); return nil
    }
    let appEl = AXUIElementCreateApplication(app.processIdentifier)
    guard let wins = ax(appEl, kAXWindowsAttribute) as? [AXUIElement] else {
        note("AX windows unreadable (trusted=\(AXIsProcessTrusted()))"); return nil
    }
    let titled = wins.map { ($0, ax($0, kAXTitleAttribute) as? String ?? "") }
    let hits = titled.filter { titleLabel($0.1, profiles) == label }
    guard hits.count == 1 else {
        note("\(hits.count) windows titled '\(label)'; titles: \(titled.map(\.1))"); return nil
    }
    return Target(app: app, appEl: appEl, win: hits[0].0, title: hits[0].1)
}

// MARK: - Click

func log(_ msg: String) {
    let url = URL(fileURLWithPath: home + "/Library/Logs/CCHelm.log")
    let line = Data("\(ISO8601DateFormatter().string(from: Date())) \(msg)\n".utf8)
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line); try? h.close() }
    else { try? line.write(to: url) }
}

func terminalScript(tty: String) -> String {
    """
    if application "Terminal" is running then
      tell application "Terminal"
        repeat with w in windows
          repeat with t in tabs of w
            if tty of t is "/dev/\(tty)" then
              set selected of t to true
              set index of w to 1
              activate
              return true
            end if
          end repeat
        end repeat
      end tell
    end if
    return false
    """
}

func jump(_ s: Session) {
    log("click \(s.name) host=\(s.host) cwd=\(s.cwd)")
    switch s.host {
    case "terminal":
        var err: NSDictionary?
        let r = NSAppleScript(source: terminalScript(tty: s.tty))?.executeAndReturnError(&err)
        if r?.booleanValue != true { log("terminal tab \(s.tty) not selected \(err ?? [:])"); NSSound.beep() }
    case "vscode-panel", "vscode-term":
        guard let t = vscodeWindow(for: s.cwd, note: log) else { NSSound.beep(); return }
        raise(t) {
            guard s.host == "vscode-panel" else { return }
            // the URI goes to VS Code's last-focused window, so it is sent only once the raised window has focus
            guard kill(s.pid, 0) == 0 else { log("session pid \(s.pid) gone"); NSSound.beep(); return }
            var c = URLComponents(string: "vscode://anthropic.claude-code/open")!
            c.queryItems = [URLQueryItem(name: "session", value: s.id)]
            if !NSWorkspace.shared.open(c.url!) { log("open \(c.url!) failed"); NSSound.beep() }
        }
    default:
        NSSound.beep()
    }
}

/// Header click: raise the group's window, no tab selection.
func jump(window label: String) {
    log("click window \(label)")
    guard let t = vscodeWindow(label: label, profiles: vscodeState().profiles, note: log) else { NSSound.beep(); return }
    raise(t) {}
}

/// Raises the window, then runs `then` once it is confirmed focused (beeps if it never is).
func raise(_ t: Target, then: @escaping () -> Void) {
    AXUIElementSetAttributeValue(t.win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
    AXUIElementPerformAction(t.win, kAXRaiseAction as CFString)
    AXUIElementSetAttributeValue(t.win, kAXMainAttribute as CFString, kCFBooleanTrue)
    AXUIElementSetAttributeValue(t.appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    if #available(macOS 14, *) { t.app.activate() } else { t.app.activate(options: .activateIgnoringOtherApps) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { confirmFocus(t, tries: 30, then: then) }
}

func confirmFocus(_ t: Target, tries: Int, then: @escaping () -> Void) {
    let front = NSWorkspace.shared.frontmostApplication
    let focused = ax(t.appEl, kAXFocusedWindowAttribute)
    if !t.app.isTerminated, front?.processIdentifier == t.app.processIdentifier,
       let f = focused, CFEqual(f, t.win) {
        then(); return
    }
    if tries <= 0 {
        let ft = focused.flatMap { ax($0 as! AXUIElement, kAXTitleAttribute) as? String } ?? "-"
        log("focus not confirmed: frontmost=\(front?.bundleIdentifier ?? "-") focused='\(ft)' want='\(t.title)'")
        NSSound.beep(); return
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { confirmFocus(t, tries: tries - 1, then: then) }
}

// MARK: - Icon drawing

// Palette: paper, ink, vermilion.
func hex(_ v: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(v >> 16 & 0xFF) / 255, green: CGFloat(v >> 8 & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: a)
}
let paper = hex(0xF2EBDD), ink = hex(0x17140F), vermilion = hex(0xB8321B)
/// Waiting count: vermilion, lightened on a dark menu bar (#B8321B there is only 2.8:1).
let countColor = NSColor(name: nil) { a in a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? hex(0xF07A5F) : vermilion }
/// A steering wheel from plain paths, centred on `c` with outer radius `R`: rim, hub, and spokes to
/// 9, 3 and 6 o'clock. Not the SF Symbol: Apple's license bars symbols from app icons and logos.
func drawWheel(center c: NSPoint, radius R: CGFloat, color: NSColor) {
    let rimWidth = R * 0.22, hub = R * 0.32, spoke = R * 0.24, reach = R - rimWidth / 2
    color.setFill()
    let rim = NSBezierPath(ovalIn: NSRect(x: c.x - R, y: c.y - R, width: 2 * R, height: 2 * R))
    let r2 = R - rimWidth
    rim.append(NSBezierPath(ovalIn: NSRect(x: c.x - r2, y: c.y - r2, width: 2 * r2, height: 2 * r2)))
    rim.windingRule = .evenOdd
    rim.fill()
    NSBezierPath(ovalIn: NSRect(x: c.x - hub, y: c.y - hub, width: 2 * hub, height: 2 * hub)).fill()
    NSBezierPath(rect: NSRect(x: c.x - reach, y: c.y - spoke / 2, width: 2 * reach, height: spoke)).fill()
    NSBezierPath(rect: NSRect(x: c.x - spoke / 2, y: c.y - reach, width: spoke, height: reach)).fill()
}

/// Menu bar icon: the flat wheel as a template, so the system draws it dark or light to match the bar.
func menuBarIcon() -> NSImage {
    let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { r in drawWheel(center: NSPoint(x: r.midX, y: r.midY), radius: 7, color: .black); return true }
    img.isTemplate = true
    img.accessibilityDescription = "Claude sessions"
    return img
}

/// App icon, sticker style, on a 1024 grid: hard ink offset shadow, ink border, paper panel,
/// halftone fading up from the bottom, the ink wheel, and a tilted vermilion hanko stamp with 舵 (helm).
func drawAppIcon() {
    let body = NSRect(x: 86, y: 114, width: 824, height: 824), radius: CGFloat = 180, border: CGFloat = 40
    func panel(_ r: NSRect, inset: CGFloat = 0) -> NSBezierPath {
        NSBezierPath(roundedRect: r.insetBy(dx: inset, dy: inset), xRadius: radius - inset, yRadius: radius - inset)
    }
    ink.setFill()
    panel(body.offsetBy(dx: 26, dy: -26)).fill()
    panel(body).fill()
    paper.setFill()
    panel(body, inset: border).fill()

    NSGraphicsContext.saveGraphicsState()
    panel(body, inset: border).addClip()
    hex(0x17140F, 0.16).setFill()
    let step: CGFloat = 30
    for row in 0..<12 {
        let y = body.minY + 20 + CGFloat(row) * step, d = 18 * (1 - CGFloat(row) / 12)
        for col in 0...Int(body.width / step) {
            let x = body.minX + CGFloat(col) * step + (row.isMultiple(of: 2) ? 0 : step / 2)
            NSBezierPath(ovalIn: NSRect(x: x - d / 2, y: y - d / 2, width: d, height: d)).fill()
        }
    }
    NSGraphicsContext.restoreGraphicsState()

    let c = NSPoint(x: body.midX - 30, y: body.midY + 30)
    drawWheel(center: c, radius: 260, color: ink)

    NSGraphicsContext.saveGraphicsState()
    let t = NSAffineTransform()
    t.translateX(by: body.maxX - 190, yBy: body.minY + 190)
    t.rotate(byRadians: -0.14)
    t.concat()
    let stamp = NSRect(x: -125, y: -125, width: 250, height: 250)
    vermilion.setFill()
    NSBezierPath(roundedRect: stamp, xRadius: 34, yRadius: 34).fill()
    paper.setStroke()
    let rim = NSBezierPath(roundedRect: stamp.insetBy(dx: 18, dy: 18), xRadius: 22, yRadius: 22)
    rim.lineWidth = 10
    rim.stroke()
    let font = NSFont(name: "HiraginoSans-W8", size: 150) ?? .boldSystemFont(ofSize: 150)
    let glyph = NSAttributedString(string: "舵", attributes: [.font: font, .foregroundColor: paper])
    let line = CTLineCreateWithAttributedString(glyph)
    let gb = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    let cg = NSGraphicsContext.current!.cgContext
    cg.textPosition = CGPoint(x: -gb.midX, y: -gb.midY)
    CTLineDraw(line, cg)
    NSGraphicsContext.restoreGraphicsState()
}

func makeIconset(_ dir: String) {
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    func bitmap(_ px: Int) -> NSBitmapImageRep {
        NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    }
    let master = bitmap(1024)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: master)
    drawAppIcon()
    NSGraphicsContext.restoreGraphicsState()
    for pt in [16, 32, 128, 256, 512] { for scale in [1, 2] {
        let px = pt * scale, rep = bitmap(px)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        master.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
        NSGraphicsContext.restoreGraphicsState()
        let name = scale == 1 ? "icon_\(pt)x\(pt).png" : "icon_\(pt)x\(pt)@2x.png"
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: dir + "/" + name))
    } }
}

// MARK: - Menu rows

/// `waited`: seconds since the app first saw this session waiting.
func rowTitle(_ s: Session, waited: TimeInterval? = nil) -> (plain: String, styled: NSAttributedString?) {
    let mark = ["busy": "●", "waiting": "◆"][s.status] ?? "○"
    var suffix = s.status == "waiting" ? "  ← " + (s.waitingFor.isEmpty ? "waiting" : s.waitingFor) : ""
    if s.status == "waiting", let w = waited { suffix += " · " + waitText(w) }
    let name = displayName(s)
    let body: String
    switch s.host {
    case "vscode-term": body = "\(name)  (terminal)"
    case "vscode-panel": body = name
    default: body = "\(name)  —  \(folderName(s.cwd))"
    }
    let plain = "\(mark)  \(body)\(suffix)"
    let color: NSColor? = s.status == "busy" ? .systemGreen : s.status == "waiting" ? .systemOrange : nil
    guard let color else { return (plain, nil) }
    let a = NSMutableAttributedString(string: plain, attributes: [.font: NSFont.menuFont(ofSize: 0)])
    a.addAttribute(.foregroundColor, value: color, range: NSRange(location: 0, length: (mark as NSString).length))
    if !suffix.isEmpty {
        let len = (suffix as NSString).length
        a.addAttribute(.foregroundColor, value: color, range: NSRange(location: (plain as NSString).length - len, length: len))
    }
    return (plain, a)
}

/// Group header band; with an action it highlights on hover and runs the action on click.
final class HeaderView: NSView {
    let box: NSBox
    var action: (() -> Void)?
    init(frame: NSRect, box: NSBox) { self.box = box; super.init(frame: frame) }
    required init?(coder: NSCoder) { nil }
    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        if action != nil {
            addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect, .enabledDuringMouseDrag], owner: self))
        }
        super.updateTrackingAreas()
    }
    func shade(_ a: CGFloat) { box.fillColor = NSColor.labelColor.withAlphaComponent(a) }
    override func mouseEntered(with e: NSEvent) { shade(0.16) }
    override func mouseExited(with e: NSEvent) { shade(0.08) }
    override func mouseUp(with e: NSEvent) {
        guard let action else { return }
        enclosingMenuItem?.menu?.cancelTracking()
        DispatchQueue.main.async(execute: action)
    }
}

func headerItem(_ title: String, action: (() -> Void)? = nil) -> NSMenuItem {
    let tf = NSTextField(labelWithString: title)
    tf.font = .systemFont(ofSize: 12, weight: .semibold)
    tf.sizeToFit()
    let width = max(260, tf.frame.width + 28)  // a custom view sets the menu's minimum width, so fit long titles
    let box = NSBox(frame: NSRect(x: 0, y: 0, width: width, height: 24).insetBy(dx: 5, dy: 2))
    let v = HeaderView(frame: NSRect(x: 0, y: 0, width: width, height: 24), box: box)
    v.action = action
    v.autoresizingMask = [.width]
    box.boxType = .custom
    box.borderWidth = 0
    box.cornerRadius = 4
    box.fillColor = NSColor.labelColor.withAlphaComponent(0.08)
    box.autoresizingMask = [.width, .height]
    tf.frame.origin = NSPoint(x: 14, y: (24 - tf.frame.height) / 2)
    v.addSubview(box)
    v.addSubview(tf)
    let item = NSMenuItem()
    item.view = v
    return item
}

// MARK: - App

let hostName = ["vscode-panel": "VS Code panel", "vscode-term": "VS Code terminal", "terminal": "Terminal.app", "other": "Other host"]

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    var item: NSStatusItem!
    var lastStatus: [String: String]?  // nil until the first poll, which only records state
    var timer: Timer?
    var waitingSince: [String: Date] = [:]  // first poll that saw each session waiting
    var requested = 0, applied = 0  // refresh generations; an older snapshot never overwrites a newer one

    func applicationDidFinishLaunching(_ n: Notification) {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
        let nc = UNUserNotificationCenter.current()
        nc.delegate = self
        nc.requestAuthorization(options: [.alert, .sound]) { _, _ in }

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let b = item.button {
            b.image = menuBarIcon()
            b.imagePosition = .imageLeft
            b.toolTip = "Claude sessions"
        }
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu

        poll()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.poll() }
    }

    func poll() {
        requested += 1
        let g = requested
        DispatchQueue.global(qos: .utility).async {
            let ss = loadSessions()
            DispatchQueue.main.async { if g > self.applied { self.applied = g; self.update(ss) } }
        }
    }

    func update(_ ss: [Session]) {
        let waiting = ss.filter { $0.status == "waiting" }.count
        if let b = item.button {
            b.attributedTitle = NSAttributedString(string: waiting == 0 ? "" : " \(waiting)",
                                                   attributes: [.foregroundColor: countColor, .font: NSFont.menuBarFont(ofSize: 0)])
            b.toolTip = waiting == 0 ? "Claude sessions" : "\(waiting) Claude session\(waiting == 1 ? "" : "s") waiting for you"
        }
        let now = Dictionary(ss.map { ($0.id, $0.status) }, uniquingKeysWith: { a, _ in a })
        waitingSince = waitingSince.filter { now[$0.key] == "waiting" }
        for (id, st) in now where st == "waiting" && waitingSince[id] == nil { waitingSince[id] = Date() }
        if let prev = lastStatus {
            let nc = UNUserNotificationCenter.current()
            for s in ss where s.status == "waiting" && prev[s.id] != "waiting" {
                let c = UNMutableNotificationContent()
                c.title = displayName(s)
                c.body = "\(folderName(s.cwd)) — \(s.waitingFor.isEmpty ? "waiting for you" : s.waitingFor)"
                c.sound = .default
                nc.add(UNNotificationRequest(identifier: s.id, content: c, trigger: nil))
            }
            let stopped = prev.filter { $0.value == "waiting" && now[$0.key] != "waiting" }.map(\.key)
            if !stopped.isEmpty { nc.removeDeliveredNotifications(withIdentifiers: stopped) }
        }
        lastStatus = now
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        requested += 1
        applied = requested
        let ss = loadSessions()
        update(ss)
        if !AXIsProcessTrusted() {
            let ax = NSMenuItem(title: "⚠︎ Grant Accessibility…", action: #selector(openAXSettings), keyEquivalent: "")
            ax.target = self
            menu.addItem(ax)
            menu.addItem(.separator())
        }
        for g in groups(ss, wins: vscodeState().wins) {
            menu.addItem(headerItem(g.title, action: g.window.map { w in { jump(window: w) } }))
            for s in g.sessions {
                let t = rowTitle(s, waited: waitingSince[s.id].map { -$0.timeIntervalSinceNow })
                let mi = NSMenuItem(title: t.plain, action: #selector(clicked(_:)), keyEquivalent: "")
                if let a = t.styled { mi.attributedTitle = a }
                mi.toolTip = "\(s.cwd)\n\(hostName[s.host] ?? s.host)"
                mi.indentationLevel = 1
                mi.target = self
                mi.representedObject = s
                menu.addItem(mi)
            }
        }
        if ss.isEmpty {
            let none = NSMenuItem(title: "No Claude sessions", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        menu.addItem(.separator())
        let login = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    @objc func clicked(_ sender: NSMenuItem) {
        if let s = sender.representedObject as? Session { jump(s) }
    }

    @objc func openAXSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc func toggleLogin() {
        let svc = SMAppService.mainApp
        if svc.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems(); return }
        do { if svc.status == .enabled { try svc.unregister() } else { try svc.register() } }
        catch { log("login item: \(error)"); NSSound.beep() }
    }

    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }

    func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        let id = r.notification.request.identifier
        DispatchQueue.global(qos: .userInitiated).async {
            let s = loadSessions().first { $0.id == id }
            DispatchQueue.main.async {
                if let s { jump(s) } else { NSSound.beep() }
                done()
            }
        }
    }
}

// MARK: - CLI modes

func runTests() {
    let p: Set<String> = ["Work"]
    precondition(titleLabel("a.swift — proj (Workspace) — Work", p) == "proj (Workspace)")
    precondition(titleLabel("a.swift — cc_nav", p) == "cc_nav")
    precondition(titleLabel("cc_nav — Work", p) == "cc_nav")
    let w = [VSWin(label: "ws (Workspace)", roots: ["/a"]), VSWin(label: "b", roots: ["/a/b"]),
             VSWin(label: "x", roots: ["/x"]), VSWin(label: "x2", roots: ["/x"])]
    precondition(windowLabel(for: "/a/b/c", in: w) == "b", "deepest root wins")
    precondition(windowLabel(for: "/a/bc", in: w) == "ws (Workspace)", "sibling prefix is no match")
    precondition(windowLabel(for: "/x", in: w) == nil, "tie")
    precondition(windowLabel(for: "/y", in: w) == nil, "no window")
    func ses(_ id: String, _ cwd: String, _ status: String, _ host: String = "vscode-panel", name: String = "n") -> Session {
        Session(pid: 1, id: id, cwd: cwd, name: name, status: status, waitingFor: "", tty: "??", host: host)
    }
    let g = groups([ses("1", "/zz", "idle"), ses("2", "/a/b/c", "idle"), ses("3", "/a/b", "waiting"),
                    ses("4", "/q", "idle", "terminal"), ses("5", "/m", "busy"), ses("6", "/a/bc", "idle")], wins: w)
    precondition(g.map(\.title) == ["b", "m", "ws (Workspace)", "zz", "Terminal"], "group order \(g.map(\.title))")
    precondition(g[0].window == "b" && g[0].sessions.map(\.id) == ["3", "2"], "subfolder joins its window; waiting first")
    precondition(g[3].window == nil, "no window: grouped by cwd")
    precondition(rowTitle(ses("9", "/p/proj", "waiting"), waited: 125).plain == "◆  n  ← waiting · 2m")
    precondition(rowTitle(ses("abcdef123", "/p/proj", "idle", "terminal", name: "")).plain == "○  proj · abcdef12  —  proj")
    precondition(waitText(30) == "<1m" && waitText(3900) == "1h 5m")
}

func list() {
    let ss = loadSessions()
    if ss.isEmpty { print("No Claude sessions") }
    for g in groups(ss, wins: vscodeState().wins) {
        print(g.title + (g.window == nil ? "" : "   [header raises window '\(g.window!)']"))
        for s in g.sessions {
            var why = ""
            let target: String
            switch s.host {
            case "terminal": target = "Terminal tab /dev/\(s.tty)"
            case "vscode-panel", "vscode-term":
                target = vscodeWindow(for: s.cwd, note: { why = $0 }).map { "window '\($0.title)'" } ?? "beep: \(why)"
            default: target = "beep (host other)"
            }
            print("  \(rowTitle(s).plain)\n      → \(target)")
        }
    }
}

let args = CommandLine.arguments
if let i = args.firstIndex(of: "--make-iconset"), i + 1 < args.count { makeIconset(args[i + 1]); exit(0) }
if args.contains("--test") { runTests(); print("ok"); exit(0) }
if args.contains("--list") { list(); exit(0) }

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
