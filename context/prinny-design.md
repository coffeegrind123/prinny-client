# Prinny design

The default design. Settings → Appearance → **Design**: `Prinny` or `Prinny
Classic`. The approved draft, its rules and its decisions are in
`prinny-mono/design/` (`DESIGN.md`, `Prinny Next v2.html`); this file is how the
app implements it. Classic is in `context/classic-design.md`.

One canvas, one raised sheet. The rail, the room list and the side panel lie
flat on the canvas and only the current page is raised. Selected is always the
raised fill. Every column, button and menu entry is where Classic has it.

## Who gets it

Everyone, once. Every settings blob saved before 23.12.2026 holds `uiDesign:
'prinny'` or `'liquid'`, chosen or not, because changing any setting stores all
of them. `'prinny'` now means this design, an unknown value reads as it
(`resolveDesign`), and Classic is a new value, `'classic'`, that only a choice
made since can have stored. There is no migration flag to keep.

Liquid is gone. Its code, tokens and springs were removed.

## How it is wired

```
uiDesign ──► useDesign() ─┐
theme id ─────────────────┴► ThemeManager ──► <body class="… prinny-next prinny-next-<theme id>">
                                                                │
             src/app/design/prinny/*.css.ts  ◄──────────────────┘  every rule is scoped under body.prinny-next
```

| File (`cinny/src/app/design/`) | What |
|---|---|
| `scope.ts` | `Design`, the body classes, `PRINNY` selector prefix, `resolveDesign()` |
| `prinny/palette.ts` | From a theme's few colours to the design's surfaces, inks, names and code colours; and those as folds' `color` contract |
| `prinny/themes.ts` | The palette per theme id |
| `prinny/PrinnyTokens.css.ts` | The `design` contract, type scale, radii, and one block of colours per theme |
| `prinny/PrinnyComponents.css.ts` | folds components |
| `prinny/PrinnyShell.css.ts` | Rail, columns, sheet, lists, messages, composer, sign-in |
| `prinny/PrinnySurfaces.css.ts` | Pages, lobby, cards, code, polls, emoji board, menus, settings, phone sheets |

Every selector starts with `body.prinny-next`, which outranks a folds base plus
variant whatever order the stylesheets load in. A vanilla-extract class can be a
list; `sel()` / `base()` take the one entry that is its own.

## Colour

Four surfaces: canvas, page, inset, raised (`Background`, `Surface`,
`SurfaceVariant`, `Secondary` to folds). `derivePrinnyTokens` makes a missing
step when a palette gives one colour for two of them, and moves text colours in
lightness until they reach 4.7:1 on the nearest surface, hovered. Status, name
and code colours keep their hue. `palette.test.ts` holds all 28 themes to AA, so
a new theme needs only an entry and a green test.

Presence is a shape as well as a colour (solid, bitten, ring), because some
themes' green and orange are nearly the same.

## Where the markup differs from Classic

Only where CSS cannot do it:

- **Phone room header:** Search, voice call and More. Video, Members, Pins and
  Bookmarks move into More (`RoomViewHeader`, `shortHeader`). Eight buttons left
  the room name about 30px.
- **Composer +:** a menu (`AttachMenu`): Upload Files, Create Poll, Share
  Location. On phones also Formatting, which keeps the composer on one line.

Menus and the emoji board become bottom sheets on phones in CSS alone, by
overriding the position `PopOut` writes inline.

## Your profile card (both designs)

`features/own-profile/`. Your avatar opens it, in the rail (`ProfileTab`) or in
the top bar (`TopBarProfile`). It holds your presence, the ways into Settings
and Switch Account (`context/accounts.md`). A presence picked there is kept in
account data; `ChosenPresenceRestore` applies it on start and follows a choice
made on another device.

## Settings (both designs)

`features/settings/menu/catalog.ts` lists every setting once: page, section,
wording, stored key, and what it depends on. The pages are drawn from it and the
search reads it. A plain switch needs only an entry there. Anything else names a
control or block mapped in `controls.tsx`.

`catalog.test.ts` fails when a key in the settings store has no home, when a
title is used twice, or when a row depends on something its device lacks. A
setting that depends on another stays visible, disabled, and says what it needs.

## Checking it

- `npm test`: `design/` and `features/settings/menu/`.
- Live: `context/live-testing.md`. Look at a phone width, Light, and a theme
  with a coloured background such as Nord.
- With Classic selected the body must carry no `prinny-next` class. Screenshots
  of Classic before and after this design were identical except where a shared
  bug was fixed.
