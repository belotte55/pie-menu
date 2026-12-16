import AppKit

// `PieMenu --selftest <snapshot dir>`: drives the real overlay with scripted pointer input.
// Always forces dry-run, so no command of the real menus is executed.

@MainActor
enum SelfTest {
  static var failures = 0

  static func check(_ ok: Bool, _ what: String) {
    print(ok ? "ok   " : "FAIL ", what)
    if !ok { failures += 1 }
  }

  static func run(_ app: AppController) {
    precondition(dryRun, "selftest must run with PIEMENU_DRY_RUN=1")
    let args = CommandLine.arguments
    let outDir = args.firstIndex(of: "--selftest").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
    Task {
      await scenario(app, outDir: outDir)
      print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
      if let hold = ProcessInfo.processInfo.environment["PIEMENU_SELFTEST_HOLD"], let s = Double(hold) {
        await sleep(ms: s * 1000)  // lets `footprint` measure the app after menus were used
      }
      exit(failures == 0 ? 0 : 1)
    }
  }

  static func point(_ o: Overlay, angle: Double, distance: CGFloat) -> CGPoint {
    let c = o.current!.center
    let d = Overlay.direction(angle, distance)
    return CGPoint(x: c.x + d.x, y: c.y + d.y)
  }

  @discardableResult
  static func click(_ o: Overlay, childNamed name: String) -> CGPoint {
    guard let level = o.current, let i = level.item.children.firstIndex(where: { $0.name == name }) else {
      check(false, "child \(name) exists"); return .zero
    }
    let p = point(o, angle: level.angles[i], distance: 90)
    o.pointerMoved(to: p); o.pointerDown(at: p); o.pointerUp(at: p)
    return p
  }

  static func snapshot(_ o: Overlay, _ name: String, _ dir: String?) {
    guard let dir, let c = o.current?.center, let layer = o.view.layer else { return }
    o.view.refresh(animated: false)
    let side: CGFloat = 440, scale: CGFloat = 2
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(side * scale), pixelsHigh: Int(side * scale),
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let ctx = NSGraphicsContext(bitmapImageRep: rep)?.cgContext else { return }
    ctx.setFillColor(NSColor(white: 0.55, alpha: 1).cgColor)  // mid-gray "desktop"
    ctx.fill(CGRect(x: 0, y: 0, width: side * scale, height: side * scale))
    ctx.scaleBy(x: scale, y: scale)
    ctx.translateBy(x: side / 2 - c.x, y: side / 2 - c.y)
    layer.render(in: ctx)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
  }

  static func scenario(_ app: AppController, outDir: String?) async {
    // Shortcut parsing.
    check(app.parseAccelerator("F13")! == (0x69, 0), "F13 parses")
    check(app.parseAccelerator("§")! == (0x0A, 0), "§ parses")
    let k = app.parseAccelerator("CommandOrControl+Shift+K")!
    check(k.0 == 0x28 && k.1 == UInt32(256 | 512), "CommandOrControl+Shift+K parses")

    // Real menus: Home -> redirect to Tools -> command closes the menu.
    let o = app.overlay
    o.ignoresRealInput = true
    guard let home = app.menus.first(where: { $0.root.name == "Home" }) else { return check(false, "Home menu loaded") }
    check(app.menus.count >= 6, "menus loaded (\(app.menus.count))")
    o.show(home)
    await sleep(ms: 300)
    snapshot(o, "1-home", outDir)
    let clicked = click(o, childNamed: "Tools")
    await sleep(ms: 100)
    check(o.current?.item.name == "Tools", "redirect opened Tools")
    // Compared with the click point: the real mouse also sends events while the test runs.
    let expected = o.clamp(clicked)  // kept on screen when the real cursor is near an edge
    check(hypot(o.current!.center.x - expected.x, o.current!.center.y - expected.y) < 1,
          "redirected menu opens where the pointer was")
    if let home = o.current?.item.children.first(where: { $0.name == "Home" }),
       let iterm = o.current?.item.children.first(where: { $0.name == "iTerm" }) {
      check(o.kind(of: home) == .back && o.kind(of: iterm) == .action, "Home redirect is a back button, iTerm an action")
    }
    check(o.current?.angles.map { Int($0.rounded()) % 360 } == [90, 150, 225, 300, 0], "Tools keeps its fixed angles")
    snapshot(o, "2-tools", outDir)
    app.openMenu(named: "APIs")  // base64 PNG icons
    await sleep(ms: 50)
    snapshot(o, "2b-apis", outDir)
    app.openMenu(named: "Restart APIs")  // long names: label wraps on two lines
    if let i = o.current?.item.children.firstIndex(where: { $0.name == "Restart APIs - PROD" }) {
      o.pointerMoved(to: point(o, angle: o.current!.angles[i], distance: 90))
    }
    await sleep(ms: 50)
    snapshot(o, "2c-restart", outDir)
    app.openMenu(named: "Tools")
    click(o, childNamed: "iTerm")
    await sleep(ms: 500)
    check(!o.isVisible, "command item closed the menu (dry-run)")

    // Nested submenu built from the Kando 2 format: open by click, go back via center, then marking-mode drag.
    let v1: [String: Any] = [
      "type": "submenu", "name": "Root", "icon": "home", "iconTheme": "material-symbols-rounded", "children": [
        ["type": "uri", "name": "Site", "icon": "public", "iconTheme": "material-symbols-rounded", "data": ["uri": "https://example.com"]],
        ["type": "submenu", "name": "Sub", "icon": "folder", "iconTheme": "material-symbols-rounded", "children": [
          ["type": "text", "name": "Paste", "icon": "content_paste", "iconTheme": "material-symbols-rounded", "data": ["text": "hi"]],
          ["type": "hotkey", "name": "Copy", "icon": "content_copy", "iconTheme": "material-symbols-rounded", "data": ["hotkey": "MetaLeft+KeyC"]],
        ]],
        ["type": "macro", "name": "Macro", "icon": "keyboard", "iconTheme": "material-symbols-rounded", "data": ["macro": []]],
      ]]
    let url = URL(fileURLWithPath: NSTemporaryDirectory() + "piemenu-selftest.json")
    try? JSONSerialization.data(withJSONObject: ["menus": [["root": v1, "shortcut": ""]]]).write(to: url)
    let test = try! loadMenus(from: url)[0]

    o.show(test)
    await sleep(ms: 250)
    check(o.kind(of: o.current!.item.children[1]) == .folder, "submenu is a folder")
    click(o, childNamed: "Sub")
    check(o.levels.count == 2 && o.current?.item.name == "Sub", "click opens submenu")
    snapshot(o, "3-submenu", outDir)
    let c = o.current!.center
    o.pointerMoved(to: c); o.pointerDown(at: c); o.pointerUp(at: c)
    await sleep(ms: 50)
    check(o.levels.count == 1, "center click goes back to parent")

    // Marking mode: press, drag through "Sub" past minParentDistance, release on "Copy".
    let subIndex = o.current!.item.children.firstIndex { $0.name == "Sub" }!
    let start = o.current!.center
    o.pointerDown(at: start)
    for d in stride(from: CGFloat(20), through: 170, by: 30) {
      o.pointerMoved(to: point(o, angle: o.levels[0].angles[subIndex], distance: d))
      if o.levels.count == 2 { break }
    }
    check(o.levels.count == 2, "dragging through a submenu opens it")
    let copyIndex = o.current!.item.children.firstIndex { $0.name == "Copy" }!
    let target = point(o, angle: o.current!.angles[copyIndex], distance: 80)
    o.pointerMoved(to: target)
    o.pointerUp(at: target)
    await sleep(ms: 500)
    check(!o.isVisible, "releasing on a hotkey item selects it and closes")

    // Pressing the menu's own shortcut (§ on Home) again closes it.
    if let (code, _) = app.parseAccelerator(home.shortcut),
       let ev = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                 context: nil, characters: "§", charactersIgnoringModifiers: "§", isARepeat: false, keyCode: code) {
      o.show(home)
      await sleep(ms: 250)
      o.key(ev)
      await sleep(ms: 400)
      check(!o.isVisible, "pressing the shortcut again closes the menu")
    } else {
      check(false, "Home has a parsable shortcut")
    }
  }
}
