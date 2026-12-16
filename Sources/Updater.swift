import AppKit

// Updates from GitHub releases: the latest release's PieMenu.zip replaces this app, then it relaunches.
// The repository is public, so no token is needed.

@MainActor
enum Updater {
  static let repo = "belotte55/pie-menu"
  static var current: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }
  /// Newer release found by the last check.
  static var available: (version: String, zip: URL)?
  private static var notified: String?
  private static var installing = false
  /// Releases are signed with the "PieMenu Signing" certificate; anything else is refused.
  static let requirement = #"=identifier "local.piemenu" and certificate leaf = H"06907a468eaf9ffcbc8742cbd20786c0abbff0bb""#

  private static func ok(_ response: URLResponse) throws {
    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
  }

  static func isNewer(_ a: String, than b: String) -> Bool {
    let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
    for i in 0..<max(x.count, y.count) where (i < x.count ? x[i] : 0) != (i < y.count ? y[i] : 0) {
      return (i < x.count ? x[i] : 0) > (i < y.count ? y[i] : 0)
    }
    return false
  }

  static func check(manual: Bool) async {
    do {
      let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!
      let (data, response) = try await URLSession.shared.data(from: url)
      try ok(response)
      guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let tag = json["tag_name"] as? String,
            let assets = json["assets"] as? [[String: Any]],
            let zip = assets.first(where: { $0["name"] as? String == "PieMenu.zip" })?["browser_download_url"] as? String,
            let zipURL = URL(string: zip)
      else { throw URLError(.cannotParseResponse) }
      let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
      guard isNewer(version, than: current) else {
        available = nil
        if manual { alert("PieMenu est à jour", "Version \(current).") }
        return
      }
      available = (version, zipURL)
      (NSApp.delegate as? AppController)?.updateItem?.title = "Installer la version \(version)…"
      if manual {
        if ask("PieMenu \(version) est disponible", "Version installée : \(current). L'app redémarrera.", "Installer") { await install() }
      } else if notified != version {
        notified = version
        notify("PieMenu \(version) est disponible", "Menu PieMenu › Installer la version \(version)…")
      }
    } catch {
      if manual { alert("Vérification impossible", error.localizedDescription) }
    }
  }

  static func install() async {
    guard !installing else { return }
    guard let (version, zip) = available else { return await check(manual: true) }
    installing = true
    defer { installing = false }
    let app = Bundle.main.bundleURL
    guard FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path) else {
      return alert("Installation impossible", "Pas le droit d'écrire dans \(app.deletingLastPathComponent().path).")
    }
    do {
      let (file, response) = try await URLSession.shared.download(from: zip)
      try ok(response)
      let dir = FileManager.default.temporaryDirectory.appendingPathComponent("piemenu-update-\(version)")
      try? FileManager.default.removeItem(at: dir)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      try run("/usr/bin/ditto", ["-x", "-k", file.path, dir.path])
      let new = dir.appendingPathComponent("PieMenu.app")
      guard Bundle(url: new)?.infoDictionary?["CFBundleShortVersionString"] as? String == version else {
        throw CocoaError(.fileReadCorruptFile)
      }
      do { try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", "-R", requirement, new.path]) } catch {
        return alert("Mise à jour refusée", "PieMenu \(version) n'est pas signé avec le certificat PieMenu.")
      }
      // Swap the bundles once this process has quit, then relaunch.
      let script = """
        i=0
        while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do
          i=$((i + 1)); [ $i -gt 150 ] && exit 1; sleep 0.2
        done
        rm -rf "$1.old" && mv "$1" "$1.old" || exit 1
        if mv "$2" "$1"; then rm -rf "$1.old"; else mv "$1.old" "$1"; fi
        rm -rf "$3"
        open "$1"
        """
      let p = Process()
      p.executableURL = URL(fileURLWithPath: "/bin/sh")
      p.arguments = ["-c", script, "sh", app.path, new.path, dir.path]
      try p.run()
      NSApp.terminate(nil)
    } catch {
      alert("Mise à jour impossible", error.localizedDescription)
    }
  }

  private static func run(_ tool: String, _ args: [String]) throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = args
    try p.run()
    p.waitUntilExit()
    if p.terminationStatus != 0 { throw CocoaError(.fileReadCorruptFile) }
  }

  private static func alert(_ title: String, _ text: String) {
    _ = ask(title, text, nil)
  }

  private static func ask(_ title: String, _ text: String, _ ok: String?) -> Bool {
    NSApp.activate(ignoringOtherApps: true)
    let a = NSAlert()
    a.messageText = title
    a.informativeText = text
    if let ok { a.addButton(withTitle: ok); a.addButton(withTitle: "Plus tard") }
    return a.runModal() == .alertFirstButtonReturn
  }
}
