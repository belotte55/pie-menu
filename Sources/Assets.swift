import AppKit

let kandoDir = FileManager.default.homeDirectoryForCurrentUser
  .appendingPathComponent("Library/Application Support/kando")

/// PieMenu's own file: { piemenuExport, menus: <Kando menus.json>, config: <Kando config.json> }.
/// PIEMENU_DIR moves it elsewhere (tests, screenshots).
let configFile = URL(fileURLWithPath: ProcessInfo.processInfo.environment["PIEMENU_DIR"]
  ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/PieMenu").path)
  .appendingPathComponent("piemenu.json")

/// Creates the config file on first launch, from Kando's files when they exist.
func ensureConfigFile() {
  guard !FileManager.default.fileExists(atPath: configFile.path) else { return }
  func read(_ name: String) -> Any? {
    (try? Data(contentsOf: kandoDir.appendingPathComponent(name))).flatMap { try? JSONSerialization.jsonObject(with: $0) }
  }
  let starter: [String: Any] = ["version": "3.0.1", "menus": [[
    "shortcut": "Control+Space",
    "root": ["type": "root", "name": "Accueil", "icon": "home", "iconTheme": "material-symbols-rounded",
             "activateWorkflow": ["quickSelectKey": "Backspace", "actions": [["type": "close-menu"]]],
             "children": [["type": "button", "name": "Terminal", "icon": "terminal", "iconTheme": "material-symbols-rounded",
                           "selectWorkflow": ["actions": [["type": "open-file", "path": "/System/Applications/Utilities/Terminal.app"],
                                                          ["type": "close-menu"]]]]]],
  ]]]
  let doc: [String: Any] = ["piemenuExport": 1, "menus": read("menus.json") ?? starter, "config": read("config.json") ?? [:]]
  do {
    try FileManager.default.createDirectory(at: configFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys]).write(to: configFile, options: .atomic)
  } catch {
    notify("Impossible de créer \(configFile.path)", error.localizedDescription)
  }
}

/// The part of the config file under `key`; a bare Kando file is returned whole.
func configSection(_ json: Any?, _ key: String) -> [String: Any]? {
  guard let d = json as? [String: Any] else { return nil }
  return d["piemenuExport"] != nil ? d[key] as? [String: Any] : d
}

// MARK: Icons

@MainActor
enum Icons {
  private static var cache: [String: NSImage] = [:]

  /// Simple Icons (CC0, Kando's "simple-icons" themes): slug, title, brand color, SVG path.
  static let brands: [(slug: String, title: String, hex: String, path: String)] = {
    guard let url = Bundle.main.url(forResource: "simple-icons", withExtension: "json"),
          let rows = (try? Data(contentsOf: url)).flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [[String]]
    else { return [] }
    return rows.compactMap { $0.count == 4 ? ($0[0], $0[1], $0[2], $0[3]) : nil }
  }()
  private static let brandIndex = Dictionary(brands.enumerated().map { ($1.slug, $0) }, uniquingKeysWith: { a, _ in a })

  /// Every name the bundled Material Symbols font knows.
  static let materialNames: [String] = (Bundle.main.url(forResource: "material-symbols", withExtension: "txt")
    .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "").split(separator: "\n").map(String.init)

  /// SF Symbols names, in Apple's order, without the per-language variants (".ar", ".hi", ...).
  static let sfSymbols: [String] = {
    let languages: Set<Substring> = ["ar", "he", "hi", "ja", "ko", "th", "zh", "rtl", "km", "my", "bn", "gu", "kn", "ml",
                                     "mr", "or", "pa", "sat", "si", "ta", "te", "mni", "ur", "el", "ru"]
    let all = NSArray(contentsOfFile: "/System/Library/CoreServices/CoreGlyphs.bundle/Contents/Resources/symbol_order.plist") as? [String] ?? []
    let names = all.filter { !languages.contains($0.split(separator: ".").last ?? "") }
    return names.filter { !($0.first?.isNumber ?? false) } + names.filter { $0.first?.isNumber ?? false }  // digits last
  }()

  private static let materialFont: CTFontDescriptor? = {
    guard let url = Bundle.main.url(forResource: "material-symbols-rounded", withExtension: "woff2"),
          let descs = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor]
    else { return nil }
    func name(_ d: CTFontDescriptor) -> String { CTFontDescriptorCopyAttribute(d, kCTFontNameAttribute) as? String ?? "" }
    return descs.first { name($0).hasSuffix("-Regular") } ?? descs.first
  }()

  private static var rendered: [String: CGImage] = [:]

  static func clearCache() { cache.removeAll(); rendered.removeAll() }

  /// The item's icon rendered once to a bitmap, for use as layer contents.
  static func cgImage(_ item: Item, side: CGFloat, scale: CGFloat) -> CGImage? {
    let key = "\(item.iconTheme)\u{0}\(item.icon)\u{0}\(side * scale)"
    if let img = rendered[key] { return img }
    let px = Int((side * scale).rounded())
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    rep.size = NSSize(width: side, height: side)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw(item, in: NSRect(x: 0, y: 0, width: side, height: side))
    NSGraphicsContext.restoreGraphicsState()
    rendered[key] = rep.cgImage
    return rep.cgImage
  }

  static func draw(_ item: Item, in rect: NSRect) {
    switch item.iconTheme {
    case "material-symbols-rounded" where materialFont != nil:
      text(item.icon, CTFontCreateWithFontDescriptor(materialFont!, rect.height, nil) as NSFont, in: rect)
    case "emoji":
      text(item.icon, .systemFont(ofSize: rect.height * 0.8), in: rect)
    default:
      if let img = image(item) {
        img.draw(in: fit(img.size, in: rect))
      } else {  // unknown themes and icons: initials
        text(String(item.name.prefix(2)), .systemFont(ofSize: rect.height * 0.6, weight: .semibold), in: rect)
      }
    }
  }

  private static func image(_ item: Item) -> NSImage? {
    let key = item.iconTheme + "\u{0}" + item.icon
    if let img = cache[key] { return img }
    var img: NSImage?
    switch item.iconTheme {
    case "base64":
      let data = item.icon.hasPrefix("data:") ? URL(string: item.icon).flatMap { try? Data(contentsOf: $0) }
                                               : Data(base64Encoded: item.icon)
      img = data.flatMap(NSImage.init(data:))
    case "kando":
      img = Bundle.main.url(forResource: (item.icon as NSString).deletingPathExtension,
                            withExtension: (item.icon as NSString).pathExtension,
                            subdirectory: "kando-icons").flatMap(NSImage.init(contentsOf:)).map(tintedWhite)
    case "file":
      img = NSImage(contentsOfFile: NSString(string: item.icon).expandingTildeInPath)
    case "simple-icons", "simple-icons-colored":
      if let i = brandIndex[item.icon] {
        let fill = item.iconTheme == "simple-icons" ? "#fff" : "#" + brands[i].hex
        img = NSImage(data: Data(#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><path fill="\#(fill)" d="\#(brands[i].path)"/></svg>"#.utf8))
      }
    case "sf-symbols":
      img = NSImage(systemSymbolName: item.icon, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 64, weight: .regular)).map(tintedWhite)
    default:  // user icon themes: ~/Library/Application Support/kando/icon-themes/<theme>/<icon>
      img = NSImage(contentsOf: kandoDir.appendingPathComponent("icon-themes/\(item.iconTheme)/\(item.icon)"))
    }
    if let img { cache[key] = img }
    return img
  }

  // Kando's own SVG icons use currentColor (black outside a browser); draw them white.
  private static func tintedWhite(_ img: NSImage) -> NSImage {
    NSImage(size: img.size, flipped: false) { rect in
      img.draw(in: rect)
      NSColor.white.set()
      rect.fill(using: .sourceAtop)
      return true
    }
  }

  private static func fit(_ size: NSSize, in rect: NSRect) -> NSRect {
    guard size.width > 0, size.height > 0 else { return rect }
    let s = min(rect.width / size.width, rect.height / size.height)
    let w = size.width * s, h = size.height * s
    return NSRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h)
  }

  private static func text(_ s: String, _ font: NSFont, in rect: NSRect) {
    let str = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: NSColor.white])
    let b = str.boundingRect(with: .zero, options: [.usesLineFragmentOrigin])
    str.draw(at: NSPoint(x: rect.midX - b.width / 2 - b.minX, y: rect.midY - b.height / 2 - b.minY))
  }
}

// MARK: Settings (subset of Kando's config.json that this app uses)

struct Settings {
  var centerDeadZone: CGFloat = 50
  var minParentDistance: CGFloat = 150
  var dragThreshold: CGFloat = 15
  var fadeIn: Double = 0.15
  var fadeOut: Double = 0.2
  var markingMode = true
  var soundTheme = ""
  var soundVolume: Float = 0.5

  init() {}
  init(contentsOf url: URL) {
    guard let d = configSection((try? Data(contentsOf: url)).flatMap({ try? JSONSerialization.jsonObject(with: $0) }), "config")
    else { return }
    func num(_ k: String) -> Double? { (d[k] as? NSNumber)?.doubleValue }
    centerDeadZone = CGFloat(num("centerDeadZone") ?? 50)
    minParentDistance = CGFloat(num("minParentDistance") ?? 150)
    dragThreshold = CGFloat(num("dragThreshold") ?? 15)
    fadeIn = (num("fadeInDuration") ?? 150) / 1000
    fadeOut = (num("fadeOutDuration") ?? 200) / 1000
    markingMode = d["enableMarkingMode"] as? Bool ?? true
    soundTheme = d["soundTheme"] as? String ?? ""
    soundVolume = Float(num("soundVolume") ?? 0.5)
  }
}

// MARK: Sounds (Kando sound themes; pitch randomisation is not reproduced)

@MainActor
final class Sounds {
  private var sounds: [String: NSSound] = [:]

  func load(theme: String, volume: Float) {
    sounds = [:]
    let dir = kandoDir.appendingPathComponent("sound-themes/\(theme)")
    guard !theme.isEmpty,
          let raw = ["theme.json5", "theme.json"].lazy.compactMap({ try? String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8) }).first,
          let json = try? JSONSerialization.jsonObject(with: Data(Self.json5ToJSON(raw).utf8)) as? [String: Any],
          let entries = json["sounds"] as? [String: [String: Any]]
    else { return }
    for (event, e) in entries {
      guard let file = e["file"] as? String, let s = NSSound(contentsOf: dir.appendingPathComponent(file), byReference: true) else { continue }
      s.volume = volume * Float((e["volume"] as? NSNumber)?.doubleValue ?? 1)
      sounds[event] = s
    }
  }

  /// Plays the first event name the theme defines (Kando 3 and Kando 2 themes name some events differently).
  func play(_ events: String...) {
    guard let s = events.lazy.compactMap({ self.sounds[$0] }).first else { return }
    s.stop()
    s.play()
  }

  // shortcut: handles the JSON5 that Kando themes use (comments, unquoted keys, trailing commas), not all of JSON5.
  static func json5ToJSON(_ s: String) -> String {
    var out = s
    let rules: [(String, String)] = [
      (#"/\*[\s\S]*?\*/"#, ""),                          // block comments
      (#"(?m)^\s*//.*$"#, ""),                           // line comments
      (#"(?m)([,{\[]\s*)//[^\n"]*$"#, "$1"),             // trailing comments after , { [
      (#"([{,]\s*)([A-Za-z_][A-Za-z0-9_]*)\s*:"#, "$1\"$2\":"),  // unquoted keys
      (#",(\s*[}\]])"#, "$1"),                           // trailing commas
    ]
    for (pattern, template) in rules {
      out = out.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
    }
    return out
  }
}
