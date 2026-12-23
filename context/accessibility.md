# Accessibility

The rules are in `prinny-mono/design/DESIGN.md`. This is how the app keeps them,
in both designs.

| Use | From | It gives |
|---|---|---|
| `FocusTrap` | `components/focus-trap` | Focus goes in, and back to the opener unless something else took it |
| `Menu`, `MenuItem` | `components/menu` | Menu roles, a name from the opener, arrows, Home, End, first letters |
| `Menu kind={MenuKind.Panel}` | same | A menu-shaped box with fields or text: a small dialog. Needs `aria-label` |
| `Menu kind={MenuKind.Plain}` | same | The look only, for bars and lists in a page |
| `Dialog`, `Modal`, `DialogTitle` | `components/dialog` | Modal, named by its title, the app behind it inert |
| `Switch`, `Checkbox` | `components/labelled-control` | Named by the `SettingTile` they are in |
| `PageTitle`, `PageNavTitle` | `components/page` | The `h1`, or `h2` in a dialog |

ESLint (`no-restricted-imports`) refuses the folds and focus-trap-react
originals.

- **An opener** needs `aria-haspopup` and `aria-expanded`.
- **Messages** are one Tab stop. `features/room/rovingRows.ts` moves it on the
  page itself, because passing the current row down would redraw every message.
- **New messages** are read out by `MessageAnnouncer`. The timeline is a log with
  `aria-live="off"`, or loading history would read all of it.
- **Escape** in an empty field closes the overlay. In a filled one it leaves the
  field, and the next one closes.
- **`maximum-scale`** is set on iOS only (`utils/fieldZoom.ts`). There it stops
  zooming into fields; elsewhere it would block pinch zoom.

## Checking it

In `design/checks/live/` (see its files' first lines): `keys.mjs` for the
keyboard, `axe.mjs` with every rule on, `reach.mjs` for zoom, tap sizes and high
contrast, `themes.mjs` for contrast in all 28 themes.

axe still reports two things that are fine: the initials on a space's tile differ
from its name, and an open menu is outside the landmarks.

Not checked: a real screen reader, and the inside of a running call.
