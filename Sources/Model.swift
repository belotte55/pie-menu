import Foundation

// Reads Kando's menus.json. Both the pre-3.0 format (items with `type` + `data`, which is
// what Kando 2.x writes) and the workflow-based format of Kando 3 are accepted. The old
// format is converted to workflows exactly like Kando's own migration
// (src/main/settings/menu-settings.ts), so there is a single executor.

typealias Action = [String: Any]

struct Workflow {
  var quickSelectKey: String?
  var actions: [Action]
}

final class Item {
  enum Kind { case root, submenu, button }
  let kind: Kind
  let name: String
  let icon: String
  let iconTheme: String
  /// PieMenu's own key: 1 is the normal size, 1.6 fills the circle.
  let iconScale: Double
  static let iconScales = 0.5...1.6
  var angle: Double?
  var select: Workflow?    // buttons
  var open: Workflow?      // submenus, when entered
  var activate: Workflow?  // root / submenu, when the center is clicked
  var children: [Item] = []

  init(kind: Kind, _ d: [String: Any]) {
    self.kind = kind
    name = d["name"] as? String ?? ""
    icon = d["icon"] as? String ?? ""
    iconTheme = d["iconTheme"] as? String ?? ""
    iconScale = min(max((d["iconScale"] as? NSNumber)?.doubleValue ?? 1, Self.iconScales.lowerBound), Self.iconScales.upperBound)
    angle = (d["angle"] as? NSNumber)?.doubleValue
  }

  var isButton: Bool { kind == .button }
  var quickSelectKey: String? { (isButton ? select : open)?.quickSelectKey }
}

struct Menu {
  let root: Item
  let shortcut: String
  let centered: Bool
  let anchored: Bool
  let hoverMode: Bool
}

private func workflow(_ any: Any?) -> Workflow? {
  guard let d = any as? [String: Any] else { return nil }
  return Workflow(quickSelectKey: d["quickSelectKey"] as? String,
                  actions: d["actions"] as? [Action] ?? [])
}

private func parseV2(_ d: [String: Any]) -> Item {
  let type = d["type"] as? String ?? "button"
  let item = Item(kind: type == "root" ? .root : type == "submenu" ? .submenu : .button, d)
  item.select = workflow(d["selectWorkflow"])
  item.open = workflow(d["openWorkflow"])
  item.activate = workflow(d["activateWorkflow"])
  item.children = (d["children"] as? [[String: Any]] ?? []).map(parseV2)
  return item
}

private func parseV1(_ d: [String: Any], isRoot: Bool) -> Item {
  let type = d["type"] as? String ?? ""
  let data = d["data"] as? [String: Any] ?? [:]
  let quick = d["quickSelectKey"] as? String
  let close: Action = ["type": "close-menu"]

  if type == "submenu" {
    let item = Item(kind: isRoot ? .root : .submenu, d)
    item.activate = Workflow(quickSelectKey: "Backspace",
                             actions: [["type": isRoot ? "close-menu" : "close-submenu"]])
    if quick != nil { item.open = Workflow(quickSelectKey: quick, actions: []) }
    item.children = (d["children"] as? [[String: Any]] ?? []).map { parseV1($0, isRoot: false) }
    return item
  }

  let delayed = data["delayed"] as? Bool ?? false
  let inhibit = data["inhibitShortcuts"] as? Bool ?? false
  func closing(_ a: [Action]) -> [Action] { delayed ? [close] + a : a + [close] }
  func inhibiting(_ a: [Action]) -> [Action] { inhibit ? [["type": "inhibit-shortcuts"]] + a : a }

  var actions: [Action] = []
  switch type {
  case "command":
    actions = closing([["type": "execute-command", "command": data["command"] ?? "",
                        "detached": data["detached"] ?? true, "isolated": data["isolated"] ?? false]])
  case "file":
    actions = [["type": "open-file", "path": data["path"] ?? ""], close]
  case "hotkey":
    actions = closing(inhibiting([["type": "simulate-hotkey", "hotkey": data["hotkey"] ?? ""]]))
  case "macro":
    actions = closing(inhibiting([["type": "execute-macro", "macro": data["macro"] ?? []]]))
  case "text":
    actions = [["type": "inhibit-shortcuts"], close,
               ["type": "set-clipboard", "text": data["text"] ?? ""],
               ["type": "simulate-hotkey", "hotkey": "MetaLeft+KeyV"]]
  case "uri":
    actions = [["type": "open-uri", "uri": data["uri"] ?? ""], close]
  case "redirect":
    actions = [["type": "open-menu", "menu": data["menu"] ?? ""]]
  case "settings":
    actions = [["type": "open-settings"], close]
  default:
    NSLog("PieMenu: unknown item type '\(type)' (\(d["name"] ?? ""))")
  }
  let item = Item(kind: .button, d)
  item.select = Workflow(quickSelectKey: quick, actions: actions)
  return item
}

private func fixAngles(_ item: Item) {
  let fixed = fixFixedAngles(item.children.map(\.angle))
  for (child, a) in zip(item.children, fixed) { child.angle = a }
  item.children.forEach(fixAngles)
}

func loadMenus(from url: URL) throws -> [Menu] {
  let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
  let menus = configSection(json, "menus")?["menus"] as? [[String: Any]] ?? []
  return menus.compactMap { m in
    guard let rootDict = m["root"] as? [String: Any] else { return nil }
    let root = rootDict["type"] as? String == "root" ? parseV2(rootDict) : parseV1(rootDict, isRoot: true)
    fixAngles(root)
    return Menu(root: root,
                shortcut: m["shortcut"] as? String ?? "",
                centered: m["centered"] as? Bool ?? false,
                anchored: m["anchored"] as? Bool ?? false,
                hoverMode: m["hoverMode"] as? Bool ?? false)
  }
}
