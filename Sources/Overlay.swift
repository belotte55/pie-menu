import AppKit
import Carbon.HIToolbox

// The pie menu itself: a transparent, non-activating panel over the screen under the
// pointer. Non-activating means the app you were in stays frontmost, so simulated hotkeys
// and pasted text land there.

final class OverlayPanel: NSPanel {
  override var canBecomeKey: Bool { true }
}

@MainActor
final class Overlay {
  enum Target: Equatable { case center, parent, child(Int) }

  struct Level {
    let item: Item
    var center: CGPoint
    let angles: [Double]
    let parentAngle: Double?
  }

  unowned let app: AppController
  let panel: OverlayPanel
  let view: OverlayView
  private(set) var levels: [Level] = []
  private(set) var hovered: Target = .center
  private(set) var pointer: CGPoint = .zero
  /// Set by the self-test so the real mouse cannot interfere with scripted input.
  var ignoresRealInput = false
  private var menu: Menu?
  /// Names of the menus reached through redirects, to recognise "back" redirects.
  private var history: [String] = []

  enum Kind { case folder, back, action }

  /// Folder: a submenu or a redirect to another menu. Back: a redirect to the menu we came from.
  func kind(of item: Item) -> Kind {
    if !item.isButton { return .folder }
    guard let target = item.select?.actions.first(where: { $0["type"] as? String == "open-menu" })?["menu"] as? String
    else { return .action }
    return history.count >= 2 && history[history.count - 2] == target ? .back : .folder
  }
  private var downPoint: CGPoint?
  private var dragging = false
  private var closing = false
  /// A button's actions are running: ignore input so hover, key repeat or a double click can't run them again.
  private var acting = false
  var isVisible: Bool { panel.isVisible && !closing }
  /// The app and pointer when the menu opened, for Kando's {{app_name}}, {{window_name}}, {{pointer_x}}, {{pointer_y}}.
  private(set) var frontApp: NSRunningApplication?
  private(set) var openPointer: CGPoint = .zero

  // Visual sizes (points).
  static let childDistance: CGFloat = 100
  static let childRadius: CGFloat = 28
  static let centerRadius: CGFloat = 46

  init(app: AppController) {
    self.app = app
    panel = OverlayPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                         backing: .buffered, defer: true)
    panel.level = .popUpMenu
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.ignoresMouseEvents = false
    panel.acceptsMouseMovedEvents = true
    panel.hidesOnDeactivate = false
    panel.isReleasedWhenClosed = false
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    view = OverlayView()
    panel.contentView = view
    view.overlay = self
    // The panel only covers one screen: a click elsewhere (other screen, Dock) or ⌘Tab closes the menu.
    NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
      MainActor.assumeIsolated { self?.closeFromOutside() }
    }
    NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                      object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.closeFromOutside() }
    }
  }

  private func closeFromOutside() {
    guard isVisible, !acting, !ignoresRealInput else { return }
    Task { await close() }
  }

  var current: Level? { levels.last }

  // MARK: Opening / closing

  func show(_ menu: Menu) {
    let mouse = NSEvent.mouseLocation
    let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main!
    frontApp = NSWorkspace.shared.frontmostApplication
    // Kando's coordinates: from the top left of the main screen.
    openPointer = CGPoint(x: mouse.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - mouse.y)
    panel.setFrame(screen.frame, display: false)
    view.scale = screen.backingScaleFactor
    self.menu = menu
    history = [menu.root.name]
    closing = false
    acting = false
    dragging = false
    downPoint = nil
    let local = CGPoint(x: mouse.x - screen.frame.minX, y: mouse.y - screen.frame.minY)
    let center = menu.centered ? CGPoint(x: screen.frame.width / 2, y: screen.frame.height / 2) : local
    pointer = local
    levels = [makeLevel(menu.root, at: clamp(center), parentAngle: nil)]
    hovered = .center
    view.refresh()
    panel.alphaValue = 0
    panel.makeKeyAndOrderFront(nil)
    panel.makeFirstResponder(view)
    NSAnimationContext.runAnimationGroup { ctx in
      ctx.duration = app.settings.fadeIn
      panel.animator().alphaValue = 1
    }
    app.sounds.play("openMenu")
  }

  /// Replaces the open menu with another one under the pointer (redirect items), like Kando's showMenu.
  func replace(with menu: Menu) {
    guard current != nil else { return show(menu) }
    self.menu = menu
    if history.count >= 2 && history[history.count - 2] == menu.root.name { history.removeLast() }
    else { history.append(menu.root.name) }
    downPoint = nil
    dragging = false
    levels = [makeLevel(menu.root, at: clamp(pointer), parentAngle: nil)]
    updateHover()
    app.sounds.play("openSubmenu", "selectSubmenu")
  }

  func close() async {
    guard panel.isVisible, !closing else { return }
    closing = true
    app.sounds.play("closeMenu")
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      NSAnimationContext.runAnimationGroup({ ctx in
        ctx.duration = app.settings.fadeOut
        panel.animator().alphaValue = 0
      }, completionHandler: { done.resume() })
    }
    if closing {  // unless show() reopened it meanwhile
      panel.orderOut(nil); levels = []; view.refresh(animated: false)
      app.reloadIfChanged()  // a save made while the menu was open
    }
  }

  func popLevel() {
    guard levels.count > 1 else { return }
    levels.removeLast()
    updateHover()
    app.sounds.play("closeSubmenu", "selectParent")
  }

  private func makeLevel(_ item: Item, at center: CGPoint, parentAngle: Double?) -> Level {
    Level(item: item, center: center,
          angles: computeItemAngles(item.children.map(\.angle), parentAngle: parentAngle),
          parentAngle: parentAngle)
  }

  func clamp(_ p: CGPoint) -> CGPoint {
    let m = Self.childDistance + Self.childRadius + 8
    let b = view.bounds
    return CGPoint(x: min(max(p.x, m), max(m, b.width - m)), y: min(max(p.y, m), max(m, b.height - m)))
  }

  // MARK: Geometry

  static func angle(from a: CGPoint, to b: CGPoint) -> Double {
    let deg = atan2(Double(b.x - a.x), Double(b.y - a.y)) * 180 / .pi  // 0 = up, clockwise
    return deg < 0 ? deg + 360 : deg
  }

  static func direction(_ angle: Double, _ length: CGFloat) -> CGPoint {
    let r = angle * .pi / 180
    return CGPoint(x: CGFloat(sin(r)) * length, y: CGFloat(cos(r)) * length)
  }

  private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

  // MARK: Input (called by the view, and by the self-test)

  func pointerMoved(to p: CGPoint) {
    guard !closing, !acting, let level = current else { return }
    pointer = p
    if let d = downPoint, distance(d, p) > app.settings.dragThreshold { dragging = true }
    updateHover()
    let far = distance(level.center, p) > app.settings.minParentDistance
    // Marking mode: dragging past a submenu opens it. Hover mode: anything far enough is selected.
    if far, hovered != .center {
      if menu?.hoverMode == true && downPoint == nil {
        select(hovered)
      } else if dragging, app.settings.markingMode, case .child(let i) = hovered, !level.item.children[i].isButton {
        select(hovered)
      }
    }
  }

  func pointerDown(at p: CGPoint) {
    guard !closing, !acting else { return }
    downPoint = p
    dragging = false
    pointerMoved(to: p)
  }

  func pointerUp(at p: CGPoint) {
    guard !closing, !acting else { return }
    pointerMoved(to: p)
    let wasDragging = dragging
    downPoint = nil
    dragging = false
    if wasDragging && hovered == .center { return }  // released in the dead zone: cancel the stroke
    select(hovered)
  }

  func key(_ event: NSEvent) {
    guard !closing, let level = current else { return }
    if event.keyCode == 53 || isMenuShortcut(event) { Task { await close() }; return }  // Escape or the shortcut again
    if acting || event.isARepeat { return }
    let names: [UInt16: String] = [51: "Backspace", 36: "Enter", 76: "Enter", 48: "Tab", 49: "Space", 117: "Delete"]
    let name = names[event.keyCode] ?? (event.charactersIgnoringModifiers ?? "")
    func matches(_ k: String?) -> Bool { k.map { $0.caseInsensitiveCompare(name) == .orderedSame } ?? false }

    if matches(level.item.activate?.quickSelectKey) { return select(.center) }
    if let i = level.item.children.firstIndex(where: { matches($0.quickSelectKey) }) { select(.child(i)) }
  }

  /// In case the key reaches the menu window instead of the global hot key.
  private func isMenuShortcut(_ event: NSEvent) -> Bool {
    guard let shortcut = menu?.shortcut, let (code, mods) = app.parseAccelerator(shortcut), event.keyCode == code
    else { return false }
    let f = event.modifierFlags
    let eventMods = (f.contains(.command) ? UInt32(cmdKey) : 0) | (f.contains(.control) ? UInt32(controlKey) : 0)
      | (f.contains(.option) ? UInt32(optionKey) : 0) | (f.contains(.shift) ? UInt32(shiftKey) : 0)
    return eventMods == mods
  }

  private func updateHover() {
    guard let level = current else { return }
    var target = Target.center
    if distance(level.center, pointer) > app.settings.centerDeadZone {
      let a = Self.angle(from: level.center, to: pointer)
      var best = Double.infinity
      for (i, ca) in level.angles.enumerated() where angularDifference(a, ca) < best {
        best = angularDifference(a, ca); target = .child(i)
      }
      if let pa = level.parentAngle, angularDifference(a, pa) < best { target = .parent }
    }
    if target != hovered {
      hovered = target
      switch target {
      case .center: break
      case .parent: app.sounds.play("hoverParent")
      case .child(let i):
        let button = level.item.children[i].isButton  // Kando 3 names first, then Kando 2 names
        app.sounds.play(button ? "hoverButton" : "hoverSubmenu", button ? "hoverItem" : "hoverSubmenu")
      }
    }
    view.refresh()
  }

  private func select(_ target: Target) {
    guard let level = current else { return }
    switch target {
    case .center:
      if let wf = level.item.activate { act(wf.actions) }
    case .parent:
      popLevel()
    case .child(let i):
      let item = level.item.children[i]
      if item.isButton {
        app.sounds.play("selectButton", "selectItem")
        act(item.select?.actions ?? [])
      } else {
        let a = level.angles[i]
        var c = level.center
        if menu?.anchored != true {
          c = distance(level.center, pointer) > app.settings.minParentDistance
            ? pointer
            : CGPoint(x: level.center.x + Self.direction(a, app.settings.minParentDistance).x,
                      y: level.center.y + Self.direction(a, app.settings.minParentDistance).y)
          c = clamp(c)
        }
        let parentAngle = menu?.anchored == true ? (a + 180).truncatingRemainder(dividingBy: 360)
                                                 : Self.angle(from: c, to: level.center)
        levels.append(makeLevel(item, at: c, parentAngle: parentAngle))
        hovered = .center
        updateHover()
        app.sounds.play("openSubmenu", "selectSubmenu")
        if let wf = item.open { run(wf.actions) }
      }
    }
  }

  private func run(_ actions: [Action]) {
    Task { await app.executor.run(actions) }
  }

  private func act(_ actions: [Action]) {
    acting = true
    Task { await app.executor.run(actions); acting = false }
  }
}

final class OverlayView: NSView {
  weak var overlay: Overlay?
  var scale: CGFloat = 2

  // Core Animation layers, one per visible item. The same item keeps its layer when it moves
  // from child ring to center to parent trail, so every transition is a GPU-interpolated move.
  private var nodes: [ObjectIdentifier: NodeLayer] = [:]
  private var links: [ObjectIdentifier: CAShapeLayer] = [:]
  private let label = CATextLayer()
  private let pointerArc = CAShapeLayer()

  static let labelWidth: CGFloat = 76  // fits inside the center circle below the icon
  static let ease = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)

  init() {
    super.init(frame: .zero)
    wantsLayer = true
    // Nearly-clear layer color so the whole screen catches clicks, without a backing bitmap.
    layer?.backgroundColor = NSColor(white: 0, alpha: 0.01).cgColor

    label.fontSize = 11
    label.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
    label.foregroundColor = NSColor.white.cgColor
    label.alignmentMode = .center
    label.truncationMode = .end
    label.isWrapped = true
    label.bounds = CGRect(x: 0, y: 0, width: Self.labelWidth, height: 15)
    label.zPosition = 100
    layer?.addSublayer(label)

    let r = Overlay.centerRadius + 5
    pointerArc.path = CGPath(ellipseIn: .zero, transform: nil)
    let arc = CGMutablePath()
    arc.addArc(center: .zero, radius: r, startAngle: .pi / 2 + 0.38, endAngle: .pi / 2 - 0.38, clockwise: true)
    pointerArc.path = arc
    pointerArc.fillColor = nil
    pointerArc.strokeColor = NodeLayer.palette(.action).fill
    pointerArc.lineWidth = 3
    pointerArc.lineCap = .round
    pointerArc.opacity = 0
    pointerArc.zPosition = 90
    layer?.addSublayer(pointerArc)
  }
  required init?(coder: NSCoder) { fatalError() }

  // The app is never active, so mouse-moved events need an always-active tracking area.
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    trackingAreas.forEach(removeTrackingArea)
    addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
  }

  override var acceptsFirstResponder: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func mouseMoved(with e: NSEvent) { if overlay?.ignoresRealInput == true { return }; overlay?.pointerMoved(to: convert(e.locationInWindow, from: nil)) }
  override func mouseDragged(with e: NSEvent) { if overlay?.ignoresRealInput == true { return }; overlay?.pointerMoved(to: convert(e.locationInWindow, from: nil)) }
  override func mouseDown(with e: NSEvent) { if overlay?.ignoresRealInput == true { return }; overlay?.pointerDown(at: convert(e.locationInWindow, from: nil)) }
  override func mouseUp(with e: NSEvent) { if overlay?.ignoresRealInput == true { return }; overlay?.pointerUp(at: convert(e.locationInWindow, from: nil)) }
  override func rightMouseDown(with e: NSEvent) { if let o = overlay { Task { await o.close() } } }
  override func keyDown(with e: NSEvent) { overlay?.key(e) }

  private struct Spec {
    let item: Item
    let position: CGPoint
    let radius: CGFloat
    let highlighted: Bool
    let isCenter: Bool
    var kind: Overlay.Kind = .action
    let spawn: CGPoint   // where a newly appearing node grows from
    let home: CGPoint    // where it shrinks back to when it disappears
    let z: CGFloat
  }

  /// Syncs the layers with the overlay state; changes animate unless `animated` is false.
  func refresh(animated: Bool = true) {
    guard let o = overlay, let root = layer else { return }
    var specs: [Spec] = []
    var linkSpecs: [(id: ObjectIdentifier, from: CGPoint, to: CGPoint, spawn: CGPoint)] = []
    let levels = o.levels

    for (i, level) in levels.enumerated() where i < levels.count - 1 {
      let next = levels[i + 1]
      specs.append(Spec(item: level.item, position: level.center, radius: 15,
                        highlighted: o.hovered == .parent && i == levels.count - 2, isCenter: false,
                        kind: .back, spawn: level.center, home: level.center, z: CGFloat(i)))
      linkSpecs.append((ObjectIdentifier(next.item), level.center, next.center, level.center))
    }
    if let level = levels.last {
      let z = CGFloat(levels.count) * 10
      specs.append(Spec(item: level.item, position: level.center, radius: Overlay.centerRadius, highlighted: false,
                        isCenter: true, spawn: level.center, home: level.center, z: z))
      for (i, child) in level.item.children.enumerated() {
        let d = Overlay.direction(level.angles[i], Overlay.childDistance)
        let hot = o.hovered == .child(i)
        specs.append(Spec(item: child, position: CGPoint(x: level.center.x + d.x, y: level.center.y + d.y),
                          radius: hot ? Overlay.childRadius * 1.18 : Overlay.childRadius, highlighted: hot,
                          isCenter: false, kind: o.kind(of: child), spawn: level.center, home: level.center, z: z + (hot ? 2 : 1)))
      }
    }

    let structural = Set(specs.map { ObjectIdentifier($0.item) }) != Set(nodes.keys)
    CATransaction.begin()
    CATransaction.setDisableActions(!animated)
    CATransaction.setAnimationDuration(structural ? 0.3 : 0.24)
    CATransaction.setAnimationTimingFunction(Self.ease)

    // Nodes that disappear shrink back into the center they came from.
    let wanted = Set(specs.map { ObjectIdentifier($0.item) })
    for (id, node) in nodes where !wanted.contains(id) {
      nodes[id] = nil
      if animated {
        node.position = node.home
        node.transform = CATransform3DMakeScale(0.2, 0.2, 1)
        node.opacity = 0
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { node.removeFromSuperlayer() }
      } else {
        node.removeFromSuperlayer()
      }
    }

    for spec in specs {
      let id = ObjectIdentifier(spec.item)
      let node: NodeLayer
      if let existing = nodes[id] {
        node = existing
      } else {
        node = NodeLayer(icon: Icons.cgImage(spec.item, side: 2 * NodeLayer.base * 0.62, scale: scale), scale: scale,
                         fill: Icons.edgeColor(spec.item)?.cgColor, iconScale: spec.item.iconScale)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        node.position = spec.spawn
        node.transform = CATransform3DMakeScale(0.2, 0.2, 1)
        node.opacity = 0
        CATransaction.commit()
        root.insertSublayer(node, below: pointerArc)  // order matches zPosition: links < nodes < arc < label
        nodes[id] = node
      }
      node.home = spec.home
      node.zPosition = spec.z
      node.position = spec.position
      node.opacity = 1
      node.apply(radius: spec.radius, highlighted: spec.highlighted, isCenter: spec.isCenter, kind: spec.kind)
    }

    // Connector lines between the centers of the opened menus.
    let wantedLinks = Set(linkSpecs.map(\.id))
    for (id, link) in links where !wantedLinks.contains(id) {
      links[id] = nil
      link.removeFromSuperlayer()
    }
    for spec in linkSpecs {
      let path = CGMutablePath()
      path.move(to: spec.from)
      path.addLine(to: spec.to)
      let link: CAShapeLayer
      if let existing = links[spec.id] {
        link = existing
      } else {
        link = CAShapeLayer()
        link.strokeColor = NSColor(white: 0.9, alpha: 0.5).cgColor
        link.lineWidth = 3
        link.lineCap = .round
        link.zPosition = -1
        let start = CGMutablePath()
        start.move(to: spec.from)
        start.addLine(to: spec.spawn)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        link.path = start
        CATransaction.commit()
        root.insertSublayer(link, at: 0)
        links[spec.id] = link
      }
      link.path = path
    }

    // Name of what would be selected, under the center icon.
    if let level = levels.last {
      var text = level.item.name
      switch o.hovered {
      case .child(let i): text = level.item.children[i].name
      case .parent: text = levels[levels.count - 2].item.name
      case .center: break
      }
      if (label.string as? String) != text {
        let fade = CATransition()
        fade.type = .fade
        fade.duration = 0.12
        label.add(fade, forKey: "text")
        label.string = text
        // Up to two lines inside the center circle; smaller type when the name needs it.
        for size: CGFloat in [11, 10, 9] {
          let font = NSFont.systemFont(ofSize: size, weight: .semibold)
          let h = (text as NSString).boundingRect(with: CGSize(width: Self.labelWidth, height: 100),
                                                  options: .usesLineFragmentOrigin, attributes: [.font: font]).height
          label.font = font
          label.fontSize = size
          label.bounds.size.height = min(ceil(h), ceil(font.boundingRectForFont.height * 2))
          if h <= font.boundingRectForFont.height * 2 { break }
        }
      }
      label.contentsScale = scale
      // Top of the label stays just under the icon, whether it has one or two lines.
      label.position = CGPoint(x: level.center.x, y: level.center.y - 8 - label.bounds.height / 2)
      label.opacity = 1
    } else {
      label.opacity = 0
    }
    CATransaction.commit()
    updatePointer(animated: animated)
  }

  /// The accent arc on the center ring that points at the cursor; follows it without lag.
  func updatePointer(animated: Bool = true) {
    guard let o = overlay, let level = o.current else { pointerArc.opacity = 0; return }
    let dx = o.pointer.x - level.center.x, dy = o.pointer.y - level.center.y
    let outside = hypot(dx, dy) > 12
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    pointerArc.position = level.center
    pointerArc.transform = CATransform3DMakeRotation(-CGFloat(Overlay.angle(from: level.center, to: o.pointer)) * .pi / 180, 0, 0, 1)
    CATransaction.commit()
    CATransaction.begin()
    CATransaction.setDisableActions(!animated)
    CATransaction.setAnimationDuration(0.12)
    pointerArc.opacity = outside ? 1 : 0
    switch o.hovered {
    case .child(let i): pointerArc.strokeColor = NodeLayer.palette(o.kind(of: level.item.children[i])).fill
    case .parent: pointerArc.strokeColor = NodeLayer.palette(.back).fill
    case .center: break
    }
    CATransaction.commit()
  }
}

/// One item: a circle with its icon. Laid out at the center size and scaled down for
/// children and trail dots, so size changes are smooth transform animations.
final class NodeLayer: CALayer {
  private let shadow = CALayer()
  private let circle = CALayer()  // clips the icon; its border is drawn over it
  private let icon = CALayer()
  private let fill: CGColor?
  private let iconScale: CGFloat
  var home: CGPoint = .zero

  static let base: CGFloat = 46  // == Overlay.centerRadius
  private static let bg = NSColor(white: 0.11, alpha: 0.94).cgColor
  private static let restBorder = NSColor(white: 1, alpha: 0.16).cgColor

  /// Per kind: hover fill (toned down toward the background so it is clear but not loud)
  /// and the thin ring shown at rest. Change the base colors here.
  static func palette(_ kind: Overlay.Kind) -> (fill: CGColor, ring: CGColor) {
    let base: NSColor
    switch kind {
    case .folder: base = .systemBlue
    case .back: base = .systemGray
    case .action: base = .controlAccentColor
    }
    let fill = base.blended(withFraction: 0.5, of: NSColor(white: 0.16, alpha: 1))!.withAlphaComponent(0.96)
    return (fill.cgColor, base.withAlphaComponent(0.7).cgColor)
  }

  init(icon image: CGImage?, scale: CGFloat, fill: CGColor?, iconScale: Double) {
    self.fill = fill
    self.iconScale = iconScale
    super.init()
    let b = Self.base
    bounds = CGRect(x: 0, y: 0, width: 2 * b, height: 2 * b)
    shadow.frame = bounds
    shadow.shadowColor = NSColor.black.cgColor
    shadow.shadowOpacity = 0.35
    shadow.shadowRadius = 10
    shadow.shadowOffset = CGSize(width: 0, height: -3)
    shadow.shadowPath = CGPath(ellipseIn: bounds, transform: nil)
    addSublayer(shadow)
    circle.frame = bounds
    circle.masksToBounds = true
    circle.cornerRadius = b
    circle.backgroundColor = Self.bg
    circle.borderWidth = 1.2
    circle.borderColor = NSColor(white: 1, alpha: 0.16).cgColor
    addSublayer(circle)

    icon.contents = image
    icon.contentsGravity = .resizeAspect
    icon.contentsScale = scale
    circle.addSublayer(icon)
  }
  override init(layer: Any) {
    fill = (layer as? NodeLayer)?.fill
    iconScale = (layer as? NodeLayer)?.iconScale ?? 1
    super.init(layer: layer)
  }
  required init?(coder: NSCoder) { fatalError() }

  func apply(radius: CGFloat, highlighted: Bool, isCenter: Bool, kind: Overlay.Kind) {
    let s = radius / Self.base
    transform = CATransform3DMakeScale(s, s, 1)
    let colors = Self.palette(kind)
    // The center stays dark and its icon small: the white label is there.
    let fill = isCenter ? nil : fill
    // A picture that hides the circle shows the hover on the ring instead.
    let ringHover = highlighted && (fill != nil || iconScale > 1)
    circle.backgroundColor = fill ?? (highlighted ? colors.fill : Self.bg)
    circle.borderColor = isCenter ? Self.restBorder : ringHover ? colors.fill : colors.ring
    circle.borderWidth = isCenter ? 1.2 : ringHover ? 6 : 2.5  // scaled down with the node: ~1.5 pt on a child
    let b = Self.base
    // In the center the icon sits above the label; elsewhere it fills the circle.
    let side = isCenter ? b * 0.7 : 2 * b * 0.62 * iconScale
    icon.frame = CGRect(x: b - side / 2, y: b - side / 2 + (isCenter ? b * 0.28 : 0), width: side, height: side)
  }
}
