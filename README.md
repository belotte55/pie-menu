# PieMenu

Native macOS (Swift/AppKit/SwiftUI, no dependencies) stand-in for [Kando](https://github.com/kando-menu/kando),
with its own menu editor.

Menus and settings live in `~/Library/Application Support/PieMenu/piemenu.json`:
`{ "piemenuExport": 1, "menus": <Kando menus.json>, "config": <Kando config.json> }`.
On first launch it is created from Kando's `menus.json` and `config.json` when they exist (Kando's
files are never written). The menu reloads the file when it changes. Icon and sound themes are
still read from Kando's folder.

## Install

Download the latest release without Safari's quarantine (the app is not notarized):

```sh
curl -L https://github.com/belotte55/pie-menu/releases/latest/download/PieMenu.zip -o /tmp/PieMenu.zip \
  && ditto -x -k /tmp/PieMenu.zip /Applications && open /Applications/PieMenu.app
```

The app checks for a newer release at launch and every day, and installs it from its menu bar icon
(or the version number at the bottom of the editor). Releases are signed with a fixed self-signed
certificate, so the Accessibility permission survives updates.

## Build and release

Release: `./release.sh [patch|minor|major]` (default patch) bumps `VERSION`, commits it, builds, zips and creates the GitHub release.

## Build from source

```sh
./build.sh                 # Apple Silicon, macOS 14+
cp -R PieMenu.app /Applications/
open /Applications/PieMenu.app
```

Quit Kando first, otherwise both apps react to the same shortcut.
The menu bar icon opens the editor (`Modifier les menus…`), enables "open at login" and quits.

## Editor

Menus on the left, a live preview of the menu with its item list below, the selected item on the
right. Every change is saved within a second; ⌘Z undoes. In the preview: click selects, dragging an
item fixes its angle, double-click opens a submenu. ⌘-click (preview or list) selects several items; ⌘C and ⌘V
copy them within a menu or to another one, at the same angles. ⌘N adds an item, ⌘T tests the menu: in test
mode nothing runs, a notification lists what would have. Import/export at the bottom left takes a
PieMenu export or Kando's `menus.json`.
Each item's picture can be resized (50 to 160 %, where it fills the circle). When a picture's edge is one
plain color, the circle takes that color.
Items are edited through presets (command, open menu, submenu, hotkey, text, link, file); any other
workflow is shown read-only and kept as is.

## Supported

- Both menu formats: Kando 2 (`command`, `hotkey`, `macro`, `text`, `uri`, `file`, `redirect`,
  `settings`, `submenu`) and Kando 3 workflows (all 15 action types).
- Fixed item angles (same algorithm as Kando, checked by `tests/angles.sh <kando-src>`).
- Click, marking mode (drag through submenus), hover mode, quick-select keys, Escape,
  right click to close, centered and anchored menus.
- Icons: Material Symbols (all ~3900), SF Symbols, brand logos from [Simple Icons](https://simpleicons.org) (CC0,
  Kando's `simple-icons` themes), installed apps' icons, Kando's own icons, base64, file, emoji, user icon themes.
  `tools/icons.mjs` regenerates the icon lists (simple-icons 16.41.0, material-symbols 0.51.0).
- Sound themes (no pitch variation).
- `{{app_name}}`, `{{window_name}}`, `{{pointer_x}}`, `{{pointer_y}}` in commands and links, like Kando.
- Updates are installed only when signed with the PieMenu certificate.

Hotkey, macro and text items need Accessibility permission (macOS asks on first use).
`build.sh` signs with the "PieMenu Signing" certificate from `~/Library/Keychains/piemenu-signing.keychain-db`
(passwordless, release machine only); without it the app is signed ad hoc and macOS asks again after each rebuild.
To create it: a self-signed certificate with the codeSigning extended key usage, imported with
`security import id.p12 -k <keychain> -T /usr/bin/codesign`. A new certificate means one more Accessibility prompt.

## Not supported

Editing quick-select keys and multi-action workflows, menu themes (one built-in dark style), menu conditions
(app/window/screen area), gamepad, achievements, hover/scroll workflows.

## Testing

```sh
PIEMENU_DRY_RUN=1 PieMenu.app/Contents/MacOS/PieMenu --selftest /tmp/snaps   # scripted run, nothing executed
PIEMENU_DRY_RUN=1 PieMenu.app/Contents/MacOS/PieMenu --open Home             # open a menu, actions only logged
PIEMENU_DIR=/tmp/pm PIEMENU_DRY_RUN=1 PieMenu.app/Contents/MacOS/PieMenu \
  --editor-snapshots /tmp/shots tests/demo-config.json                         # editor checks + screenshots
```

`PIEMENU_DIR` points the app at another folder for `piemenu.json`. The self-test expects the menus
of the author's config (Home, Tools, …).
