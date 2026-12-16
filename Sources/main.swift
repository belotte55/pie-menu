import AppKit
import Carbon.HIToolbox
import ServiceManagement
import UserNotifications

// PieMenu: a native macOS stand-in for Kando that reads Kando's own menus.json/config.json.
// Flags (for testing): --open <menu name>   opens that menu right away
//                      --selftest           scripted run, writes snapshots, then quits
// Env: PIEMENU_DRY_RUN=1 logs actions instead of running them.

@MainActor
final class AppController: NSObject, NSApplicationDelegate {
  private(set) var menus: [Menu] = []
  private(set) var settings = Settings()
  lazy var overlay = Overlay(app: self)
  lazy var executor = Executor(app: self)
  let sounds = Sounds()
  var inhibitShortcuts = false
  /// Set by the editor's "Tester" button: actions are only described, never run.
  var testMode = false

  private let menusURL = configFile
  private let configURL = configFile
  private var loadedStamp: [Date?] = []
  private var hotKeys: [EventHotKeyRef] = []
  private var hotKeyMenus: [UInt32: Int] = [:]
  private var statusItem: NSStatusItem?
  private var reportedShortcuts = Set<String>()

  func applicationDidFinishLaunching(_ note: Notification) {
    installHotKeyHandler()
    ensureConfigFile()
    reloadIfChanged()
    watchConfigFolder()
    UNUserNotificationCenter.current().delegate = self
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }

    let args = CommandLine.arguments
    if args.contains("--selftest") { return SelfTest.run(self) }
    if let i = args.firstIndex(of: "--editor-snapshots"), i + 2 < args.count {
      return EditorSnapshots.run(dir: args[i + 1], config: args[i + 2])
    }
    setUpStatusItem()
    // Commands run by PieMenu (e.g. `shortcuts run` sending keystrokes) inherit its Accessibility
    // permission, like they did with Kando: ask for it up front instead of at first failure.
    if !dryRun {
      _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
    }
    if let i = args.firstIndex(of: "--open"), i + 1 < args.count { openMenu(named: args[i + 1]) }
    if !dryRun {
      Task { await Updater.check(manual: false) }
      Timer.scheduledTimer(withTimeInterval: 24 * 3600, repeats: true) { _ in Task { await Updater.check(manual: false) } }
    }
  }

  // MARK: Loading

  private func modified(_ url: URL) -> Date? {
    (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
  }

  func reloadIfChanged() {
    let stamp = [modified(menusURL), modified(configURL)]
    guard stamp != loadedStamp, !overlay.isVisible else { return }
    loadedStamp = stamp
    settings = Settings(contentsOf: configURL)
    sounds.load(theme: settings.soundTheme, volume: settings.soundVolume)
    do {
      menus = try loadMenus(from: menusURL)
      Icons.clearCache()
      registerHotKeys()
      NSLog("PieMenu: loaded \(menus.count) menus")
    } catch {
      notify("Impossible de lire \(configFile.lastPathComponent)", error.localizedDescription)  // keep the previous menus
    }
  }

  /// Saves replace the file (atomic writes), so the folder is watched rather than the file.
  private var watcher: DispatchSourceFileSystemObject?
  private func watchConfigFolder() {
    let fd = open(configFile.deletingLastPathComponent().path, O_EVTONLY)
    guard fd >= 0 else { return }
    let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
    source.setEventHandler { MainActor.assumeIsolated { self.reloadIfChanged() } }
    source.setCancelHandler { close(fd) }
    source.resume()
    watcher = source
  }

  // MARK: Global shortcuts (Carbon hot keys need no Accessibility permission)

  private func installHotKeyHandler() {
    var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
      var id = EventHotKeyID()
      GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                        nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
      MainActor.assumeIsolated { (NSApp.delegate as? AppController)?.hotKeyPressed(id.id) }
      return noErr
    }, 1, &spec, nil, nil)
  }

  /// Off while the editor records a shortcut, so the keys reach it instead of opening a menu.
  var hotKeysSuspended = false {
    didSet { registerHotKeys() }
  }

  private func registerHotKeys() {
    hotKeys.forEach { UnregisterEventHotKey($0) }
    hotKeys = []
    hotKeyMenus = [:]
    if hotKeysSuspended { return }
    var seen = Set<String>()
    // Each problem is reported once, not again on every save of the config file.
    func report(_ title: String, _ body: String) {
      if reportedShortcuts.insert(title + body).inserted { notify(title, body) }
    }
    for (index, menu) in menus.enumerated() where !menu.shortcut.isEmpty {
      guard seen.insert(menu.shortcut).inserted else {
        report("Raccourci en double", "\(menu.shortcut) ouvre déjà un autre menu (menu \(menu.root.name))"); continue
      }
      guard let (code, mods) = parseAccelerator(menu.shortcut) else {
        report("Raccourci inconnu", "\(menu.shortcut) (menu \(menu.root.name))"); continue
      }
      var ref: EventHotKeyRef?
      let id = UInt32(hotKeys.count + 1)
      let status = RegisterEventHotKey(UInt32(code), mods, EventHotKeyID(signature: OSType(0x5049_454D), id: id),
                                       GetApplicationEventTarget(), 0, &ref)
      if status == noErr, let ref { hotKeys.append(ref); hotKeyMenus[id] = index }
      else { report("Raccourci indisponible", "\(menu.shortcut) est déjà utilisé (erreur \(status))") }
    }
  }

  private func hotKeyPressed(_ id: UInt32) {
    guard !inhibitShortcuts, let i = hotKeyMenus[id] else { return }
    if overlay.isVisible { Task { await overlay.close() }; return }  // pressing the shortcut again closes
    reloadIfChanged()
    testMode = false
    if i < menus.count { overlay.show(menus[i]) }
  }

  /// Electron accelerator ("CommandOrControl+Shift+K", "F13") -> Carbon key code + modifiers.
  func parseAccelerator(_ s: String) -> (UInt16, UInt32)? {
    var parts = s.split(separator: "+").map { String($0) }
    guard let key = parts.popLast() else { return nil }
    var mods: UInt32 = 0
    for p in parts {
      switch p.lowercased() {
      case "commandorcontrol", "cmdorctrl", "command", "cmd", "meta", "super": mods |= UInt32(cmdKey)
      case "control", "ctrl": mods |= UInt32(controlKey)
      case "alt", "option", "altgr": mods |= UInt32(optionKey)
      case "shift": mods |= UInt32(shiftKey)
      default: return nil
      }
    }
    let k = key.lowercased()
    let aliases = ["up": "arrowup", "down": "arrowdown", "left": "arrowleft", "right": "arrowright",
                   "esc": "escape", "return": "enter", "plus": "equal", "-": "minus", "=": "equal",
                   ",": "comma", ".": "period", "/": "slash", ";": "semicolon", "'": "quote",
                   "§": "intlbackslash", "±": "intlbackslash",  // ISO key left of 1 (kVK_ISO_Section)
                   "[": "bracketleft", "]": "bracketright", "\\": "backslash", "`": "backquote"]
    let name = k.count == 1 && k.first!.isLetter ? "key" + k
      : k.count == 1 && k.first!.isNumber ? "digit" + k
      : aliases[k] ?? k
    return macKeyCodes[name].map { ($0, mods) }
  }

  // MARK: Used by actions

  func openMenu(named name: String) {
    guard let menu = menus.first(where: { $0.root.name == name }) else {
      return notify("Menu introuvable", name)
    }
    if overlay.isVisible { overlay.replace(with: menu) } else { overlay.show(menu) }
  }

  @objc func openSettings() { EditorWindow.show(app: self) }

  /// Reloads now (the editor just saved) and opens the menu at `index`.
  func test(menuAt index: Int) {
    loadedStamp = []
    reloadIfChanged()
    testMode = true
    if index < menus.count { overlay.show(menus[index]) }
  }

  // MARK: Menu bar icon

  /// The app icon reduced to a template: a ring, six items around it, the selected one solid.
  static let menuBarIcon: NSImage = {
    let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
      let c = CGPoint(x: 9, y: 9)
      for i in 0..<6 {
        let a = CGFloat.pi / 2 - CGFloat(i) * .pi / 3
        let p = CGPoint(x: c.x + 6.6 * cos(a), y: c.y + 6.6 * sin(a))
        NSColor.black.withAlphaComponent(i == 1 ? 1 : 0.4).setFill()
        let r: CGFloat = i == 1 ? 2.3 : 1.7
        NSBezierPath(ovalIn: NSRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)).fill()
      }
      NSColor.black.setStroke()
      let ring = NSBezierPath(ovalIn: NSRect(x: c.x - 2.8, y: c.y - 2.8, width: 5.6, height: 5.6))
      ring.lineWidth = 1.5
      ring.stroke()
      return true
    }
    img.isTemplate = true
    img.accessibilityDescription = "PieMenu"
    return img
  }()

  private func setUpStatusItem() {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.button?.image = Self.menuBarIcon
    let m = NSMenu()
    m.addItem(withTitle: "Modifier les menus…", action: #selector(openSettings), keyEquivalent: ",").target = self
    m.addItem(withTitle: "Afficher le fichier de configuration", action: #selector(revealFolder), keyEquivalent: "").target = self
    updateItem = m.addItem(withTitle: "Rechercher des mises à jour…", action: #selector(checkUpdates), keyEquivalent: "")
    updateItem?.target = self
    let login = m.addItem(withTitle: "Ouvrir au démarrage", action: #selector(toggleLogin(_:)), keyEquivalent: "")
    login.target = self
    login.state = SMAppService.mainApp.status == .enabled ? .on : .off
    m.addItem(.separator())
    m.addItem(withTitle: "Quitter PieMenu", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    item.menu = m
    statusItem = item
  }

  var updateItem: NSMenuItem?

  @objc func checkUpdates() { Task { await Updater.check(manual: true) } }

  @objc private func revealFolder() { NSWorkspace.shared.activateFileViewerSelecting([menusURL]) }

  @objc private func toggleLogin(_ sender: NSMenuItem) {
    do {
      if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
      else { try SMAppService.mainApp.register() }
    } catch { notify("Ouverture au démarrage", error.localizedDescription) }
    sender.state = SMAppService.mainApp.status == .enabled ? .on : .off
  }
}

MainActor.assumeIsolated {
  let controller = AppController()
  NSApplication.shared.delegate = controller
  NSApplication.shared.setActivationPolicy(.accessory)
  NSApplication.shared.run()
}

// Without a delegate macOS hides notifications while PieMenu is frontmost (editor open, test mode).
extension AppController: UNUserNotificationCenterDelegate {
  nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                          withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
    completionHandler([.banner, .list])
  }
}
