import SwiftUI
import AppKit

// The menu editor window: menus on the left, a live preview of the selected menu with its
// item list below, and an inspector for the selected item on the right.

enum Theme {
  static let background = Color(red: 0.05, green: 0.05, blue: 0.06)
  static let panel = Color(red: 0.11, green: 0.11, blue: 0.12)
  static let stroke = Color.white.opacity(0.07)
  static let field = Color.white.opacity(0.06)
  static let text = Color.white.opacity(0.94)
  static let dim = Color.white.opacity(0.55)
  static let faint = Color.white.opacity(0.30)
  static let accent = Color(red: 0.25, green: 0.85, blue: 0.70)
  static let node = [Color(red: 0.17, green: 0.17, blue: 0.19), Color(red: 0.13, green: 0.13, blue: 0.15)]
}

extension Preset {
  var color: Color {
    switch self {
    case .command: Color(red: 0.20, green: 0.78, blue: 0.47)
    case .openMenu: Color(red: 0.27, green: 0.56, blue: 1.0)
    case .submenu: Color(red: 0.62, green: 0.43, blue: 1.0)
    case .hotkey: Color(red: 1.0, green: 0.58, blue: 0.20)
    case .text: Color(red: 0.97, green: 0.36, blue: 0.56)
    case .url: Color(red: 0.13, green: 0.74, blue: 0.86)
    case .file: Color(red: 0.95, green: 0.75, blue: 0.15)
    case .custom: Color(white: 0.55)
    }
  }
}

@MainActor
@Observable
final class EditorState {
  var doc: ConfigDocument
  var menuID: MenuNode.ID?
  /// Submenus opened in the preview, from the root down.
  var path: [ItemNode] = []
  var selection: Set<ItemNode.ID> = []
  /// The selected item when there is exactly one.
  var selectedID: ItemNode.ID? {
    get { selection.count == 1 ? selection.first : nil }
    set { selection = newValue.map { [$0] } ?? [] }
  }
  static var pasteboard = NSPasteboard.general  // the checks use their own
  static let pasteboardType = NSPasteboard.PasteboardType("local.piemenu.items")
  var saved = true
  var onTest: (Int) -> Void = { _ in }
  var onImport: () -> Void = {}
  var onExport: () -> Void = {}

  init(doc: ConfigDocument) {
    self.doc = doc
    menuID = doc.menus.first?.id
  }

  var menu: MenuNode? { doc.menus.first { $0.id == menuID } }
  var parent: ItemNode? { path.last ?? menu?.root }
  var selected: ItemNode? { parent?.children.first { $0.id == selectedID } }
  /// In menu order.
  var selectedItems: [ItemNode] { parent?.children.filter { selection.contains($0.id) } ?? [] }
  var firstMenuName: String { doc.menus.first?.root.name ?? "" }

  func selectMenu(_ m: MenuNode?) { menuID = m?.id; path = []; selectedID = nil }
  func open(_ item: ItemNode) { path.append(item); selectedID = nil }

  func replace(_ d: ConfigDocument) {
    let index = doc.menus.firstIndex { $0.id == menuID } ?? 0
    doc = d
    selectMenu(d.menus.indices.contains(index) ? d.menus[index] : d.menus.first)
  }

  // MARK: Angles (same rules as the overlay)

  /// The direction the current submenu was entered from, like the overlay computes it.
  var parentAngle: Double? {
    guard var node = menu?.root else { return nil }
    var angle: Double?
    for sub in path {
      let a = computeItemAngles(fixFixedAngles(node.children.map(\.angle)), parentAngle: angle)
      guard let i = node.children.firstIndex(where: { $0 === sub }) else { return nil }
      angle = (a[i] + 180).truncatingRemainder(dividingBy: 360)
      node = sub
    }
    return angle
  }

  func angles(_ parent: ItemNode) -> [Double] {
    computeItemAngles(fixFixedAngles(parent.children.map(\.angle)), parentAngle: parentAngle)
  }

  /// Fixes \`item\` at \`angle\` and reorders its siblings by direction, since the overlay ignores fixed angles
  /// that are not increasing in item order.
  func place(_ item: ItemNode, at angle: Double) {
    guard let parent, let i = parent.children.firstIndex(where: { $0 === item }) else { return }
    var shown = angles(parent).map { $0.truncatingRemainder(dividingBy: 360) }
    shown[i] = angle
    item.angle = angle
    let order = parent.children.indices.sorted { (shown[$0], $0) < (shown[$1], $1) }
    if order != Array(parent.children.indices) { parent.children = order.map { parent.children[$0] } }
  }

  // MARK: Edits

  func addItem() {
    guard let parent else { return }
    let item = ItemNode.new(.command, firstMenu: firstMenuName)
    parent.children.append(item)
    selectedID = item.id
  }

  func duplicate(_ items: [ItemNode]) {
    guard let parent, let last = items.last, let i = parent.children.firstIndex(where: { $0 === last }) else { return }
    let copies = items.map { $0.copy() }
    copies.forEach { $0.angle = nil }
    parent.children.insert(contentsOf: copies, at: i + 1)
    selection = Set(copies.map(\.id))
  }

  func delete(_ items: [ItemNode]) {
    guard let parent else { return }
    parent.children.removeAll { child in items.contains { $0 === child } }
    selection = []
  }

  /// Each item is copied with the angle it is shown at, fixed or not, so that pasting keeps its position.
  func copySelection() {
    guard let parent, !selectedItems.isEmpty else { return }
    let items = zip(parent.children, angles(parent)).filter { selection.contains($0.0.id) }.map { item, angle in
      var d = item.json
      d["angle"] = angle.rounded().truncatingRemainder(dividingBy: 360)
      return d
    }
    guard let data = try? JSONSerialization.data(withJSONObject: items) else { return }
    Self.pasteboard.clearContents()
    Self.pasteboard.setData(data, forType: Self.pasteboardType)
  }

  /// Into the menu or submenu shown, at the angles the items were copied from. An item whose place is taken by
  /// a fixed item or the way back becomes automatic, next to it: the overlay ignores a repeated angle.
  func paste() {
    guard let parent, let data = Self.pasteboard.data(forType: Self.pasteboardType),
          let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
    let pasted = items.map(ItemNode.init)
    let taken = (parent.children.map(\.angle) + [parentAngle]).compactMap { $0 }
    // In order of direction, as in `place`.
    let all = zip(parent.children, angles(parent)).map { ($0, $1.truncatingRemainder(dividingBy: 360)) } + pasted.map { ($0, $0.angle ?? 0) }
    for item in pasted { if let a = item.angle, taken.contains(where: { angularDifference($0, a) < 1 }) { item.angle = nil } }
    parent.children = all.enumerated().sorted { ($0.element.1, $0.offset) < ($1.element.1, $1.offset) }.map(\.element.0)
    selection = Set(pasted.map(\.id))
  }

  func addMenu() {
    let m = MenuNode.new(named: doc.freeName("Nouveau menu"))
    doc.menus.append(m)
    selectMenu(m)
  }

  func duplicate(_ m: MenuNode) {
    let copy = MenuNode(m.json)
    copy.root.name = doc.freeName(m.root.name + " copie")
    copy.savedName = copy.root.name
    copy.shortcut = ""
    doc.menus.insert(copy, at: (doc.menus.firstIndex { $0 === m } ?? doc.menus.count - 1) + 1)
    selectMenu(copy)
  }

  func delete(_ m: MenuNode) {
    doc.menus.removeAll { $0 === m }
    if menuID == m.id { selectMenu(doc.menus.first) }
  }
}

struct EditorView: View {
  @Bindable var state: EditorState

  var body: some View {
    HStack(spacing: 14) {
      Sidebar(state: state).frame(width: 220)
      VStack(spacing: 12) {
        TopBar(state: state)
        if let parent = state.parent {
          PieCanvas(state: state, parent: parent).card(radius: 24)
          ItemList(state: state, parent: parent).frame(height: 236).card(radius: 20)
        } else {
          Spacer()
        }
      }
      .frame(maxWidth: .infinity)
      Inspector(state: state).frame(width: 330).card(radius: 24)
    }
    .padding(.horizontal, 14).padding(.bottom, 14).padding(.top, 12)
    .background(Background())
    .ignoresSafeArea()
    .foregroundStyle(Theme.text)
    .environment(\.colorScheme, .dark)
    .tint(Theme.accent)
  }
}

struct Background: View {
  var body: some View {
    ZStack {
      Theme.background
      RadialGradient(colors: [Theme.accent.opacity(0.10), .clear], center: UnitPoint(x: 0.42, y: 0.38), startRadius: 0, endRadius: 520)
    }
  }
}

struct Card: ViewModifier {
  let radius: CGFloat
  func body(content: Content) -> some View {
    content
      .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
      .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Theme.panel)
        .shadow(color: .black.opacity(0.35), radius: 20, y: 6))
      .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Theme.stroke))
  }
}
extension View { func card(radius: CGFloat) -> some View { modifier(Card(radius: radius)) } }

extension View {
  func fieldBackground() -> some View {
    padding(.horizontal, 12).padding(.vertical, 9)
      .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.field))
  }
}

// MARK: Sidebar

struct Sidebar: View {
  @Bindable var state: EditorState
  @State private var confirmDelete: MenuNode?

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 9) {
        PieLogo().frame(width: 22, height: 22)
        Text("PieMenu").font(.system(size: 16, weight: .bold, design: .rounded))
      }
      .padding(.horizontal, 10).padding(.top, 40).padding(.bottom, 22)
      Text("Menus").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.faint)
        .padding(.horizontal, 10).padding(.bottom, 8)
      ScrollView {
        VStack(spacing: 4) {
          ForEach(state.doc.menus) { m in
            Button { state.selectMenu(m) } label: { MenuRow(menu: m, selected: m.id == state.menuID) }
              .buttonStyle(.plain)
              .accessibilityLabel("Menu \(m.root.name)")
              .accessibilityAddTraits(m.id == state.menuID ? .isSelected : [])
              .contextMenu {
                Button("Dupliquer") { state.duplicate(m) }
                Button("Supprimer…", role: .destructive) { confirmDelete = m }
              }
          }
        }
      }
      Spacer(minLength: 0)
      HStack(spacing: 14) {
        Button("Importer…") { state.onImport() }.help("Remplacer les menus par ceux d'un fichier (export PieMenu ou menus.json de Kando)")
        Button("Exporter…") { state.onExport() }.help("Enregistrer les menus et réglages dans un fichier")
        Spacer()
        Button("v\(Updater.current)") { Task { await Updater.check(manual: true) } }.help("Rechercher des mises à jour")
      }
      .buttonStyle(.plain).font(.system(size: 11.5)).foregroundStyle(Theme.faint)
      .padding(.horizontal, 10).padding(.bottom, 4)
      Button { state.addMenu() } label: {
        HStack(spacing: 8) {
          Image(systemName: "plus").font(.system(size: 11, weight: .bold))
            .frame(width: 22, height: 22).background(Circle().fill(Theme.field))
          Text("Nouveau menu").font(.system(size: 13, weight: .medium))
        }
        .foregroundStyle(Theme.dim).padding(10).contentShape(Rectangle())
      }.buttonStyle(.plain)
    }
    .confirmationDialog("Supprimer le menu « \(confirmDelete?.root.name ?? "") » ?", isPresented: Binding(
      get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } })) {
      Button("Supprimer", role: .destructive) { if let m = confirmDelete { state.delete(m) } }
    } message: {
      Text(removalNote(confirmDelete?.root.children.count ?? 0))
    }
  }
}

struct PieLogo: View {
  var body: some View {
    ZStack {
      // Same drawing as the app icon: a ring, six items, the top right one selected.
      ForEach(0..<6) { i in
        Circle().fill(i == 1 ? Theme.accent : Theme.dim.opacity(0.6)).frame(width: i == 1 ? 6.5 : 5, height: i == 1 ? 6.5 : 5)
          .offset(y: -8.5).rotationEffect(.degrees(Double(i) * 60))
      }
      Circle().strokeBorder(Theme.accent, lineWidth: 1.6).frame(width: 8, height: 8)
    }
  }
}

struct MenuRow: View {
  let menu: MenuNode
  let selected: Bool

  var body: some View {
    HStack(spacing: 10) {
      IconView(item: menu.root, size: 16, tint: selected ? .black.opacity(0.8) : Theme.text)
        .frame(width: 32, height: 32)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(selected ? Theme.accent : Theme.field))
      VStack(alignment: .leading, spacing: 1) {
        Text(menu.root.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
        Text(count(menu.root.children.count)).font(.system(size: 11)).foregroundStyle(Theme.dim)
      }
      Spacer(minLength: 4)
      if !menu.shortcut.isEmpty { KeyCaps(accelerator: menu.shortcut, small: true) }
    }
    .padding(6)
    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(selected ? Theme.panel : .clear)
      .shadow(color: .black.opacity(selected ? 0.3 : 0), radius: 8, y: 2))
    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(selected ? Theme.stroke : .clear))
    .contentShape(Rectangle())
  }
}

func count(_ n: Int) -> String { n == 0 ? "Vide" : n == 1 ? "1 élément" : "\(n) éléments" }
func removalNote(_ n: Int) -> String {
  (n == 0 ? "Il est vide." : n == 1 ? "Son élément sera supprimé." : "Ses \(n) éléments seront supprimés.") + " ⌘Z pour annuler."
}

// MARK: Top bar

struct TopBar: View {
  @Bindable var state: EditorState

  var body: some View {
    HStack(spacing: 4) {
      if let menu = state.menu {
        crumb(menu.root.name, active: state.path.isEmpty) { state.path = []; state.selectedID = nil }
        ForEach(Array(state.path.enumerated()), id: \.element.id) { i, item in
          Image(systemName: "chevron.compact.right").font(.system(size: 13)).foregroundStyle(Theme.faint)
          crumb(item.name, active: i == state.path.count - 1) {
            state.path = Array(state.path.prefix(i + 1)); state.selectedID = nil
          }
        }
      }
      Spacer()
      HStack(spacing: 6) {
        Image(systemName: state.saved ? "checkmark.circle.fill" : "circle.dotted").font(.system(size: 12))
        Text(state.saved ? "Enregistré" : "Enregistrement…").font(.system(size: 12))
      }
      .foregroundStyle(Theme.dim).padding(.trailing, 10)
      Button { if let i = state.doc.menus.firstIndex(where: { $0.id == state.menuID }) { state.onTest(i) } } label: {
        HStack(spacing: 7) {
          Image(systemName: "play.fill").font(.system(size: 10))
          Text("Tester le menu").font(.system(size: 12.5, weight: .semibold))
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(Capsule().fill(LinearGradient(colors: [Theme.accent, Theme.accent.opacity(0.78)], startPoint: .top, endPoint: .bottom)))
        .shadow(color: Theme.accent.opacity(0.4), radius: 10, y: 3)
        .foregroundStyle(.black.opacity(0.85))
      }
      .buttonStyle(.plain)
      .help("Ouvre ce menu sous le pointeur (⌘T)")
      .keyboardShortcut("t", modifiers: .command)
      .disabled(state.menu == nil)
    }
    .frame(height: 40)
  }

  private func crumb(_ title: String, active: Bool, _ go: @escaping () -> Void) -> some View {
    Button(action: go) {
      Text(title).font(.system(size: active ? 20 : 15, weight: active ? .bold : .medium, design: .rounded))
        .foregroundStyle(active ? Theme.text : Theme.dim).padding(.horizontal, 4).lineLimit(1)
    }.buttonStyle(.plain)
  }
}

// MARK: Pie preview

struct PieCanvas: View {
  @Bindable var state: EditorState
  let parent: ItemNode
  /// The item being dragged and where it is, committed on release.
  @State private var drag: (id: ItemNode.ID, angle: Double)?

  var body: some View {
    GeometryReader { geo in
      let c = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2 + 4)
      let r = max(90, min(geo.size.width, geo.size.height) / 2 * 0.62)
      let angles = state.angles(parent).enumerated().map { i, a in
        parent.children[i].id == drag?.id ? drag!.angle : a
      }
      let sel = parent.children.firstIndex { $0.id == state.selectedID }
      ZStack {
        DotGrid().opacity(0.5)
          .contentShape(Rectangle())
          .onTapGesture { state.selectedID = nil }
        Circle().fill(RadialGradient(colors: [Theme.accent.opacity(0.10), .clear], center: .center, startRadius: 0, endRadius: r * 1.6))
          .frame(width: 3.2 * r, height: 3.2 * r).position(c).allowsHitTesting(false)
        Circle().strokeBorder(Theme.stroke, lineWidth: 1).frame(width: 2 * r, height: 2 * r).position(c).allowsHitTesting(false)
        if let sel {
          let color = Preset.of(parent.children[sel]).color
          Wedge(angle: angles[sel], width: min(90, 360 / Double(max(parent.children.count, 1))))
            .fill(RadialGradient(colors: [color.opacity(0.30), color.opacity(0)], center: .center, startRadius: 50, endRadius: r * 1.3))
            .frame(width: 2.6 * r, height: 2.6 * r).position(c).blur(radius: 6).allowsHitTesting(false)
          Path { $0.move(to: c); $0.addLine(to: point(c, angles[sel], r)) }
            .stroke(color.opacity(0.6), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [2, 5]))
            .allowsHitTesting(false)
        }
        if let back = state.parentAngle {
          Node(item: nil, symbol: "arrow.uturn.backward", label: "Retour", size: 38, selected: false, color: Theme.faint)
            .position(point(c, back, r))
            .onTapGesture { state.path.removeLast(); state.selectedID = nil }
            .help("Revenir au menu parent")
            .accessibilityElement(children: .ignore).accessibilityLabel("Retour").accessibilityAddTraits(.isButton)
            .accessibilityAction { state.path.removeLast(); state.selectedID = nil }
        }
        ForEach(Array(parent.children.enumerated()), id: \.element.id) { i, item in
          let preset = Preset.of(item)
          Node(item: item, symbol: nil, label: item.name, size: 50, selected: state.selection.contains(item.id),
               color: preset.color, folder: preset == .submenu || preset == .openMenu, pinned: item.angle != nil)
            .position(point(c, angles[i], r))
            .onTapGesture(count: 2) { if item.type == "submenu" { state.open(item) } }
            .onTapGesture { state.selectedID = item.id }
            .highPriorityGesture(TapGesture().modifiers(.command).onEnded { state.selection.formSymmetricDifference([item.id]) })
            .accessibilityElement(children: .ignore).accessibilityLabel(item.name)
            .accessibilityValue(preset.title).accessibilityAddTraits(.isButton)
            .accessibilityAction { state.selectedID = item.id }
            .gesture(DragGesture(minimumDistance: 4).onChanged { g in
              state.selectedID = item.id
              let a = Overlay.angle(from: c, to: CGPoint(x: g.location.x, y: 2 * c.y - g.location.y))
              drag = (item.id, (a / 15).rounded() * 15)
            }.onEnded { _ in
              if let d = drag { state.place(item, at: d.angle.truncatingRemainder(dividingBy: 360)) }
              drag = nil
            })
        }
        CenterNode(item: parent, selected: state.selection.isEmpty)
          .position(c)
          .onTapGesture { state.selectedID = nil }
        if parent.children.isEmpty {
          Text("Menu vide : ajoutez un premier élément")
            .font(.system(size: 13)).foregroundStyle(Theme.dim)
            .position(x: c.x, y: c.y + 100)
        }
        HStack {
          Text("Glisser pour placer · double-clic pour ouvrir un sous-menu · ⌘-clic pour en sélectionner plusieurs")
            .font(.system(size: 11)).foregroundStyle(Theme.faint)
          Spacer()
          Button { state.addItem() } label: {
            HStack(spacing: 6) { Image(systemName: "plus").font(.system(size: 11, weight: .bold)); Text("Ajouter") }
              .font(.system(size: 12.5, weight: .semibold))
              .padding(.horizontal, 13).padding(.vertical, 7)
              .background(Capsule().fill(Theme.field)).overlay(Capsule().strokeBorder(Theme.stroke))
              .contentShape(Capsule())
          }
          .buttonStyle(.plain)
          .keyboardShortcut("n", modifiers: .command)
          .help("Ajouter un élément (⌘N)")
        }
        .padding(14)
        .frame(maxHeight: .infinity, alignment: .bottom)
      }
    }
  }

  /// Screen point at an angle (0 = up, clockwise) in SwiftUI's top-left coordinates.
  private func point(_ c: CGPoint, _ angle: Double, _ r: CGFloat) -> CGPoint {
    let d = Overlay.direction(angle, r)
    return CGPoint(x: c.x + d.x, y: c.y - d.y)
  }
}

struct DotGrid: View {
  var body: some View {
    Canvas { ctx, size in
      let step: CGFloat = 22
      for x in stride(from: step / 2, to: size.width, by: step) {
        for y in stride(from: step / 2, to: size.height, by: step) {
          ctx.fill(Path(ellipseIn: CGRect(x: x - 0.8, y: y - 0.8, width: 1.6, height: 1.6)), with: .color(Theme.faint.opacity(0.35)))
        }
      }
    }
  }
}

struct Wedge: Shape {
  let angle: Double, width: Double
  func path(in rect: CGRect) -> Path {
    var p = Path()
    let c = CGPoint(x: rect.midX, y: rect.midY)
    p.move(to: c)
    // SwiftUI angles: 0 = right, clockwise on screen; ours: 0 = up, clockwise.
    p.addArc(center: c, radius: rect.width / 2, startAngle: .degrees(angle - 90 - width / 2),
             endAngle: .degrees(angle - 90 + width / 2), clockwise: false)
    p.closeSubpath()
    return p
  }
}

struct CenterNode: View {
  let item: ItemNode
  let selected: Bool

  var body: some View {
    VStack(spacing: 5) {
      IconView(item: item, size: 30, tint: Theme.text)
      Text(item.name).font(.system(size: 12, weight: .semibold)).lineLimit(2).multilineTextAlignment(.center).frame(width: 90)
    }
    .frame(width: 118, height: 118)
    .background(Circle().fill(LinearGradient(colors: Theme.node, startPoint: .top, endPoint: .bottom)))
    .overlay(Circle().strokeBorder(selected ? Theme.accent : Theme.stroke, lineWidth: selected ? 2.5 : 1))
    .shadow(color: selected ? Theme.accent.opacity(0.35) : .black.opacity(0.4), radius: 18, y: 6)
    .contentShape(Circle())
  }
}

struct Node: View {
  let item: ItemNode?
  let symbol: String?
  let label: String
  let size: CGFloat
  let selected: Bool
  let color: Color
  var folder = false
  var pinned = false

  var body: some View {
    VStack(spacing: 7) {
      ZStack {
        let edge = item.flatMap { Icons.edgeColor($0.drawable) }
        if let edge { Circle().fill(Color(nsColor: edge)) } else {
          Circle().fill(LinearGradient(colors: [color.opacity(selected ? 1 : 0.30), color.opacity(selected ? 0.75 : 0.16)], startPoint: .top, endPoint: .bottom))
        }
        // Same proportions as the overlay.
        if let item { IconView(item: item, size: size * 0.62 * item.iconScale, tint: .white).frame(width: size, height: size).clipShape(Circle()) }
        Circle().strokeBorder(color.opacity(selected ? 1 : 0.55), lineWidth: selected ? 3 : 1.5)
        if let symbol { Image(systemName: symbol).font(.system(size: size * 0.36, weight: .medium)).foregroundStyle(Theme.dim) }
        if folder {
          Image(systemName: "arrow.up.right").font(.system(size: size * 0.16, weight: .heavy))
            .foregroundStyle(.white)
            .frame(width: size * 0.34, height: size * 0.34)
            .background(Circle().fill(color))
            .overlay(Circle().strokeBorder(Color.black.opacity(0.6), lineWidth: 2))
            .offset(x: size * 0.36, y: -size * 0.36)
        }
      }
      .frame(width: size, height: size)
      .compositingGroup()  // one shadow for the whole circle, none around the picture inside
      .shadow(color: selected ? color.opacity(0.55) : .black.opacity(0.35), radius: selected ? 16 : 8, y: 3)
      .scaleEffect(selected ? 1.1 : 1)
      HStack(spacing: 3) {
        if pinned { Image(systemName: "pin.fill").font(.system(size: 8)).foregroundStyle(Theme.faint) }
        Text(label).font(.system(size: 11.5, weight: selected ? .semibold : .medium)).lineLimit(1)
      }
      .foregroundStyle(selected ? Theme.text : Theme.dim).fixedSize()
      .padding(.horizontal, 7).padding(.vertical, 2)
      .background(Capsule().fill(selected ? Theme.field : .clear))
    }
    .offset(y: 12)
    .contentShape(Rectangle())
  }
}

struct IconView: View {
  let item: ItemNode
  let size: CGFloat
  var tint: Color = .white

  var body: some View {
    if let img = Icons.cgImage(item.drawable, side: size, scale: 2) {
      // Glyph icons are drawn white and tinted here; pictures and emoji keep their colors.
      if Icons.glyphThemes.contains(item.iconTheme) {
        Image(decorative: img, scale: 2).renderingMode(.template).resizable().frame(width: size, height: size).foregroundStyle(tint)
      } else {
        Image(decorative: img, scale: 2).resizable().frame(width: size, height: size)
      }
    } else {
      Image(systemName: "questionmark").frame(width: size, height: size)
    }
  }
}

// MARK: Item list

struct ItemList: View {
  @Bindable var state: EditorState
  let parent: ItemNode

  var body: some View {
    List(selection: $state.selection) {
      ForEach(parent.children) { item in
        ItemRow(item: item).tag(item.id)
          .listRowSeparator(.hidden)
          .listRowBackground(Color.clear)
      }
      .onMove { from, to in parent.children.move(fromOffsets: from, toOffset: to) }
      .onDelete { idx in parent.children.remove(atOffsets: idx) }
    }
    .listStyle(.plain)
    .scrollContentBackground(.hidden)
    .contextMenu(forSelectionType: ItemNode.ID.self) { ids in
      let items = parent.children.filter { ids.contains($0.id) }
      if let item = items.first {
        if items.count == 1, item.type == "submenu" { Button("Ouvrir le sous-menu") { state.open(item) } }
        Button("Dupliquer") { state.duplicate(items) }
        Button("Supprimer", role: .destructive) { state.delete(items) }
      }
    } primaryAction: { ids in
      if let item = parent.children.first(where: { ids.contains($0.id) }), item.type == "submenu" { state.open(item) }
    }
    .onDeleteCommand { state.delete(state.selectedItems) }
    .padding(.vertical, 6)
    .overlay { if parent.children.isEmpty { Text("Aucun élément").foregroundStyle(Theme.faint) } }
  }
}

struct ItemRow: View {
  let item: ItemNode

  var body: some View {
    let preset = Preset.of(item)
    HStack(spacing: 12) {
      IconView(item: item, size: 15, tint: .white)
        .frame(width: 28, height: 28)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(preset.color.opacity(0.28)))
      Text(item.name).font(.system(size: 13, weight: .medium)).frame(width: 160, alignment: .leading).lineLimit(1)
      Text(summary(item, preset)).font(.system(size: 12, design: preset == .command ? .monospaced : .default))
        .foregroundStyle(Theme.dim).lineLimit(1)
      Spacer()
      HStack(spacing: 5) {
        Circle().fill(preset.color).frame(width: 6, height: 6)
        Text(preset.title).font(.system(size: 11, weight: .medium))
      }
      .foregroundStyle(Theme.dim)
      .padding(.horizontal, 8).padding(.vertical, 3)
      .background(Capsule().fill(Theme.field))
      Text(item.angle.map { "\(Int($0) % 360)°" } ?? "auto").font(.system(size: 11, design: .monospaced))
        .foregroundStyle(Theme.faint).frame(width: 38, alignment: .trailing)
    }
    .padding(.vertical, 2)
  }
}

func summary(_ item: ItemNode, _ p: Preset) -> String {
  switch p {
  case .command: return item.value("execute-command", "command").replacingOccurrences(of: "\n", with: " ⏎ ")
  case .openMenu: return "→ " + item.value("open-menu", "menu")
  case .submenu: return count(item.children.count)
  case .hotkey: return hotkeyLabel(item.value("simulate-hotkey", "hotkey"))
  case .text: return item.value("set-clipboard", "text").replacingOccurrences(of: "\n", with: " ⏎ ")
  case .url: return item.value("open-uri", "uri")
  case .file: return item.value("open-file", "path")
  case .custom: return item.actions.count == 1 ? "1 action" : "\(item.actions.count) actions"
  }
}

// MARK: Keys

/// "MetaLeft+ShiftLeft+Digit4" (Kando key names) or "CommandOrControl+Shift+K" (accelerators) -> "⌘⇧4".
func hotkeyLabel(_ s: String) -> String {
  s.split(separator: "+").map { keyLabel(String($0)) }.joined()
}

func keyLabel(_ k: String) -> String {
  let symbols = [
    "metaleft": "⌘", "metaright": "⌘", "meta": "⌘", "command": "⌘", "cmd": "⌘", "commandorcontrol": "⌘", "cmdorctrl": "⌘",
    "super": "⌘", "shiftleft": "⇧", "shiftright": "⇧", "shift": "⇧", "altleft": "⌥", "altright": "⌥", "alt": "⌥",
    "option": "⌥", "controlleft": "⌃", "controlright": "⌃", "control": "⌃", "ctrl": "⌃", "arrowleft": "←", "left": "←",
    "arrowright": "→", "right": "→", "arrowup": "↑", "up": "↑", "arrowdown": "↓", "down": "↓", "enter": "↩",
    "return": "↩", "space": "Espace", "escape": "Esc", "esc": "Esc", "backspace": "⌫", "tab": "⇥", "intlbackslash": "§",
    "delete": "⌦",
  ]
  let n = k.lowercased()
  if let s = symbols[n] { return s }
  if (n.hasPrefix("key") || n.hasPrefix("digit")) && n.count <= 6 { return String(n.suffix(1)).uppercased() }
  return k.count == 1 ? k.uppercased() : k
}

struct KeyCaps: View {
  let accelerator: String
  var small = false

  var body: some View {
    HStack(spacing: 3) {
      ForEach(Array(accelerator.split(separator: "+").enumerated()), id: \.offset) { _, k in
        Text(small && keyLabel(String(k)) == "Espace" ? "␣" : keyLabel(String(k))).font(.system(size: small ? 10.5 : 13, weight: .semibold, design: .rounded))
          .lineLimit(1).fixedSize()
          .padding(.horizontal, small ? 5 : 7).frame(minWidth: small ? 19 : 26, minHeight: small ? 19 : 26)
          .background(RoundedRectangle(cornerRadius: small ? 5 : 7, style: .continuous).fill(Color.white.opacity(0.10)))
          .overlay(RoundedRectangle(cornerRadius: small ? 5 : 7, style: .continuous).strokeBorder(Theme.stroke))
          .shadow(color: .black.opacity(0.3), radius: 0, y: 1)
      }
    }
    .foregroundStyle(Theme.text)
  }
}

/// Records a key combination. Menus use Electron accelerators ("CommandOrControl+Shift+K", "§"),
/// simulated hotkeys use Kando's DOM key names ("MetaLeft+ShiftLeft+KeyK").
struct ShortcutRecorder: View {
  @Binding var value: String
  let dom: Bool
  var conflict: String? = nil
  @State private var recording = false
  @State private var monitor: Any?

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        if recording {
          Text("Tapez la combinaison…").foregroundStyle(Theme.accent)
        } else if value.isEmpty {
          Text("Aucun").foregroundStyle(Theme.faint)
        } else {
          KeyCaps(accelerator: value)
        }
        Spacer()
        if !value.isEmpty && !recording {
          Button { value = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.faint) }
            .buttonStyle(.plain).help("Effacer").accessibilityLabel("Effacer le raccourci")
        }
        Button(recording ? "Annuler" : "Enregistrer") { recording ? stop() : start() }
          .buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.accent)
      }
      .fieldBackground()
      .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(recording ? Theme.accent : .clear, lineWidth: 1.5))
      if let conflict {
        Label(conflict, systemImage: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(.orange)
      }
    }
    .onDisappear(perform: stop)
  }

  private func start() {
    recording = true
    EditorWindow.app?.hotKeysSuspended = true
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
      let mods = e.modifierFlags.intersection([.command, .control, .option, .shift])
      if e.keyCode == 0x35 && mods.isEmpty { stop(); return nil }  // Escape alone cancels
      if let s = Self.format(e.keyCode, mods, dom: dom) { value = s; stop() }
      return nil
    }
  }

  private func stop() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    if recording { EditorWindow.app?.hotKeysSuspended = false }
    recording = false
  }

  private static let names: [UInt16: String] =
    Dictionary(macKeyCodes.filter { $0.key != "wakeup" }.map { ($0.value, $0.key) }, uniquingKeysWith: { a, _ in a })

  static func format(_ code: UInt16, _ mods: NSEvent.ModifierFlags, dom: Bool) -> String? {
    guard let name = names[code], !name.hasPrefix("meta"), !name.hasPrefix("shift"), !name.hasPrefix("alt"),
          !name.hasPrefix("control") else { return nil }
    var parts: [String] = []
    if dom {
      if mods.contains(.control) { parts.append("ControlLeft") }
      if mods.contains(.option) { parts.append("AltLeft") }
      if mods.contains(.shift) { parts.append("ShiftLeft") }
      if mods.contains(.command) { parts.append("MetaLeft") }
      // DOM spelling: "keyk" -> "KeyK", "arrowleft" -> "ArrowLeft", "f5" -> "F5".
      var key = name.prefix(1).uppercased() + name.dropFirst()
      for word in ["Key", "Digit", "Arrow", "Numpad", "Page", "Bracket", "Audio", "Volume", "Intl", "Caps", "Num", "Context"]
      where key.hasPrefix(word) && key.count > word.count {
        let rest = key.dropFirst(word.count)
        key = word + rest.prefix(1).uppercased() + rest.dropFirst()
      }
      parts.append(key)
    } else {
      if mods.contains(.command) { parts.append("CommandOrControl") }
      if mods.contains(.control) { parts.append("Control") }
      if mods.contains(.option) { parts.append("Alt") }
      if mods.contains(.shift) { parts.append("Shift") }
      let arrows = ["arrowup": "Up", "arrowdown": "Down", "arrowleft": "Left", "arrowright": "Right"]
      if name.hasPrefix("key") || name.hasPrefix("digit") { parts.append(String(name.suffix(1)).uppercased()) }
      else if name == "intlbackslash" { parts.append("§") }
      else { parts.append(arrows[name] ?? name.prefix(1).uppercased() + name.dropFirst()) }
    }
    return parts.joined(separator: "+")
  }
}

// MARK: Inspector

struct Inspector: View {
  @Bindable var state: EditorState

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 22) {
        if let item = state.selected {
          ItemInspector(state: state, item: item)
        } else if state.selectedItems.count > 1 {
          VStack(spacing: 8) {
            Text("\(state.selectedItems.count) éléments sélectionnés").font(.system(size: 19, weight: .bold, design: .rounded))
            Text("⌘C pour copier, puis ⌘V dans ce menu ou un autre.\n⌘D pour dupliquer, ⌫ pour supprimer.")
              .font(.system(size: 12)).foregroundStyle(Theme.dim).multilineTextAlignment(.center)
          }
          .frame(maxWidth: .infinity).padding(.top, 6)
        } else if let menu = state.menu, state.path.isEmpty {
          MenuInspector(state: state, menu: menu)
        } else if let sub = state.parent {
          SubmenuInspector(item: sub)
        } else {
          Text("Aucun menu. Créez-en un avec « Nouveau menu ».").foregroundStyle(Theme.dim)
        }
      }
      .padding(20)
    }
  }
}

struct Block<Content: View>: View {
  let title: String
  @ViewBuilder let content: Content
  init(_ title: String, @ViewBuilder content: () -> Content) { self.title = title; self.content = content() }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.dim)
      content
    }
  }
}

struct Header: View {
  @Bindable var item: ItemNode
  let subtitle: String
  let color: Color
  @State private var picking = false

  var body: some View {
    VStack(spacing: 12) {
      Button { picking = true } label: {
        IconView(item: item, size: 34, tint: .white).frame(width: 76, height: 76)
          .background(Circle().fill(LinearGradient(colors: [color, color.opacity(0.7)], startPoint: .top, endPoint: .bottom)))
          .shadow(color: color.opacity(0.45), radius: 16, y: 6)
          .overlay(alignment: .bottomTrailing) {
            Image(systemName: "paintbrush.pointed.fill").font(.system(size: 10)).foregroundStyle(Theme.text)
              .frame(width: 26, height: 26).background(Circle().fill(Color(white: 0.2)))
              .shadow(color: .black.opacity(0.2), radius: 4, y: 1)
          }
          .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .help("Changer l'icône")
      .popover(isPresented: $picking, arrowEdge: .bottom) { IconPicker(item: item) }
      TextField("Nom", text: $item.name).textFieldStyle(.plain).multilineTextAlignment(.center)
        .font(.system(size: 19, weight: .bold, design: .rounded))
        .padding(.vertical, 4).background(RoundedRectangle(cornerRadius: 8).fill(Theme.field.opacity(0.3)))
        .help("Renommer")
      HStack(spacing: 5) {
        Circle().fill(color).frame(width: 6, height: 6)
        Text(subtitle).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.dim)
      }
    }
    .frame(maxWidth: .infinity).padding(.top, 6)
  }
}

struct ItemInspector: View {
  @Bindable var state: EditorState
  @Bindable var item: ItemNode
  @State private var pendingPreset: Preset?

  var body: some View {
    let preset = Preset.of(item)
    Header(item: item, subtitle: preset.title, color: preset.color)
    Block("Action") {
      LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
        ForEach(Preset.allCases.filter { $0 != .custom }) { p in
          let on = p == preset
          Button { choose(p, current: preset) } label: {
            VStack(spacing: 5) {
              Image(systemName: p.symbol).font(.system(size: 14, weight: .medium)).foregroundStyle(on ? .white : p.color)
              Text(p.title).font(.system(size: 9.5, weight: .medium)).lineLimit(2).multilineTextAlignment(.center)
                .foregroundStyle(on ? .white : Theme.dim)
            }
            .frame(maxWidth: .infinity, minHeight: 56)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(on ? p.color : Theme.field))
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
        }
      }
      ActionDetail(state: state, item: item, preset: preset)
    }
    Block("Taille de l'image") {
      HStack {
        Slider(value: $item.iconScale, in: Item.iconScales, step: 0.1).accessibilityLabel("Taille de l'image")
        Text("\(Int((item.iconScale * 100).rounded())) %").font(.system(size: 13, weight: .semibold, design: .rounded))
          .foregroundStyle(item.iconScale == 1 ? Theme.faint : Theme.text).frame(width: 48, alignment: .trailing)
      }
    }
    Block("Position dans le cercle") {
      let shown = state.parent.flatMap { p in zip(p.children, state.angles(p)).first { $0.0 === item }?.1 } ?? 0
      HStack {
        Pills(options: ["Automatique", "Angle fixe"], selected: item.angle == nil ? 0 : 1) { i in
          if i == 0 { item.angle = nil } else { state.place(item, at: ((shown / 15).rounded() * 15).truncatingRemainder(dividingBy: 360)) }
        }
        Spacer()
        Text("\(Int(shown.rounded()) % 360)°").font(.system(size: 13, weight: .semibold, design: .rounded))
          .foregroundStyle(item.angle == nil ? Theme.faint : Theme.text)
      }
      if item.angle != nil {
        Slider(value: Binding(get: { (item.angle ?? 0).truncatingRemainder(dividingBy: 360) },
                              set: { state.place(item, at: $0) }), in: 0...345, step: 15)
      }
    }
    HStack(spacing: 8) {
      action("Dupliquer", "plus.square.on.square", Theme.dim) { state.duplicate([item]) }
      action("Supprimer", "trash", .red) { state.delete([item]) }
    }
    .confirmationDialog("Remplacer le sous-menu ?", isPresented: Binding(
      get: { pendingPreset != nil }, set: { if !$0 { pendingPreset = nil } })) {
      Button("Remplacer", role: .destructive) { if let p = pendingPreset { item.apply(p, firstMenu: state.firstMenuName) } }
    } message: {
      Text(removalNote(item.children.count))
    }
  }

  private func choose(_ p: Preset, current: Preset) {
    guard p != current else { return }
    if current == .submenu && !item.children.isEmpty { pendingPreset = p; return }
    item.apply(p, firstMenu: state.firstMenuName)
  }

  private func action(_ t: String, _ s: String, _ c: Color, _ run: @escaping () -> Void) -> some View {
    Button(action: run) {
      Label(t, systemImage: s).font(.system(size: 12.5, weight: .medium)).foregroundStyle(c)
        .frame(maxWidth: .infinity).padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Theme.field))
        .contentShape(Rectangle())
    }.buttonStyle(.plain)
  }
}

struct ActionDetail: View {
  @Bindable var state: EditorState
  @Bindable var item: ItemNode
  let preset: Preset

  var body: some View {
    switch preset {
    case .command:
      Editor(label: "Commande shell (exécutée avec /bin/sh)", mono: true, text: bind("execute-command", "command"), height: 96)
    case .openMenu:
      VStack(alignment: .leading, spacing: 4) {
        Text("Menu à ouvrir").font(.system(size: 10.5, weight: .medium)).foregroundStyle(Theme.faint)
        Picker("", selection: bind("open-menu", "menu")) {
          ForEach(state.doc.menus) { Text($0.root.name).tag($0.root.name) }
          if !state.doc.menus.contains(where: { $0.root.name == item.value("open-menu", "menu") }) {
            Text("\(item.value("open-menu", "menu")) (introuvable)").tag(item.value("open-menu", "menu"))
          }
        }
        .labelsHidden().pickerStyle(.menu)
      }
    case .submenu:
      Button { state.open(item) } label: {
        Label("Ouvrir le sous-menu · \(count(item.children.count))", systemImage: "arrow.down.right.circle.fill")
          .font(.system(size: 12.5, weight: .medium))
      }.buttonStyle(.plain).foregroundStyle(Theme.accent)
    case .hotkey:
      ShortcutRecorder(value: bind("simulate-hotkey", "hotkey"), dom: true)
    case .text:
      Editor(label: "Texte collé dans l'app active", mono: false, text: bind("set-clipboard", "text"), height: 80)
    case .url:
      Line(label: "Adresse (https://…, mailto:…, raycast://…)", text: bind("open-uri", "uri"))
    case .file:
      VStack(alignment: .leading, spacing: 6) {
        Line(label: "Fichier, dossier ou application", text: bind("open-file", "path"))
        Button("Choisir…") { chooseFile() }.buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.accent)
      }
    case .custom:
      VStack(alignment: .leading, spacing: 6) {
        Text("Suite d'actions avancée, conservée telle quelle. Choisissez un type ci-dessus pour la remplacer.")
          .font(.system(size: 11.5)).foregroundStyle(Theme.dim)
        Text(json).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(Theme.dim).textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading).fieldBackground()
      }
    }
  }

  private var json: String {
    (try? JSONSerialization.data(withJSONObject: item.actions, options: [.prettyPrinted, .sortedKeys]))
      .map { String(decoding: $0, as: UTF8.self) } ?? ""
  }

  private func bind(_ type: String, _ key: String) -> Binding<String> {
    Binding(get: { item.value(type, key) }, set: { item.setValue(type, key, $0) })
  }

  private func chooseFile() {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.directoryURL = URL(fileURLWithPath: "/Applications")
    guard panel.runModal() == .OK, let url = panel.url else { return }
    item.setValue("open-file", "path", url.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
    if item.name == "Nouvel élément" { item.name = url.deletingPathExtension().lastPathComponent }
  }
}

struct Editor: View {
  let label: String
  let mono: Bool
  @Binding var text: String
  let height: CGFloat

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(label).font(.system(size: 10.5, weight: .medium)).foregroundStyle(Theme.faint)
      TextEditor(text: $text).font(.system(size: 12.5, design: mono ? .monospaced : .default))
        .scrollContentBackground(.hidden).autocorrectionDisabled()
        .frame(height: height)
    }
    .fieldBackground()
  }
}

struct Line: View {
  let label: String
  @Binding var text: String

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(label).font(.system(size: 10.5, weight: .medium)).foregroundStyle(Theme.faint)
      TextField("", text: $text).textFieldStyle(.plain).font(.system(size: 12.5)).autocorrectionDisabled()
    }
    .fieldBackground()
  }
}

struct Pills: View {
  let options: [String]
  let selected: Int
  let pick: (Int) -> Void

  var body: some View {
    HStack(spacing: 2) {
      ForEach(Array(options.enumerated()), id: \.offset) { i, o in
        Button { pick(i) } label: {
          Text(o).font(.system(size: 12, weight: .medium))
            .foregroundStyle(i == selected ? Theme.text : Theme.dim)
            .padding(.horizontal, 11).padding(.vertical, 6)
            .background(Capsule().fill(i == selected ? Color.white.opacity(0.14) : .clear))
            .contentShape(Capsule())
        }.buttonStyle(.plain)
      }
    }
    .padding(3).background(Capsule().fill(Theme.field))
  }
}

struct SubmenuInspector: View {
  @Bindable var item: ItemNode

  var body: some View {
    Header(item: item, subtitle: "Sous-menu · \(count(item.children.count))", color: Preset.submenu.color)
    Text("Cliquez sur un élément du cercle pour le modifier, ou sur « Retour » pour remonter.")
      .font(.system(size: 12)).foregroundStyle(Theme.dim).multilineTextAlignment(.center).frame(maxWidth: .infinity)
  }
}

struct MenuInspector: View {
  @Bindable var state: EditorState
  @Bindable var menu: MenuNode

  var body: some View {
    Header(item: menu.root, subtitle: "Menu · \(count(menu.root.children.count))", color: Theme.accent)
    if state.doc.menus.contains(where: { $0 !== menu && $0.root.name == menu.root.name }) {
      Label("Un autre menu porte ce nom : les éléments « Ouvrir un menu » ne sauront pas lequel ouvrir.",
            systemImage: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(.orange)
    }
    Block("Raccourci global") {
      ShortcutRecorder(value: $menu.shortcut, dom: false, conflict: conflict)
    }
    Block("Comportement") {
      VStack(spacing: 0) {
        row("Centré à l'écran", "Sinon, s'ouvre sous le pointeur", $menu.centered)
        Divider().overlay(Theme.stroke).padding(.leading, 12)
        row("Sélection au survol", "Choisir un élément sans cliquer", $menu.hoverMode)
      }
      .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.field))
    }
  }

  private var conflict: String? {
    guard !menu.shortcut.isEmpty,
          let other = state.doc.menus.first(where: { $0 !== menu && $0.shortcut.lowercased() == menu.shortcut.lowercased() })
    else { return nil }
    return "Déjà utilisé par « \(other.root.name) »"
  }

  private func row(_ title: String, _ sub: String, _ on: Binding<Bool>) -> some View {
    HStack {
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(.system(size: 13))
        Text(sub).font(.system(size: 11)).foregroundStyle(Theme.faint)
      }
      Spacer()
      Toggle("", isOn: on).toggleStyle(.switch).labelsHidden().controlSize(.small)
    }
    .padding(12)
  }
}

// MARK: Icon picker

struct IconPicker: View {
  @Bindable var item: ItemNode
  @State private var query = ""
  @State private var emoji = ""
  @State private var source = Source.material
  @State private var colored = false

  enum Source: String, CaseIterable { case material = "Material", sf = "SF Symbols", brands = "Marques", apps = "Apps" }

  init(item: ItemNode, source: Source = .material, query: String = "", colored: Bool = false) {
    _item = Bindable(item)
    _source = State(initialValue: source)
    _query = State(initialValue: query)
    _colored = State(initialValue: colored)
  }

  static let symbols = """
    home apps star favorite bolt terminal code data_object public language link mail send chat forum call videocam
    calendar_month schedule alarm timer notifications search settings tune build construction tools_power_drill
    handyman restart_alt refresh sync autorenew power_settings_new lock lock_open key shield security visibility
    folder folder_open description article note sticky_note_2 edit_note draft content_copy content_paste
    content_cut save download upload cloud cloud_upload cloud_download share print delete inventory_2 archive
    image photo_camera screenshot_region screenshot_monitor movie music_note headphones volume_up volume_off mic
    play_arrow pause stop skip_next skip_previous shuffle repeat dark_mode light_mode brightness_6 contrast
    wifi bluetooth battery_full monitor desktop_mac laptop_mac smartphone keyboard mouse select_window
    fullscreen fullscreen_exit left_panel_open right_panel_open splitscreen grid_view view_column dashboard
    open_in_new arrow_back arrow_forward arrow_upward arrow_downward undo redo close check add remove
    rocket_launch science bug_report terminal dns storage database api hub lan router memory
    shopping_cart payments account_balance work business_center school person group pets
    sports_esports casino travel_explore map location_on directions_car flight restaurant local_cafe
    lightbulb emoji_objects palette brush format_paint signature translate spellcheck calculate
    """.split(whereSeparator: \.isWhitespace).map(String.init)

  /// Installed apps, for their icons.
  static let apps: [URL] = {
    let dirs = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
                NSHomeDirectory() + "/Applications"]
    var apps: [URL] = []
    for dir in dirs {
      let found = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: nil)) ?? []
      apps += found.filter { $0.pathExtension == "app" }
    }
    func name(_ u: URL) -> String { u.deletingPathExtension().lastPathComponent }
    return apps.sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
  }()

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Picker("", selection: $source) {
        ForEach(Source.allCases, id: \.self) { Text($0.rawValue) }
      }
      .pickerStyle(.segmented).labelsHidden()
      HStack {
        TextField(placeholder, text: $query).textFieldStyle(.roundedBorder)
        if source == .brands { Toggle("Couleurs", isOn: $colored).toggleStyle(.checkbox) }
      }
      ScrollView {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(38), spacing: 6), count: 9), spacing: 6) {
          cells
        }
      }
      .frame(height: 260)
      HStack(spacing: 8) {
        TextField("Emoji", text: $emoji).textFieldStyle(.roundedBorder).frame(width: 70)
          .onSubmit { if !emoji.isEmpty { set(String(emoji.prefix(2)), "emoji") } }
        Button("Utiliser l'emoji") { if !emoji.isEmpty { set(String(emoji.prefix(2)), "emoji") } }.disabled(emoji.isEmpty)
        Spacer()
        Button("Image…") { chooseImage() }
      }
    }
    .padding(14).frame(width: 420)
    .onAppear {
      switch item.iconTheme {
      case "sf-symbols": source = .sf
      case "simple-icons": source = .brands
      case "simple-icons-colored": source = .brands; colored = true
      default: break
      }
    }
  }

  @ViewBuilder private var cells: some View {
    switch source {
    case .material:
      ForEach(material, id: \.self) { glyph($0, "material-symbols-rounded", help: $0) }
    case .sf:
      ForEach(Self.filter(Icons.sfSymbols, q, max: 600) { $0 }, id: \.self) { glyph($0, "sf-symbols", help: $0) }
    case .brands:
      ForEach(Self.filter(Icons.brands, q, max: 600) { $0.title + " " + $0.slug }, id: \.slug) {
        glyph($0.slug, colored ? "simple-icons-colored" : "simple-icons", help: $0.title)
      }
    case .apps:
      ForEach(Self.filter(Self.apps, q, max: 600) { $0.deletingPathExtension().lastPathComponent }, id: \.self) { app in
        cell(selected: false, help: app.deletingPathExtension().lastPathComponent) {
          Image(nsImage: NSWorkspace.shared.icon(forFile: app.path)).resizable().frame(width: 26, height: 26)
        } action: { setPicture(NSWorkspace.shared.icon(forFile: app.path)) }
      }
    }
  }

  private var placeholder: String {
    switch source {
    case .material: "Rechercher parmi \(Icons.materialNames.count) icônes Material…"
    case .sf: "Rechercher parmi \(Icons.sfSymbols.count) SF Symbols (en anglais)…"
    case .brands: "Rechercher une marque (GitHub, Docker…)"
    case .apps: "Rechercher une app"
    }
  }

  private var q: String { query.lowercased().trimmingCharacters(in: .whitespaces) }

  /// Curated names when the search is empty; else every font name that matches, plus the typed name itself.
  private var material: [String] {
    let q = q.replacingOccurrences(of: " ", with: "_")
    if q.isEmpty { return Self.symbols }
    let hits = Self.filter(Icons.materialNames, q, max: 600) { $0 }
    return hits.isEmpty ? [q] : hits
  }

  static func filter<T>(_ list: [T], _ q: String, max: Int, _ text: (T) -> String) -> [T] {
    if q.isEmpty { return Array(list.prefix(max)) }
    var hits: [T] = []
    for x in list where text(x).lowercased().contains(q) { hits.append(x); if hits.count == max { break } }
    return hits
  }

  private func glyph(_ name: String, _ theme: String, help: String) -> some View {
    cell(selected: item.icon == name && item.iconTheme == theme, help: help) {
      IconView(item: ItemNode(["icon": name, "iconTheme": theme]), size: 20)
    } action: { set(name, theme) }
  }

  private func cell<V: View>(selected: Bool, help: String, @ViewBuilder _ content: () -> V, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      content().frame(width: 38, height: 38)
        .background(RoundedRectangle(cornerRadius: 9).fill(selected ? Theme.accent.opacity(0.5) : Theme.field))
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain).help(help).accessibilityLabel(help)
  }

  private func set(_ icon: String, _ theme: String) {
    item.icon = icon
    item.iconTheme = theme
  }

  private func chooseImage() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.image]
    guard panel.runModal() == .OK, let url = panel.url, let img = NSImage(contentsOf: url) else { return }
    setPicture(img)
  }

  /// Stored inline like Kando's base64 icons, scaled down so the config file stays small.
  private func setPicture(_ img: NSImage) {
    let side = 128
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else { return }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = img.size, k = CGFloat(side) / max(s.width, s.height)
    img.draw(in: NSRect(x: (CGFloat(side) - s.width * k) / 2, y: (CGFloat(side) - s.height * k) / 2, width: s.width * k, height: s.height * k))
    NSGraphicsContext.restoreGraphicsState()
    guard let png = rep.representation(using: .png, properties: [:]) else { return }
    set("data:image/png;base64," + png.base64EncodedString(), "base64")
  }
}
