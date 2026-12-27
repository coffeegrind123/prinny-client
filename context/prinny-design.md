# Prinny design

The default design. Settings → Appearance → **Design**: `Prinny` or `Prinny
Classic`. The approved draft, its rules and its decisions are in
`prinny-mono/design/` (`DESIGN.md`; `Prinny Next v2.html` predates the frame,
edges and corners of 24.12.2026); this file is how the
app implements it. Classic is in `context/classic-design.md`.

The columns fill the window and meet at a 1px line; the page is told from the
rail, the room list and the side panel by its colour. An edge
(`design.Shade.Edge`) means a control can be pressed. Selected is always the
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
| `prinny/PrinnyShell.css.ts` | Rail, columns, page, lists, messages, composer, sign-in |
| `prinny/PrinnySurfaces.css.ts` | Page frame, cards, code, emoji board, menus, the settings dialog, phone sheets |
| `prinny/PrinnyMessages.css.ts` | Inside a conversation: initials, replies, dividers, bubble and compact layouts, polls, composer |
| `prinny/PrinnyPages.css.ts` | Lobby, search, explore, inbox, create forms, gallery, quick switcher, call lobby, sign-in |
| `prinny/PrinnySettings.css.ts` | What is in the settings pages, a room's and a space's too |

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

Amber (`MENTION_AMBER`) is behind a message that mentions or answers you, 8% as
in Classic and 13% while hovered. Name colours are computed to read on it.

## Taken over from Classic

Since 27.12.2026, because they are how a chat is scanned: the amber row and its
bar at the page's edge, the coloured bar on embeds, the rail's marker, the two
lines around a day, the NEW tag, the box around a thread. The rows are where
`MessageReplyHighlight`, `UrlPreview` and `SidebarItem` already draw them, so
Prinny's rules only place them.

`scoped()` takes one selector per argument. A list in one string is scoped in its
first part only, and the rest reaches Classic.

## Where the markup differs from Classic

Only where CSS cannot do it:

- **Phone room header:** Search, voice call and More. Video, Members, Pins and
  Bookmarks move into More (`RoomViewHeader`, `shortHeader`). Eight buttons left
  the room name about 30px.
- **Composer +:** a menu (`AttachMenu`): Upload Files, Create Poll, Share
  Location. On phones also Formatting, which keeps the composer on one line.

- **Dialogs** end in Cancel and the action (`DialogActions`). Classic keeps the
  action alone. A menu that opened a dialog closes with it (`FocusTrap`), and is
  hidden until then by opacity: with `visibility: hidden` its focus trap has
  nothing to focus when it resumes, throws, and the dialog cannot be closed.
- **Initials** instead of a person icon (`UserAvatar`), two letters for a space.
- **Settings:** Profile without its preview, email and password forms behind a
  button, the devices first on Devices, a room's name and topic always editable.
- **Emoji board** cells are 2.5rem, not 3 (`EMOJI_ITEM_REM`), since the board
  counts its columns in script.

CSS finds these by `data-*` attributes (`data-room-intro`, `data-divider`,
`data-result-group`, `data-create-form` and so on). They do nothing in Classic.

`roleNameColors` and `ownBubblesRight` replace `legacyUsernameColor` and
`bubbleOwnRight`. The old ones were stored as false for everyone who changed any
setting, so they could not be given a new default; `migrateSettings` keeps
Classic as it was.

## Pictures

One viewer. In a room a photo opens the media feed (`features/room/gallery`);
anything with no feed around it opens `components/photo-viewer`, the same stage
for a single picture. They share `useStageZoom` and `viewer.css.ts`.

Menus and the emoji board become bottom sheets on phones in CSS alone, by
overriding the position `PopOut` writes inline.

## Embeds (both designs)

`components/url-preview/`. `ExpandableText` cuts a card's text by `EMBED_TEXT`
in `utils/clipText.ts` (140 characters, or 6 lines) and is for every card.
`QuotedPostBox` draws the post another one quotes from a `QuotedPost`, which
`vxQuotedPost` and `bskyQuotedPost` in `utils/socialEmbed.ts` make. Its media
follows the post's own in the feed's order; the feed finds a picture by its place.

`PostContent` puts the author's picture beside a post that is only text, and
`PostStats` draws the counts. `bskyEmbedImages` is the one reader of Bluesky's
picture embeds (`images#view`, `gallery#view`).

## Emoji board (both designs)

`components/emoji-board/`. `plugins/emojiSupport.ts` leaves out what the emoji font
cannot draw. It has to measure the font in use (Twemoji, or the system's with that
setting off), loaded, and compares pixels where the font's empty box is as wide as
an emoji. GIF and Mashup bring their own search field, `PickerToolbar`, which each
design puts where the Emoji tab has its own.

## User cards (both designs)

`useUserProfileClick(roomId)` opens the card for the `data-user-id` of whatever
was clicked. An avatar that stands for a person uses it, unless the click already
means something else: a row that opens a chat, an autocomplete entry, read receipts.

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
