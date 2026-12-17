import AppKit
import SwiftUI

// Hosts the editor. Changes are saved to the config file a moment after they happen (the
// overlay reloads it on its own), and every save is one step of ⌘Z.

@MainActor
final class EditorWindow: NSObject, NSWindowDelegate, NSMenuItemValidation {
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
    // Delete and ⌘D act on the selected items wherever the focus is (list or preview), except while typing.
    // A click outside a text field ends typing: SwiftUI leaves the focus there, and ⌘C would copy text.
    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] e in
      guard let self, e.window === self.window else { return e }
      let typing = self.window.firstResponder is NSText
      if e.type == .leftMouseDown {
        let hit = self.window.contentView?.superview?.hitTest(e.locationInWindow)
        if typing, !(hit is NSText), !(hit is NSTextField) { self.window.makeFirstResponder(nil) }
        return e
      }
      let items = self.state.selectedItems
      guard !typing, !items.isEmpty else { return e }
      let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
      if (e.keyCode == 51 || e.keyCode == 117) && mods.isEmpty { self.state.delete(items); return nil }
      if e.charactersIgnoringModifiers == "d" && mods == .command { self.state.duplicate(items); return nil }
      return e
    }
    window.makeKeyAndOrderFront(nil)
    timer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.save() }
    }
  }

  // ⌘C and ⌘V reach the window's delegate when no text field takes them.
  @objc func copy(_ sender: Any?) { state.copySelection() }
  @objc func paste(_ sender: Any?) { state.paste() }

  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    switch item.action {
    case #selector(copy(_:)): !state.selectedItems.isEmpty
    case #selector(paste(_:)): state.parent != nil && EditorState.pasteboard.availableType(from: [EditorState.pasteboardType]) != nil
    default: true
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
    shot("9b-selection-multiple") { s in s.selection = Set(s.doc.menus[0].root.children.prefix(3).map(\.id)) }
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
    clipboardChecks(w)
    emptySubmenuChecks(w)
    try! original.write(to: configFile)
    w.save()  // takes the original back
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

  /// Real ⌘C, menu switch, ⌘V through the app's event queue.
  static func clipboardChecks(_ w: EditorWindow) {
    EditorState.pasteboard = NSPasteboard.withUniqueName()
    defer { EditorState.pasteboard.releaseGlobally(); EditorState.pasteboard = .general }
    func pump() {
      let end = Date().addingTimeInterval(0.3)
      while let e = NSApp.nextEvent(matching: .any, until: end, inMode: .default, dequeue: true) { NSApp.sendEvent(e) }
    }
    func press(_ key: String, _ code: UInt16) {
      NSApp.postEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                       windowNumber: w.window.windowNumber, context: nil, characters: key,
                                       charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!, atStart: false)
      pump()
    }
    NSApp.activate(ignoringOtherApps: true)
    pump()
    w.window.makeFirstResponder(nil)
    let s = w.state, from = s.doc.menus[0].root, to = s.doc.menus[1].root
    let picked = Array(from.children.prefix(3))  // a submenu and a button with fixed angles, an automatic button
    func shown(_ items: [ItemNode]) -> [Double] { items.map { i in s.angles(s.parent!)[s.parent!.children.firstIndex { $0 === i }!] } }
    let positions = shown(picked)
    s.selection = Set(picked.map(\.id))
    let before = to.children.map(\.id), source = from.children.map(\.id)
    press("c", 8)
    s.selectMenu(s.doc.menus[1])
    press("v", 9)
    let pasted = s.selectedItems
    check(to.children.filter { !s.selection.contains($0.id) }.map(\.id) == before && pasted.map(\.name) == picked.map(\.name),
          "⌘C then ⌘V in another menu adds the items, selected")
    guard pasted.count == 3 else { return }
    check(zip(shown(pasted), positions).allSatisfy { angularDifference($0, $1) < 1 }, "pasted items keep their position (\(shown(pasted)))")
    pasted[0].children[0].name = "changed"
    check(picked[0].children[0].name != "changed" && from.children.map(\.id) == source, "pasted items are independent of the originals")
    s.selectMenu(s.doc.menus[0])
    s.selectedID = source[0]
    press("v", 9)
    let copies = s.selectedItems
    check(from.children.prefix(4).map(\.name) == [0, 0, 1, 1].map { picked[$0].name } && copies.map { $0.angle == nil } == [true, true, false]
          && Array(shown(picked).prefix(2)) == Array(positions.prefix(2)),
          "⌘V on fixed items of the same menu puts the copies next to them")
    // While typing, ⌘V belongs to the text field; a click on the preview gives it back to the items.
    func firstField(_ v: NSView) -> NSTextField? { (v as? NSTextField).flatMap { $0.isEditable ? $0 : nil } ?? v.subviews.lazy.compactMap(firstField).first }
    s.selectedID = source[0]
    pump()
    let n = from.children.count
    let field = firstField(w.window.contentView!)
    w.window.makeFirstResponder(field)
    check(w.window.firstResponder is NSText, "the name field takes the focus")
    press("v", 9)
    check(from.children.count == n, "⌘V while typing does not paste items")
    let inField = field.map { $0.convert(NSPoint(x: $0.bounds.midX, y: $0.bounds.midY), to: nil) } ?? .zero
    for (where_, typing) in [(inField, true), (NSPoint(x: 300, y: 600), false)] {
      for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        NSApp.postEvent(NSEvent.mouseEvent(with: type, location: where_, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: w.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!, atStart: false)
      }
      pump()
      check(w.window.firstResponder is NSText == typing, typing ? "a click in the field keeps the focus there" : "a click on the preview ends typing")
    }
    s.selection = Set(copies.map(\.id))
    s.delete(s.selectedItems)
    check(from.children.map(\.id) == source, "delete removes every selected item")
  }

  /// The inspector still draws the selected item once while its menu changes: that crashed when the new one was empty.
  static func emptySubmenuChecks(_ w: EditorWindow) {
    func draw() { RunLoop.main.run(until: Date().addingTimeInterval(0.3)) }
    let s = w.state
    s.addMenu()
    s.addItem()
    let sub = s.selected!
    sub.apply(.submenu, firstMenu: "")
    draw()
    s.open(sub)
    draw()
    check(s.parent === sub, "opening an empty submenu")
    s.path = []
    s.selectedID = sub.id
    draw()
    s.delete([sub])
    draw()
    check(s.parent?.children.isEmpty == true, "deleting the only item")
  }

  /// A PNG item: `draw` paints a 40×40 picture.
  static func picture(_ name: String, _ draw: () -> Void) -> [String: Any] {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 40, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw()
    NSGraphicsContext.restoreGraphicsState()
    return ["type": "button", "name": name, "iconTheme": "base64",
            "icon": "data:image/png;base64," + rep.representation(using: .png, properties: [:])!.base64EncodedString()]
  }

  static func pictureChecks() {
    func fill(_ c: NSColor, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) { c.setFill(); NSRect(x: x, y: y, width: w, height: h).fill(using: .copy) }
    let yellow = NSColor(deviceRed: 1, green: 0.8, blue: 0, alpha: 1), blue = NSColor(deviceRed: 0, green: 0, blue: 1, alpha: 1)
    func edge(_ draw: () -> Void) -> [Int]? {
      Icons.edgeColor(Item(kind: .button, picture("", draw))).map { [$0.redComponent, $0.greenComponent, $0.blueComponent].map { Int(($0 * 255).rounded()) } }
    }
    check(edge { fill(yellow, 0, 0, 40, 40); fill(blue, 1, 1, 38, 38) } == [255, 204, 0], "a plain edge gives its color")
    check(edge { fill(yellow, 0, 10, 40, 20); fill(blue, 5, 15, 30, 10) } == [255, 204, 0], "transparent bands of a wide picture are skipped")
    check(edge { fill(yellow, 0, 0, 40, 40); fill(blue, 39, 20, 1, 1) } == nil, "one different edge pixel: no color")
    check(edge { yellow.setFill(); NSBezierPath(ovalIn: NSRect(x: 0, y: 0, width: 40, height: 40)).fill() } == nil, "a round picture: no color")
    check(edge { fill(yellow, 0, 0, 40, 40); fill(.clear, 10, 10, 20, 20) } == nil, "a cut-out logo: no color")

    let item = ItemNode(picture("", {}))
    item.iconScale = 1.6
    check(item.copy().iconScale == 1.6, "picture size is kept in the file")
    item.iconScale = 1
    check(item.json["iconScale"] == nil && ItemNode(["iconScale": 50]).iconScale == 1.6, "normal size is not written, absurd sizes are limited")
  }

  static func checks() {
    pictureChecks()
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
