import AppKit
import SwiftUI

// Hosts the editor. Changes are saved to the config file a moment after they happen (the
// overlay reloads it on its own), and every save is one step of ⌘Z.

@MainActor
final class EditorWindow: NSObject, NSWindowDelegate {
  private static var current: EditorWindow?
  static weak var app: AppController?

  let window: NSWindow
  let state: EditorState
  private var saved: Data  // the file's bytes as last read or written
  private var failedWrite: Data?
  private var timer: Timer?
  private var keyMonitor: Any?
  /// ⌘Z first saves the pending edit (saves happen every 0.6 s), so it undoes that edit and not the one before.
  private let undo = FlushingUndoManager()

  static func show(app: AppController) {
    self.app = app
    NSApp.setActivationPolicy(.regular)
    NSApp.activate(ignoringOtherApps: true)
    if let current { current.window.makeKeyAndOrderFront(nil); return }
    do {
      current = EditorWindow(doc: try ConfigDocument(contentsOf: configFile))
    } catch {
      notify("Impossible de lire \(configFile.lastPathComponent)", error.localizedDescription)
    }
  }

  init(doc: ConfigDocument) {
    state = EditorState(doc: doc)
    saved = (try? Data(contentsOf: configFile)) ?? doc.data  // a non-canonical file is rewritten once, not reloaded
    window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
                      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                      backing: .buffered, defer: false)
    super.init()
    window.title = "PieMenu"
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.appearance = NSAppearance(named: .darkAqua)
    window.backgroundColor = NSColor(red: 0.05, green: 0.05, blue: 0.06, alpha: 1)
    window.minSize = NSSize(width: 1100, height: 680)
    window.isReleasedWhenClosed = false
    window.delegate = self
    window.contentView = NSHostingView(rootView: EditorView(state: state))
    window.center()
    window.setFrameAutosaveName("PieMenuEditor")
    state.onTest = { [weak self] index in
      self?.save()
      EditorWindow.app?.test(menuAt: index)
    }
    state.onExport = { [weak self] in self?.export() }
    state.onImport = { [weak self] in self?.importFile() }
    Self.installMainMenu()
    undo.flush = { [weak self] in self?.save() }
    // Delete and ⌘D act on the selected item wherever the focus is (list or preview), except while typing.
    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
      guard let self, e.window === self.window, !(self.window.firstResponder is NSText),
            let item = self.state.selected else { return e }
      let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
      if (e.keyCode == 51 || e.keyCode == 117) && mods.isEmpty { self.state.delete(item); return nil }
      if e.charactersIgnoringModifiers == "d" && mods == .command { self.state.duplicate(item); return nil }
      return e
    }
    window.makeKeyAndOrderFront(nil)
    timer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.save() }
    }
  }

  /// The file changed outside the editor (by hand, another tool): take it instead of overwriting it.
  private func reloadIfChangedOnDisk() {
    guard let disk = try? Data(contentsOf: configFile), disk != saved,
          let obj = try? JSONSerialization.jsonObject(with: disk) as? [String: Any] else { return }
    window.undoManager?.removeAllActions()
    state.replace(ConfigDocument(obj))
    saved = disk
  }

  func windowDidBecomeKey(_ notification: Notification) { reloadIfChangedOnDisk() }

  func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { undo }

  func save() {
    reloadIfChangedOnDisk()
    state.doc.followRenames()
    let data = state.doc.data
    guard data != saved else { state.saved = true; return }
    guard !data.isEmpty else { state.saved = false; return }  // serialization failed: never blank the file
    do {
      try data.write(to: configFile, options: .atomic)
      failedWrite = nil
    } catch {
      state.saved = false
      if failedWrite != data { failedWrite = data; notify("Enregistrement impossible", error.localizedDescription) }
      return
    }
    let previous = saved
    window.undoManager?.registerUndo(withTarget: self) { $0.restore(previous) }
    saved = data
    state.saved = true
  }

  private func restore(_ data: Data) {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
    let current = saved
    window.undoManager?.registerUndo(withTarget: self) { $0.restore(current) }
    state.replace(ConfigDocument(obj))
    try? data.write(to: configFile, options: .atomic)
    saved = data
  }

  private func export() {
    save()
    let panel = NSSavePanel()
    panel.nameFieldStringValue = "piemenu-config.json"
    panel.allowedContentTypes = [.json]
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do { try saved.write(to: url, options: .atomic) } catch { notify("Export impossible", error.localizedDescription) }
  }

  /// Takes a PieMenu export, or Kando's menus.json (then the current settings are kept). ⌘Z undoes it.
  private func importFile() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.json]
    guard panel.runModal() == .OK, let url = panel.url else { return }
    guard let obj = (try? Data(contentsOf: url)).flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any],
          let menus = configSection(obj, "menus"), menus["menus"] is [[String: Any]]
    else { return notify("Import impossible", "\(url.lastPathComponent) n'est ni un export PieMenu ni un menus.json de Kando.") }
    var doc = state.doc.json
    doc["menus"] = menus
    if obj["piemenuExport"] != nil, let config = obj["config"] { doc["config"] = config }
    state.replace(ConfigDocument(doc))
    save()
  }

  func windowWillClose(_ notification: Notification) {
    save()
    timer?.invalidate()
    if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    Self.current = nil
    NSApp.setActivationPolicy(.accessory)
  }

  /// Without a main menu, ⌘Z/⌘C/⌘V/⌘W do nothing in the editor.
  private static func installMainMenu() {
    guard NSApp.mainMenu == nil else { return }
    let main = NSMenu()
    func submenu(_ title: String, _ items: [(String, Selector?, String)]) {
      let m = NSMenu(title: title)
      for (t, action, key) in items {
        if t.isEmpty { m.addItem(.separator()); continue }
        let item = m.addItem(withTitle: t, action: action, keyEquivalent: key.lowercased())
        if key != key.lowercased() { item.keyEquivalentModifierMask = [.command, .shift] }
      }
      main.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = m
    }
    submenu("PieMenu", [("Fermer la fenêtre", #selector(NSWindow.performClose(_:)), "w"), ("", nil, ""),
                        ("Quitter PieMenu", #selector(NSApplication.terminate(_:)), "q")])
    submenu("Édition", [("Annuler", Selector(("undo:")), "z"), ("Rétablir", Selector(("redo:")), "Z"), ("", nil, ""),
                        ("Couper", #selector(NSText.cut(_:)), "x"), ("Copier", #selector(NSText.copy(_:)), "c"),
                        ("Coller", #selector(NSText.paste(_:)), "v"), ("Tout sélectionner", #selector(NSText.selectAll(_:)), "a")])
    NSApp.mainMenu = main
  }
}

// MARK: Checks and screenshots (PIEMENU_DRY_RUN=1 PieMenu --editor-snapshots <dir> <config>)

@MainActor
enum EditorSnapshots {
  static var failures = 0
  static func check(_ ok: Bool, _ what: String) {
    print(ok ? "ok   " : "FAIL ", what)
    if !ok { failures += 1 }
  }

  static func run(dir: String, config: String) {
    setvbuf(stdout, nil, _IONBF, 0)
    let url = URL(fileURLWithPath: config)
    let original = try! JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! NSDictionary
    let doc = try! ConfigDocument(contentsOf: url)
    check(NSDictionary(dictionary: doc.json).isEqual(original), "unchanged document saves back identical")
    checks()
    windowChecks(config: url)

    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
                          styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.appearance = NSAppearance(named: .darkAqua)
    window.orderFront(nil)

    func shot(_ name: String, _ setup: (EditorState) -> Void) {
      let state = EditorState(doc: try! ConfigDocument(contentsOf: url))
      setup(state)
      window.contentView = NSHostingView(rootView: EditorView(state: state))
      window.contentView!.layoutSubtreeIfNeeded()
      RunLoop.main.run(until: Date().addingTimeInterval(0.4))
      let v = window.contentView!.superview!
      let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
      v.cacheDisplay(in: v.bounds, to: rep)
      try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
    }
    func pick(_ name: String) -> (EditorState) -> Void {
      { s in s.selectedID = s.doc.menus[0].root.children.first { $0.name == name }?.id }
    }
    shot("1-menu") { _ in }
    shot("2-commande", pick("Mode sombre"))
    shot("3-raccourci", pick("Capture d'écran"))
    shot("4-lien") { s in s.selectMenu(s.doc.menus.last); s.selectedID = s.doc.menus.last?.root.children.first?.id }
    shot("5-sousmenu") { s in
      if let sub = s.doc.menus[0].root.children.first(where: { $0.type == "submenu" }) { s.open(sub); s.selectedID = sub.children.last?.id }
    }
    shot("6-ouvrir-menu", pick("Web"))
    shot("7-nouvel-element") { s in s.addItem() }
    shot("8-nouveau-menu") { s in s.addMenu() }
    shot("9-angle-fixe") { s in if let i = s.doc.menus[0].root.children.last { s.place(i, at: 135); s.selectedID = i.id } }
    for (name, source, query, colored) in [("10-icones-material", IconPicker.Source.material, "rocket", false),
                                           ("11-icones-sf", .sf, "", false), ("12-icones-marques", .brands, "", true),
                                           ("13-icones-apps", .apps, "", false)] {
      window.contentView = NSHostingView(rootView: IconPicker(item: ItemNode(["icon": "home", "iconTheme": "material-symbols-rounded"]),
                                                              source: source, query: query, colored: colored)
        .background(Theme.panel).environment(\.colorScheme, .dark))
      window.setContentSize(NSSize(width: 420, height: 400))
      window.contentView!.layoutSubtreeIfNeeded()
      RunLoop.main.run(until: Date().addingTimeInterval(0.6))
      let v = window.contentView!
      let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
      v.cacheDisplay(in: v.bounds, to: rep)
      try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
    }
    check(Icons.brands.count > 3000 && Icons.materialNames.count > 3000 && Icons.sfSymbols.count > 3000,
          "icon sources loaded (\(Icons.materialNames.count) Material, \(Icons.sfSymbols.count) SF, \(Icons.brands.count) brands)")
    print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
    exit(failures == 0 ? 0 : 1)
  }

  /// The real window on a copy of the file: autosave, undo and redo.
  static func windowChecks(config: URL) {
    guard configFile.path.hasPrefix(NSTemporaryDirectory()) || ProcessInfo.processInfo.environment["PIEMENU_DIR"] != nil
    else { return check(false, "window checks need PIEMENU_DIR (they write the config file)") }
    try? FileManager.default.createDirectory(at: configFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    let doc = try! ConfigDocument(contentsOf: config)
    try! doc.data.write(to: configFile)
    let original = try! Data(contentsOf: configFile)
    let start = Date()
    _ = doc.data
    print("     serialize: \(Int(Date().timeIntervalSince(start) * 1000)) ms")
    let w = EditorWindow(doc: doc)
    w.state.doc.menus[0].root.name = "Renamed"
    w.save()
    let edited = try! Data(contentsOf: configFile)
    check(edited != original && String(decoding: edited, as: UTF8.self).contains("Renamed"), "edit is saved")
    w.window.undoManager?.undo()
    check((try? Data(contentsOf: configFile)) == original && w.state.doc.menus[0].root.name != "Renamed", "undo restores the file")
    w.window.undoManager?.redo()
    check((try? Data(contentsOf: configFile)) == edited && w.state.doc.menus[0].root.name == "Renamed", "redo reapplies")
    try! String(decoding: edited, as: UTF8.self).replacingOccurrences(of: "Renamed", with: "Outside").write(to: configFile, atomically: true, encoding: .utf8)
    w.save()
    check(w.state.doc.menus[0].root.name == "Outside" && String(decoding: try! Data(contentsOf: configFile), as: UTF8.self).contains("Outside"),
          "a change made outside the editor is kept")
    w.window.close()

    // A file not in the editor's own format (minified, hand-written) must not swallow edits.
    try! JSONSerialization.data(withJSONObject: doc.json).write(to: configFile)
    let m = EditorWindow(doc: try! ConfigDocument(contentsOf: configFile))
    // In the app each autosave and key press is its own event, hence its own undo group; here they are explicit.
    let u = m.window.undoManager!
    u.groupsByEvent = false
    func step(_ f: () -> Void) {
      u.beginUndoGrouping()
      f()
      if u.groupingLevel > 0 { u.endUndoGrouping() }  // undo() closes it itself
    }
    step { m.save() }
    step { m.state.doc.menus[0].root.name = "Kept"; m.save(); m.save() }
    check(m.state.doc.menus[0].root.name == "Kept" && String(decoding: try! Data(contentsOf: configFile), as: UTF8.self).contains("Kept"),
          "edits survive a non-canonical file")
    // ⌘Z right after an edit, before the autosave: undoes that edit.
    step { m.state.doc.menus[0].root.name = "Quick"; m.window.undoManager?.undo() }
    check(m.state.doc.menus[0].root.name == "Kept" && String(decoding: try! Data(contentsOf: configFile), as: UTF8.self).contains("Kept"),
          "undo before the autosave undoes the last edit")
    m.window.close()
  }

  static func checks() {
    check(Executor.matches("", "Safari") && Executor.matches("saf", "Safari") && Executor.matches("/^Saf/", "Safari")
          && !Executor.matches("/^saf/", "Safari") && Executor.matches("/^saf/i", "Safari") && !Executor.matches("code", "Safari"),
          "focus-window matching (Kando rules)")
    let doc = ConfigDocument(["piemenuExport": 1, "menus": ["menus": [
      ["shortcut": "", "root": ["type": "root", "name": "A", "children": [
        ["type": "button", "name": "go", "selectWorkflow": ["actions": [["type": "open-menu", "menu": "B"]]]],
        ["type": "button", "name": "x"], ["type": "button", "name": "y"]]]],
      ["shortcut": "", "root": ["type": "root", "name": "B", "children": []]],
      ["shortcut": "", "root": ["type": "root", "name": "Bx", "children": []]],
    ]]])
    let go = doc.menus[0].root.children[0]
    // Renaming B through "Bx" (taken) to "Bz" must not steal Bx's references.
    doc.menus[1].root.name = "Bx"; doc.followRenames()
    check(go.value("open-menu", "menu") == "B", "rename through a taken name waits")
    doc.menus[1].root.name = "Bz"; doc.followRenames()
    check(go.value("open-menu", "menu") == "Bz", "rename updates open-menu items")
    doc.menus[1].root.name = ""; doc.followRenames()
    doc.menus[1].root.name = "Bq"; doc.followRenames()
    check(go.value("open-menu", "menu") == "Bq", "rename through an empty name keeps references")

    for p in Preset.allCases where p != .custom {
      let item = ItemNode.new(p, firstMenu: "A")
      check(Preset.of(item) == p, "preset \(p) round-trips")
    }

    let state = EditorState(doc: doc)
    let root = doc.menus[0].root
    state.place(root.children[2], at: 60)  // y between go (0°) and x (120°): moves before x
    check(root.children.map(\.name) == ["go", "y", "x"] && root.children[1].angle == 60, "placing an item reorders by direction")
    let fixed = fixFixedAngles(root.children.map(\.angle))
    check(fixed.compactMap { $0 }.count == root.children.compactMap(\.angle).count, "fixed angles are kept by the overlay rules")

    check(Updater.isNewer("1.10.0", than: "1.9.2") && !Updater.isNewer("1.1", than: "1.1.0") && Updater.isNewer("2", than: "1.9"),
          "version comparison")
    let cmd = ShortcutRecorder.format(0x28, [.command, .shift], dom: false)
    check(cmd == "CommandOrControl+Shift+K", "recorder accelerator (\(cmd ?? "nil"))")
    check(ShortcutRecorder.format(0x0A, [], dom: false) == "§", "recorder § key")
    let dom = ShortcutRecorder.format(0x7B, [.control, .option], dom: true)
    check(dom == "ControlLeft+AltLeft+ArrowLeft", "recorder DOM names (\(dom ?? "nil"))")
    if let app = NSApp.delegate as? AppController {
      check(app.parseAccelerator(cmd ?? "") != nil && app.parseAccelerator("Space") != nil && app.parseAccelerator("Up") != nil,
            "recorded accelerators parse")
    }
  }
}

final class FlushingUndoManager: UndoManager {
  var flush: (() -> Void)?
  override func undo() {
    flush?()
    if !groupsByEvent && groupingLevel == 1 { endUndoGrouping() }  // grouping by event, super closes it itself
    super.undo()
  }
}
