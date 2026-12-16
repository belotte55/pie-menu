# PieMenu

Native macOS (Swift/AppKit, no dependencies) stand-in for [Kando](https://github.com/kando-menu/kando).
It reads Kando's own files in `~/Library/Application Support/kando/` (`menus.json`, `config.json`,
sound themes) and reloads them on change. It never writes to them.

## Build and install

```sh
./build.sh                 # needs Kando.app once, to copy its icon font and SVG icons
cp -R PieMenu.app /Applications/
open /Applications/PieMenu.app
```

Quit Kando first, otherwise both apps react to the same shortcut.
The menu bar icon lets you edit `menus.json`, enable "Open at login" and quit.

## Supported

- Both menu formats: Kando 2 (`command`, `hotkey`, `macro`, `text`, `uri`, `file`, `redirect`,
  `settings`, `submenu`) and Kando 3 workflows (all 15 action types).
- Fixed item angles (same algorithm as Kando, checked by `tests/angles.sh <kando-src>`).
- Click, marking mode (drag through submenus), hover mode, quick-select keys, Escape,
  right click to close, centered and anchored menus.
- Icons: Material Symbols, Kando's own icons, base64, file, emoji, user icon themes.
- Sound themes (no pitch variation).

Hotkey, macro and text items need Accessibility permission (macOS asks on first use).
The app is ad-hoc signed, so macOS asks again after each rebuild.

## Not supported

The graphical editor, menu themes (one built-in dark style), menu conditions
(app/window/screen area), gamepad, achievements, hover/scroll workflows.

## Testing

```sh
PIEMENU_DRY_RUN=1 PieMenu.app/Contents/MacOS/PieMenu --selftest /tmp/snaps   # scripted run, nothing executed
PIEMENU_DRY_RUN=1 PieMenu.app/Contents/MacOS/PieMenu --open Home             # open a menu, actions only logged
```
