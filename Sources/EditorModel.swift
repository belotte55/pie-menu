import Foundation
import Observation

// Editable view of PieMenu's config file. Every node keeps its original JSON dictionary and
// only rewrites the keys the editor touches, so unknown keys survive a save untouched.

@Observable
final class ItemNode: Identifiable {
  let id = UUID()
  var raw: [String: Any]
  var children: [ItemNode]

  init(_ d: [String: Any]) {
    var d = d
    children = (d.removeValue(forKey: "children") as? [[String: Any]] ?? []).map(ItemNode.init)
    raw = d
  }

  var json: [String: Any] {
    var d = raw
    if type != "button" { d["children"] = children.map(\.json) }
    return d
  }

  var name: String { get { raw["name"] as? String ?? "" } set { raw["name"] = newValue } }
  var icon: String { get { raw["icon"] as? String ?? "" } set { raw["icon"] = newValue } }
  var iconTheme: String { get { raw["iconTheme"] as? String ?? "" } set { raw["iconTheme"] = newValue } }
  var iconScale: Double {
    get { drawable.iconScale }
    set { raw["iconScale"] = newValue == 1 ? nil : newValue }
  }
  var type: String { get { raw["type"] as? String ?? "button" } set { raw["type"] = newValue } }
  var angle: Double? {
    get { (raw["angle"] as? NSNumber)?.doubleValue }
    set { raw["angle"] = newValue }
  }
  var actions: [Action] {
    get { (raw["selectWorkflow"] as? [String: Any])?["actions"] as? [Action] ?? [] }
    set { var w = raw["selectWorkflow"] as? [String: Any] ?? [:]; w["actions"] = newValue; raw["selectWorkflow"] = w }
  }

  /// A string field of the first action of `type` ("" when absent).
  func value(_ type: String, _ key: String) -> String {
    actions.first { $0["type"] as? String == type }?[key] as? String ?? ""
  }

  func setValue(_ type: String, _ key: String, _ v: String) {
    var a = actions
    if let i = a.firstIndex(where: { $0["type"] as? String == type }) { a[i][key] = v; actions = a }
  }

  /// Rewrites the item for another preset. Fields the presets share (none today) are not carried over.
  func apply(_ p: Preset, firstMenu: String) {
    let close: Action = ["type": "close-menu"]
    if p == .submenu {
      type = "submenu"
      raw["selectWorkflow"] = nil
      raw["activateWorkflow"] = ["quickSelectKey": "Backspace", "actions": [["type": "close-submenu"]]]
      return
    }
    type = "button"
    raw["activateWorkflow"] = nil
    raw["openWorkflow"] = nil
    children = []
    switch p {
    case .command: actions = [["type": "execute-command", "command": "", "detached": true, "isolated": false], close]
    case .openMenu: actions = [["type": "open-menu", "menu": firstMenu]]
    case .hotkey: actions = [["type": "simulate-hotkey", "hotkey": ""], close]
    case .text: actions = [["type": "inhibit-shortcuts"], close, ["type": "set-clipboard", "text": ""],
                           ["type": "simulate-hotkey", "hotkey": "MetaLeft+KeyV"]]
    case .url: actions = [["type": "open-uri", "uri": ""], close]
    case .file: actions = [["type": "open-file", "path": ""], close]
    case .submenu, .custom: break
    }
  }

  func copy() -> ItemNode { ItemNode(json) }

  static func new(_ p: Preset, firstMenu: String) -> ItemNode {
    let item = ItemNode(["type": "button", "name": "Nouvel élément", "icon": "bolt", "iconTheme": "material-symbols-rounded"])
    item.apply(p, firstMenu: firstMenu)
    return item
  }

  /// Item as the overlay's model sees it, for drawing icons with the same code.
  var drawable: Item { Item(kind: type == "button" ? .button : .submenu, raw) }
}

@Observable
final class MenuNode: Identifiable {
  let id = UUID()
  var raw: [String: Any]
  var root: ItemNode
  /// Name at the last save, to update "open menu" items when it changes.
  @ObservationIgnored var savedName: String

  init(_ d: [String: Any]) {
    var d = d
    let root = ItemNode(d.removeValue(forKey: "root") as? [String: Any] ?? ["type": "root", "name": "Menu"])
    self.root = root
    raw = d
    savedName = root.name
  }

  var json: [String: Any] { var d = raw; d["root"] = root.json; return d }

  var shortcut: String { get { raw["shortcut"] as? String ?? "" } set { raw["shortcut"] = newValue } }
  var centered: Bool { get { raw["centered"] as? Bool ?? false } set { raw["centered"] = newValue } }
  var hoverMode: Bool { get { raw["hoverMode"] as? Bool ?? false } set { raw["hoverMode"] = newValue } }

  static func new(named name: String) -> MenuNode {
    MenuNode(["shortcut": "", "root": [
      "type": "root", "name": name, "icon": "star", "iconTheme": "material-symbols-rounded",
      "activateWorkflow": ["quickSelectKey": "Backspace", "actions": [["type": "close-menu"]]], "children": [[String: Any]](),
    ]])
  }
}

@Observable
final class ConfigDocument {
  var raw: [String: Any]
  var menus: [MenuNode]

  init(_ d: [String: Any]) {
    raw = d
    menus = ((d["menus"] as? [String: Any])?["menus"] as? [[String: Any]] ?? []).map(MenuNode.init)
  }

  convenience init(contentsOf url: URL) throws {
    let obj = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
    guard let d = obj as? [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
    self.init(d)
  }

  var json: [String: Any] {
    var d = raw
    var m = d["menus"] as? [String: Any] ?? [:]
    m["menus"] = menus.map(\.json)
    d["menus"] = m
    return d
  }

  var data: Data { (try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])) ?? Data() }

  /// A name no menu has yet: "Nouveau menu", "Nouveau menu 2", ...
  func freeName(_ base: String) -> String {
    let names = Set(menus.map(\.root.name))
    return ([base] + (2...99).map { "\(base) \($0)" }).first { !names.contains($0) } ?? base
  }

  /// Follows menu renames in "open menu" items. A name another menu still uses waits for the next call,
  /// so typing through an existing name does not capture that menu's references.
  func followRenames() {
    for m in menus where m.root.name != m.savedName {
      let taken = { (name: String) in self.menus.contains { $0 !== m && $0.root.name == name } }
      if m.root.name.isEmpty || taken(m.root.name) { continue }
      if !taken(m.savedName) { renameReferences(from: m.savedName, to: m.root.name) }
      m.savedName = m.root.name
    }
  }

  /// "Open menu" items refer to menus by name: follow a rename.
  func renameReferences(from old: String, to new: String) {
    guard old != new, !old.isEmpty else { return }
    func walk(_ item: ItemNode) {
      if item.actions.contains(where: { $0["type"] as? String == "open-menu" && $0["menu"] as? String == old }) {
        item.actions = item.actions.map { a in
          var a = a
          if a["type"] as? String == "open-menu" && a["menu"] as? String == old { a["menu"] = new }
          return a
        }
      }
      item.children.forEach(walk)
    }
    menus.forEach { walk($0.root) }
  }
}

// MARK: Presets: the common workflows, shown as one simple choice in the editor

enum Preset: String, CaseIterable, Identifiable {
  case command, openMenu, submenu, hotkey, text, url, file, custom
  var id: String { rawValue }

  var title: String {
    switch self {
    case .command: "Commande"
    case .openMenu: "Ouvrir un menu"
    case .submenu: "Sous-menu"
    case .hotkey: "Raccourci clavier"
    case .text: "Coller du texte"
    case .url: "Lien"
    case .file: "Fichier ou app"
    case .custom: "Personnalisé"
    }
  }

  var symbol: String {
    switch self {
    case .command: "terminal"
    case .openMenu: "arrow.uturn.right.circle"
    case .submenu: "circle.grid.cross"
    case .hotkey: "command"
    case .text: "text.quote"
    case .url: "link"
    case .file: "doc"
    case .custom: "gearshape.2"
    }
  }

  static func of(_ item: ItemNode) -> Preset {
    if item.type != "button" { return .submenu }
    let types = item.actions.map { $0["type"] as? String ?? "" }
    switch types {
    case ["execute-command", "close-menu"]: return .command
    case ["open-menu"]: return .openMenu
    case ["open-uri", "close-menu"]: return .url
    case ["open-file", "close-menu"]: return .file
    case ["simulate-hotkey", "close-menu"], ["close-menu", "simulate-hotkey"]: return .hotkey
    case ["inhibit-shortcuts", "close-menu", "set-clipboard", "simulate-hotkey"]: return .text
    default: return .custom
    }
  }
}
