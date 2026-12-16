import AppKit
import ApplicationServices
import Network
import UserNotifications

// Runs Kando workflow actions (src/main/actions/*). With PIEMENU_DRY_RUN=1 every action
// is only logged, which is how this app is tested without touching real commands.

let dryRun = ProcessInfo.processInfo.environment["PIEMENU_DRY_RUN"] == "1"

@MainActor
final class Executor {
  unowned let app: AppController
  init(app: AppController) { self.app = app }

  func run(_ actions: [Action]) async {
    let fake = dryRun || app.testMode
    var skipped: [String] = []
    // "Coller du texte" goes through the clipboard: put back what was there once it is pasted.
    var clipboard: [NSPasteboardItem]?
    for action in actions {
      let type = action["type"] as? String ?? ""
      NSLog("PieMenu: \(fake && !Self.uiOnly.contains(type) ? "[dry-run] " : "")\(type) \(summary(action))")
      if fake && !Self.uiOnly.contains(type) { skipped.append(describe(action)); continue }
      if type == "set-clipboard" && clipboard == nil { clipboard = Self.copyClipboard() }
      await perform(type, action)
    }
    app.inhibitShortcuts = false
    let types = actions.map { $0["type"] as? String ?? "" }
    if let clipboard, let i = types.firstIndex(of: "set-clipboard"), types[i...].contains("simulate-hotkey") {
      await sleep(ms: 500)  // let the target app read the pasted text first
      NSPasteboard.general.clearContents()
      NSPasteboard.general.writeObjects(clipboard)
    }
    if app.testMode && !skipped.isEmpty { notify("Mode test : rien n'a été exécuté", skipped.joined(separator: "\n")) }
  }

  private static func copyClipboard() -> [NSPasteboardItem] {
    (NSPasteboard.general.pasteboardItems ?? []).map { item in
      let copy = NSPasteboardItem()
      for t in item.types { if let d = item.data(forType: t) { copy.setData(d, forType: t) } }
      return copy
    }
  }

  /// What an action would have done, for the test mode notification.
  private func describe(_ a: Action) -> String {
    let s = { (k: String) in a[k] as? String ?? "" }
    switch a["type"] as? String ?? "" {
    case "execute-command": return "Commande : " + s("command")
    case "open-uri": return "Lien : " + s("uri")
    case "open-file": return "Ouvrir : " + s("path")
    case "simulate-hotkey": return "Touches : " + s("hotkey")
    case "set-clipboard": return "Texte : " + s("text")
    default: return (a["type"] as? String ?? "") + " " + summary(a)
    }
  }

  // Actions that only drive the menu itself; they still run in dry-run mode.
  private static let uiOnly: Set<String> = ["close-menu", "close-submenu", "open-menu", "delay", "inhibit-shortcuts"]

  private func summary(_ a: Action) -> String {
    a.filter { $0.key != "type" }.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ")
  }

  private func perform(_ type: String, _ a: Action) async {
    switch type {
    case "close-menu":
      await app.overlay.close()
    case "close-submenu":
      app.overlay.popLevel()
    case "delay":
      await sleep(ms: (a["duration"] as? Double ?? 1) * 1000)
    case "inhibit-shortcuts":
      app.inhibitShortcuts = true
    case "open-menu":
      app.openMenu(named: a["menu"] as? String ?? "")
    case "open-settings":
      app.openSettings()
    case "execute-command":
      await executeCommand(placeholders(a["command"] as? String ?? ""), detached: a["detached"] as? Bool ?? true)
    case "open-file":
      let path = NSString(string: a["path"] as? String ?? "").expandingTildeInPath
      if !NSWorkspace.shared.open(URL(fileURLWithPath: path)) { notify("Impossible d'ouvrir le fichier", path) }
    case "open-uri":
      let s = placeholders(a["uri"] as? String ?? "")
      if let url = URL(string: s), NSWorkspace.shared.open(url) {} else { notify("Impossible d'ouvrir le lien", s) }
    case "set-clipboard":
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(a["text"] as? String ?? "", forType: .string)
    case "simulate-hotkey":
      await simulateHotkey(a["hotkey"] as? String ?? "")
    case "execute-macro":
      let events = (a["macro"] as? [[String: Any]] ?? []).map {
        KeyEvent(name: $0["key"] as? String ?? "", down: $0["type"] as? String == "keyDown",
                 delayMs: ($0["delay"] as? NSNumber)?.doubleValue ?? 10)
      }
      await simulate(events)
    case "focus-window":
      focusWindow(app: a["appName"] as? String ?? "", window: a["windowName"] as? String ?? "")
    case "send-tcp-message":
      sendTCP(host: a["host"] as? String ?? "127.0.0.1", port: (a["port"] as? NSNumber)?.uint16Value ?? 23,
              message: (a["message"] as? String ?? "") + (a["appendNewline"] as? Bool == true ? "\r\n" : ""))
    case "send-websocket-message":
      sendWebSocket(url: a["url"] as? String ?? "", message: a["message"] as? String ?? "")
    default:
      NSLog("PieMenu: unsupported action \(type)")
    }
  }

  // MARK: Commands

  private func executeCommand(_ command: String, detached: Bool) async {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", command]
    p.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
    var env = ProcessInfo.processInfo.environment
    // Apps launched from Finder get a minimal PATH; add Homebrew's like a login shell would.
    env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
    p.environment = env
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    let errPipe = Pipe()
    p.standardError = errPipe
    let stderr = ErrorBuffer()
    errPipe.fileHandleForReading.readabilityHandler = { h in stderr.append(h.availableData) }

    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      p.terminationHandler = { proc in
        errPipe.fileHandleForReading.readabilityHandler = nil
        if proc.terminationStatus != 0 {
          let msg = stderr.text
          DispatchQueue.main.async { notify("La commande a échoué (\(proc.terminationStatus))", msg.isEmpty ? command : msg) }
        }
        if !detached { done.resume() }
      }
      do { try p.run() } catch {
        notify("La commande a échoué", error.localizedDescription)
        done.resume(); return
      }
      if detached { done.resume() }
    }
  }

  // MARK: Keys

  struct KeyEvent { let name: String; let down: Bool; let delayMs: Double }
  private var modifierFlags: CGEventFlags = []

  private func simulateHotkey(_ hotkey: String) async {
    let keys = hotkey.split(separator: "+").map(String.init)
    let downs = keys.map { KeyEvent(name: $0, down: true, delayMs: 10) }
    let ups = keys.reversed().map { KeyEvent(name: $0, down: false, delayMs: 10) }
    await simulate(downs + ups)
  }

  private func simulate(_ events: [KeyEvent]) async {
    guard AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary) else {
      notify("Autorisation Accessibilité requise", "Autorisez PieMenu dans Réglages Système › Confidentialité et sécurité › Accessibilité.")
      return
    }
    // Resolve every key first so an unknown key name aborts before anything is pressed.
    var codes: [UInt16] = []
    for e in events {
      guard let code = macKeyCodes[e.name.lowercased()] else {
        notify("Touche inconnue", e.name); return
      }
      codes.append(code)
    }
    let source = CGEventSource(stateID: .hidSystemState)
    for (e, code) in zip(events, codes) {
      if e.delayMs > 0 { await sleep(ms: e.delayMs) }
      if let flag = Self.modifierFlag[code] {
        if e.down { modifierFlags.insert(flag) } else { modifierFlags.remove(flag) }
      }
      let ev = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: e.down)
      ev?.flags = modifierFlags
      ev?.post(tap: .cghidEventTap)
      if Self.modifierFlag[code] != nil { if e.down { heldModifiers.insert(code) } else { heldModifiers.remove(code) } }
    }
    // A macro that ends with a modifier still down would leave it stuck for later keys.
    for code in heldModifiers {
      CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)?.post(tap: .cghidEventTap)
    }
    heldModifiers = []
    modifierFlags = []
  }
  private var heldModifiers = Set<UInt16>()

  private static let modifierFlag: [UInt16: CGEventFlags] = [
    0x37: .maskCommand, 0x36: .maskCommand, 0x38: .maskShift, 0x3C: .maskShift,
    0x3A: .maskAlternate, 0x3D: .maskAlternate, 0x3B: .maskControl, 0x3E: .maskControl,
    0x3F: .maskSecondaryFn,
  ]

  // MARK: Misc

  /// Kando's {{app_name}}, {{window_name}}, {{pointer_x}} and {{pointer_y}}, as they were when the menu opened.
  private func placeholders(_ s: String) -> String {
    guard s.contains("{{") else { return s }
    let o = app.overlay
    var s = s.replacingOccurrences(of: "{{app_name}}", with: o.frontApp?.localizedName ?? "")
      .replacingOccurrences(of: "{{pointer_x}}", with: String(Int(o.openPointer.x)))
      .replacingOccurrences(of: "{{pointer_y}}", with: String(Int(o.openPointer.y)))
    if s.contains("{{window_name}}"), let pid = o.frontApp?.processIdentifier {
      var w: CFTypeRef?
      let title = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute as CFString, &w) == .success
        ? Self.title(w as! AXUIElement) : ""
      s = s.replacingOccurrences(of: "{{window_name}}", with: title)
    }
    return s
  }

  private static func title(_ window: AXUIElement) -> String {
    var t: CFTypeRef?
    AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &t)
    return t as? String ?? ""
  }

  /// Same rule as Kando: empty matches anything, "/regex/flags" is a regular expression, anything else a substring.
  static func matches(_ condition: String, _ value: String) -> Bool {
    if condition.isEmpty { return true }
    if condition.hasPrefix("/"), let end = condition.lastIndex(of: "/"), end > condition.startIndex {
      let pattern = String(condition[condition.index(after: condition.startIndex)..<end])
      let options: String.CompareOptions = condition[end...].contains("i") ? [.regularExpression, .caseInsensitive] : .regularExpression
      return value.range(of: pattern, options: options) != nil
    }
    return value.localizedCaseInsensitiveContains(condition)
  }

  private func focusWindow(app name: String, window: String) {
    guard !name.isEmpty || !window.isEmpty else { return }
    for a in NSWorkspace.shared.runningApplications where a.activationPolicy == .regular && Self.matches(name, a.localizedName ?? "") {
      if window.isEmpty { a.activate(); return }
      var list: CFTypeRef?
      guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(a.processIdentifier), kAXWindowsAttribute as CFString, &list) == .success,
            let windows = list as? [AXUIElement] else { continue }
      if let w = windows.first(where: { Self.matches(window, Self.title($0)) }) {
        AXUIElementPerformAction(w, kAXRaiseAction as CFString)
        a.activate()
        return
      }
    }
    notify("Aucune fenêtre trouvée", [name, window].filter { !$0.isEmpty }.joined(separator: " · "))
  }

  /// Like Kando: connect, send, close; a refused or silent host is reported after at most 5 s.
  nonisolated private func sendTCP(host: String, port: UInt16, message: String) {
    guard let p = NWEndpoint.Port(rawValue: port) else { return }
    let c = NWConnection(host: NWEndpoint.Host(host), port: p, using: .tcp)
    let queue = DispatchQueue(label: "piemenu.tcp")  // serial: every handler below runs here
    var finished = false
    func finish(_ error: String?) {
      guard !finished else { return }
      finished = true
      c.cancel()
      if let error { DispatchQueue.main.async { notify("Échec du message TCP", "\(host):\(port) : \(error)") } }
    }
    c.stateUpdateHandler = { state in
      switch state {
      case .ready: c.send(content: Data(message.utf8), completion: .contentProcessed { err in finish(err.map { "\($0)" }) })
      case .failed(let e), .waiting(let e): finish("\(e)")
      default: break
      }
    }
    c.start(queue: queue)
    queue.asyncAfter(deadline: .now() + 5) { finish("pas de réponse après 5 s") }
  }

  private func sendWebSocket(url: String, message: String) {
    guard let u = URL(string: url) else { notify("URL WebSocket invalide", url); return }
    let task = URLSession.shared.webSocketTask(with: u)
    task.resume()
    task.send(.string(message)) { err in
      if let err { DispatchQueue.main.async { notify("Échec du message WebSocket", "\(err)") } }
      task.cancel(with: .normalClosure, reason: nil)
    }
  }
}

final class ErrorBuffer: @unchecked Sendable {
  private var data = Data()
  private let lock = NSLock()
  func append(_ d: Data) { lock.lock(); if data.count < 4096 { data.append(d) }; lock.unlock() }
  var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
}

func sleep(ms: Double) async {
  try? await Task.sleep(nanoseconds: UInt64(max(0, ms) * 1_000_000))
}

func notify(_ title: String, _ body: String) {
  NSLog("PieMenu: \(title): \(body)")
  let content = UNMutableNotificationContent()
  content.title = title
  content.body = String(body.prefix(300))
  UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
}
