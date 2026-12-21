# Element ↔ Prinny feature gap analysis

**Compared (13.12.2026):** `element-hq/element-web` @ `9eb31af` (tag `v1.12.36`, latest stable,
2026-11-24; fetched into the shallow clone at `~/element-web`) against `coffeegrind123/prinny` @
`c00dcdc6` (`main`) as vendored in `prinny-client` @ `3d3b9c7` (release v4.11.293), plus the Tauri
shell in `prinny-client/src-tauri`.

Previous snapshot (August 2026): Element 1.12.25 @ `7711207` vs Prinny @ `fcecd833` (4.11.10). Most
of the old top-12 closed in cinny `b3946e0` + prinny-client `f96ddb0` (24.08.2026); the pinned banner it added was later
removed on purpose (`97a0ab3`).

**Method:** file/marker sweep of both trees (msgtype constants, MSC identifiers, component
directories, settings keys, slash-command tables, dialog inventories), then read of the relevant
implementations on both sides. Element's changes since 1.12.25 were taken from a tree diff
`7711207..v1.12.36` and the "Features" sections of the 1.12.26–1.12.36 release notes. Every
"missing" line below was verified by grep returning nothing in the cinny tree, not inferred from
memory or from `CHANGELOG.md`. Where a thing exists but is thinner than Element's, it is listed as
*partial* with what is actually there.

Element merged `matrix-react-sdk` into this repo, so everything lives under `apps/web/src`
(web/frontend) and `apps/desktop/src` (Electron shell). Element paths are relative to those; Prinny
paths are relative to `cinny/src` unless they start with `src-tauri/`.

---

## Summary — the gaps worth acting on

Ranked by (user-visible value ÷ effort), highest first.

| # | Gap | Effort | Notes |
|---|-----|--------|-------|
| 1 | ~~**"Share where I am" on desktop/Android**~~ | S | **Done in code 13.12.2026** (prinny-client `953161e`, cinny `9710736`): Linux one-shot geolocation gate (`src-tauri/src/location.rs`), macOS private `_webView:requestGeolocationPermissionForFrame:decisionHandler:` added to wry's delegate (main frame only) + `NSLocation*` keys, Android `ACCESS_*_LOCATION`. Live shares now wait for a first fix. **Not yet run on a device**: see "Capture-permission plumbing status" |
| 2 | ~~**Thread list + thread unreads**~~ | M | **Done 13.12.2026** (cinny `652abfd`), live-tested on Synapse 1.167 with two users: per-room thread list (All / My, `GET /threads`), per-thread unread badges, thread-scoped receipts, cross-room Threads activity menu, setting `threadRepliesInTimeline` (default on; off = Element behaviour with `thread_id: "main"` receipts). Built without the sdk's `threadSupport` mode — see §C |
| 3 | ~~**Report room / report user**~~ | S | **Done 19.12.2026** (cinny `807ecbd`), live-tested on Synapse 1.167 (rows in `room_reports` / `user_reports`, ignore list set): Report Room in the room-list and header menus, Report User in the profile ⋯ menu, stable or unstable endpoint per `/versions` (`utils/report.ts`). Correction: Element 1.12.36 has **no** Report User; that half goes beyond Element (spec v1.14, MSC4260). Synapse silently drops reports about users on other servers; the dialog says so |
| 4 | ~~**Bundled link previews in E2EE (MSC4095)**~~ | S/M | **Done 19.12.2026** (cinny `7201287`), live-tested on Synapse 1.167 with two users in an encrypted room: reading `com.beeper.linkpreviews` (setting `readBundledUrlPreviews`, on; full entries replace `/preview_url`, `matched_url`-only entries are fetched, `[]` hides every card, unbundled links get no card), "only sent previews in encrypted rooms" (`encUrlPreviewBundledOnly`, off; zero `/preview_url` calls measured), and sending (`sendBundledUrlPreviews`, off): a composer strip with a remove button per preview, images encrypted in memory while typing and uploaded on send as `beeper:image:encryption`, edits keep the original's entries. Dedicated embeds (YouTube, X, Bluesky, ...) still own their links; the bundle only replaces the homeserver's answer. Element 1.12.36 puts both halves behind one labs flag, default off (`feature_msc4095_url_preview_bundle`); its code now lives in `apps/web/src/utils/messages.ts` (send), `utils/UrlPreviewFetcher.ts` and `viewmodels/message-body/UrlPreviewGroupViewModel.ts` (read) |
| 5 | ~~**Remaining slash commands**~~ | S | **Done 19.12.2026** (cinny `4af6ca9`, fix `a6a7090`), live-tested on Synapse 1.167: `help` (dialog by category, plus the room's bot commands), `msg`, `spoiler` (always HTML, Element's `<span data-mx-spoiler>`), `jumptodate` (`YYYY-MM-DD` is local midnight like Jump to Time, a time may follow; Element reads UTC and gates it behind a labs flag), `verify` (warning dialog, fingerprint check, `crossSignDevice`; refuses in plain words when this device lacks the self-signing key), `devtools` (room settings › Developer Tools, still behind our Enable switch), `addwidget` (URL or `<iframe>` embed code; https only through `checkWidgetUrl`, Element also takes http; no Jitsi conversion, a Jitsi URL becomes a plain custom widget), `holdcall`/`unholdcall` (Element's act on legacy 1:1 calls; ours turn Element Call's mic, camera, screen share and sound off and restore them, so the others see a muted participant, not "on hold"). Bad arguments now open a dialog and keep the composer text, for every command with a check |
| 6 | ~~**Bulk redact (remove recent messages)**~~ | S/M | **Done 19.12.2026** (cinny `a68ca57`), live-tested on Synapse 1.167 (room v12, creator + PL 0 member; redactions and reasons checked in `redactions` / `event_json`). Correction: the old row said nothing existed, but `/delete` already redacted by sender and period; what was missing was Element's dialog. "Remove Recent Messages" in the profile ⋯ menu (`components/bulk-redact/`): period 1 h / 24 h / 7 d / 30 d / all time, count before confirming, "Keep system messages" (default on, as Element), optional reason, progress and failures. Element counts only the events the client has loaded; ours scans the server (`/timestamp_to_event` + `/messages` with a sender filter, `utils/bulkRedact.ts`, shared with `/delete`). Both skip create / server ACL / encryption / redaction events. Shown with the redact power level, and on your own profile for your own messages; hidden in spaces |
| 7 | ~~**Audio output device, call network toggles**~~ | S | **Done 19.12.2026** (cinny `63a4de4`), live-tested on Synapse 1.167 + LiveKit with two users and Chrome's fake devices: Settings › General has an output device and a camera next to the microphone. The speaker goes to every media element of our document (`utils/audioOutput.ts`, `setSinkId`; hidden on WebKit, which has none; an unplugged device falls back to the default). Correction: calls never used our microphone or processing settings. Element Call is same-origin and keeps its own copies in localStorage (`matrix-setting-audio-input/-output/-video-input`, `-echo-cancellation`, `-noise-suppression`, `-auto-gain-control`); `plugins/call/callDeviceSettings.ts` now writes them and reads back a device picked inside the call (measured: the call's `getUserMedia` asked for our microphone and camera with `exact` ids, bob's audio played on the chosen speaker). Element Call patch 0007 makes its `Setting` follow `storage` events, so a device changed in our settings mid-call switches the call (checked on the CI web build v4.11.300: the remote audio moved to the new speaker and the call reopened the new microphone). The processing switches are read at join, as Element Call always did. Correction: Element's P2P and fallback-ICE toggles sit under "Legacy voice and video settings" and only affect legacy 1:1 calls; Element Call asks for `turnServers: false` and uses LiveKit's TURN, so they would do nothing here and are not added |
| 8 | ~~**QR login / device pairing (MSC4108)**~~ | M | **Done 20.12.2026** (cinny `234e23b`), live-tested on Synapse 1.167 + MAS 1.31 in both directions against a second device running the same sdk (`scripts/live-test/qr-peer/`). **Link New Device** (Settings › Devices) shows a code for a new device to scan; after the check code and approval on the server's sign-in page, the new device gets tokens and the account's cross-signing and backup keys (measured: its master key equals the published one). **Sign in with QR code** (login page, when the server advertises `org.matrix.msc4108`) shows a code for a signed-in device to scan, stores an OAuth-native session, then imports the received keys after checking them against the published identity and cross-signs itself (measured: the new device carries the self-signing key's signature). Both directions are show-only, as in Element web. It is the 2024 version of MSC4108, the only one matrix-js-sdk has (45.2 and 45.4; no MSC4388); Element 1.12.36 runs the same sdk and keeps it behind the config-only labs flag `feature_login_with_qr`, off by default. Ours shows whenever the server supports it: nothing changes for other users. New groundwork: OAuth-native sessions with rotating refresh tokens (`client/oauthTokens.ts`). Every refresh runs under a Web Lock, and tabs share what was spent through IndexedDB, because localStorage lags between Chromium tabs (measured: a second tab spent the same refresh token 8 ms later, MAS answered and revoked the first tab's pair, and the origin logged out). Logout revokes both tokens. Beyond Element: on Link, the approval page address comes from the new device; Element opens it unchecked, ours only on our own sign-in provider's origin. Server facts measured on the way: Synapse turns MSC4108 on only with MAS; a session lasts 60 s from creation and is never extended, so the whole exchange has to fit (a scripted run takes ~16 s); MAS 1.31 refuses the sdk's default `response_types: ["code"]` for a device-code client, and by default sends no `verification_uri_complete`, so the approving user types the code the new device shows. Cancelling sends the failure message and deletes the rendezvous at once (the sdk's `cancel`), so the other device usually sees the session vanish rather than "cancelled"; Element does the same. Not tested: a real Element X on either side, and a soft logout of an OAuth session (it offers password/SSO re-login, which turns the session into a compat one). After a restart the sdk refreshes on the first 401, since no expiry is stored |
| 9 | ~~**Room-list custom sections**~~ | M | **Done 20.12.2026** (cinny `816b36d`), live-tested on Synapse 1.167 against Element web 1.12.36 logged in as the same user. Sections are stored the way Element stores them: the room tag `element.io.section.<uuid>` says which rooms are in one, and `im.vector.web.settings` holds `RoomList.CustomSectionData` (name, the space it was made in) and `RoomList.OrderedCustomSections` (order, with Element's `chats` and People entries kept); our writes merge into that event and leave Element's other settings alone. Measured both ways: Element showed our sections, order and members, including one moved below the plain list, and a section made in Element (with a room and a DM picked in its dialog) appeared here live. Behind the setting `roomListSections`, off (turning it on also shows sections made in Element). Sections show in Home, Rooms, Direct and every space, above or below the plain list as the stored order says, holding the view's own rooms (`utils/roomSections.ts`, 25 tests; tag writes `utils/roomSectionWrites.ts`, 4 tests; store `hooks/useRoomSections.ts`; UI `features/room-sections/`). Create from a list's ⋯ menu or a room's Move to Section (room preselected), with Element's room picker; edit (rename, add, remove rooms), Move Up/Down, drag a header onto another, remove (rooms go back and their tags are cleared; Element leaves stale tags); drag a room onto a section or back onto the plain list; collapse per view, Collapse/Expand All, unread badge on a collapsed header; the unread filters apply and hide sections left empty, as in Element. A room is in one section; as Element does, moving one in clears `m.favourite`/`m.lowpriority` and a favourite is shown pinned in the plain list instead of its section. An empty section shows in the space it was made in, or in the home views while it is empty everywhere (so a section of rooms is not an empty heading on the Direct page). Not ported: Element's Invites and People sections (we have the Inbox and the Chats list) and its persisted filter chips |
| 10 | ~~**Policy lists (Mjolnir ban lists)**~~ | M | **Done 20.12.2026** (cinny `f0d4376`), live-tested on Synapse 1.167 against Element web 1.12.36 (labs `feature_mjolnir` on through its config) logged in as the same user. Element 1.12.36 still has it only behind that labs flag, off by default; ours is behind the setting `policyLists`, off. Stored where Element stores it: `im.vector.web.settings` keys `mjolnirRooms` (every list, the personal one first) and `mjolnirPersonalRoom`; the personal list is a private room named "My Ban List" with Element's topic, rules are `m.policy.rule.user|room|server` with state key `rule:<entity>`. Measured both ways: Element listed our personal rule and hid the senders our personal and subscribed lists ban; a rule added in Element's settings hid that user here live, and removing it here showed them again in Element. Settings › Account › Policy Lists: add rules (user, server, room ID/alias, `*`/`?` globs; Element's field takes users and servers only), subscribe by alias or ID (joins the room), view a list's rules, rejoin a list room you are no longer in, unsubscribe with or without leaving (Element always leaves). What a match does: the message body is replaced by a note with Show, remembered per event (timeline incl. encrypted and stickers and polls, thread panel, Inbox notifications page; Element hides only in the timeline); invites from a banned user or server, or to a room a room rule matches (ID or canonical alias), go into the spam invites (Element ignores room rules); no OS notification for a banned sender (Element still notifies). Rule events in a list room read as Element words them (created / updated / changed / removed). Also differs on purpose: only `m.ban`, `org.matrix.mjolnir.ban` and the MSC4204 takedowns act (Element acts on any recommendation; the spec says to ignore unknown ones), a rule with an empty reason counts (Element drops it; ours always write one, so Element reads them), and we write the stable `m.ban` (Element writes `org.matrix.mjolnir.ban`; both read both). Found live and fixed before commit: at startup, messages from a sender banned by a list subscribed shortly before showed for about a second, because the sync store loaded at startup predated the subscription and the list room; rules are now cached per account (`utils/policyRulesCache.ts`) and a cached list counts until its room loads (reproduced with a control: leak without the cache, none with it). `im.vector.web.settings` writes now go through one shared pending copy (`utils/elementWebSettings.ts`), also used by room sections. Model `utils/policyLists.ts` (21 tests), cache 5, shared settings store 3, reveal store 3; store `hooks/usePolicyLists.ts`. 880 tests in all. Not done: MSC4205 hashed entities, and unread counts still include hidden messages (they come from the server's push rules) |
| 11 | ~~**Desktop persistent encrypted-search index**~~ | L | **Done 20.12.2026** (cinny `a067a29` + fix `a76f444`, prinny-client `5414a73` + `9a4465a`), live-tested on the CI Linux build (v4.11.306/.307) driven by WebKitWebDriver in a throwaway Ubuntu 22.04 container with Xvfb and GNOME Keyring, against Synapse 1.167 with encrypted history sent by a second user. **Premise correction:** Seshat cannot be linked into the app: it pins `serde =1.0.118` / `serde_json =1.0.61` (tantivy 0.12), Tauri needs newer. Ours is `src-tauri/src/event_index/`: one SQLCipher database per account+device (`<app data>/EventStore/<hash>/`, dir 0700 on Unix) holding events, an FTS5 index (tokenizers `words` = unicode61, `stemmed` = porter, `ngram` = trigram; switching rebuilds from stored text, no re-crawl) and checkpoints; raw key in the OS keyring (keyring-core + Credential Manager / login keychain / Secret Service over zbus). No keyring: refuses (Element falls back to the constant `DEFAULT_PASSPHRASE`). SQLCipher on CommonCrypto (macOS), vendored OpenSSL (Windows, Linux); desktop only. 30 Rust tests in `macos-check`. Page side `utils/eventIndex/` (EventIndexer crawler re-derived from Element's EventIndex.ts, live events, redactions incl. v11 `content.redacts`, late-key decryptions; MergedSearch), in-room search reads the index then scans on from the crawler's checkpoint, the Search pages merge server + index results. Setting `encryptedSearchIndex`, off; Settings › General › Message Search. Differs on purpose: no forward checkpoint (the live timeline is indexed directly; Element's forward crawl re-downloads it), edits are rows of their own with only the newest valid one searched, logout deletes the index. Live: 351 events crawled and exactly counted, plaintext grep of the DB+WAL zero hits (positive control: the same grep finds the user id in WebKit's IndexedDB), restart reopens with 0 `/messages` requests, merge (1 encrypted + 3 plain `pineapple`), edits/redactions from history and live, all three tokenizers, no-keyring error and Try Again, turning off deletes dir + keyring entry. Not tested: a real Windows/macOS run (Credential Manager, keychain prompts) |
| 12 | **OS-level picture-in-picture for calls** | M | Element 1.12.34 uses the Document Picture-in-Picture API. Whether WebView2/WKWebView/WebKitGTK expose it is unverified |

Everything else is enumerated below by area.

---

## A. Composer and sending

| Feature | Element | Prinny | Verdict |
|---|---|---|---|
| Voice messages | `audio/VoiceRecording.ts`, `components/views/rooms/VoiceRecordComposerTile.tsx`, `utils/createVoiceMessageContent.ts` | `app/plugins/voice-recorder/VoiceRecorder.ts` (opus-recorder, 900 s cap, 44-bucket waveform), `app/features/room/voice/VoiceRecordBar.tsx`, `msgContent.ts:180 getVoiceMsgContent`; render `components/message/content/VoiceContent.tsx`, `app/utils/voice-message.ts` | parity |
| Polls | `PollCreateDialog.tsx`, `MPollBody.tsx`, `PollHistoryDialog` | `app/features/room/poll/PollCreatePrompt.tsx` (disclosed/undisclosed), `PollHistoryPrompt.tsx`, `components/message/content/PollContent.tsx` | parity |
| Location share | `components/views/location/*` (maplibre-gl) | `app/features/room/location/LocationPicker.tsx`, `app/plugins/maplibre.ts`; maps behind `showMaps`, **default off** | parity in code; platform permissions fixed in code 13.12.2026, not device-verified (Summary #1) |
| Live location (beacons) | `components/views/beacon/*`, `OwnBeaconStore.ts` | `app/plugins/live-location.ts` (MSC3672, 15 min / 1 h / 8 h), `LiveLocationBanner.tsx` | parity; a share now fails up front without a first fix (cinny `9710736`) |
| Stickers | integration-manager sticker picker | own image-pack system, MSC2545 packs, Telegram import, zip download | **ours is better** |
| Rich-text (WYSIWYG) composer | `@vector-im/matrix-wysiwyg` | Slate markdown editor + toolbar; optional Discord-style markdown | parity-ish, not worth porting |
| LaTeX / maths | `katex`, labs `feature_latex_maths` | `app/plugins/katex.ts`, `app/hooks/useKatex.ts`; setting `renderMaths`, **default off** | parity |
| Spoilers | `/spoiler` + `data-mx-spoiler` | editor mark + rendering; no `/spoiler` command | parity |
| Slash commands | 34: `spoiler plain html jumptodate nick myroomnick roomavatar myroomavatar myavatar topic roomname invite part remove ban unban ignore unignore devtools addwidget verify discardsession rainbow rainbowme help whois rageshake query msg holdcall unholdcall converttodm converttoroom me` | 51 in `app/hooks/useCommands.ts` incl. `nick topic roomname roomavatar myavatar whois query plain html rainbow rainbowme discardsession upgraderoom status poll location` + five effects; bot commands in the `/` menu | parity since 19.12.2026 (row 5); `rageshake` is §I |
| Drag-and-drop upload | yes | yes (ours also disables Tauri's native handler) | parity |
| Caption / filename on attachments | yes | yes; `info.duration` on audio now sent (`msgContent.ts:153`) | parity |
| Bundled URL previews (MSC4095) | 1.12.30: send/receive `com.beeper.linkpreviews` in E2EE, edit them in the composer (labs flag, off) | `utils/bundledUrlPreviews.ts` (read), `utils/bundledUrlPreviewSend.ts` + `hooks/useComposerUrlPreviews.ts` (send), `features/room/ComposerUrlPreviews.tsx` (composer strip); reading on, sending off | parity |

## B. Timeline and message actions

| Feature | Element | Prinny | Verdict |
|---|---|---|---|
| Forward message | `ForwardDialog.tsx` | `app/features/room/message/ForwardPrompt.tsx` (multi-room) | parity |
| Edit history | `MessageEditHistoryDialog.tsx` + word diff | `app/features/room/message/EditHistoryPrompt.tsx`, server-fetched; no word diff | parity-ish |
| Pinned messages | `PinnedMessagesCard.tsx` + `PinnedMessageBanner.tsx` | `app/features/room/room-pin-menu/` list | partial **by choice** — banner shipped in `b3946e0`, removed in `97a0ab3` after users found it in the way |
| Report message | `ReportEventDialog.tsx` | `Message.tsx:765` | parity |
| Report room / report user | `ReportRoomDialog.tsx` (no user report in 1.12.36) | `components/report-prompt/`, `utils/report.ts`; room menus + profile ⋯ menu | **ours is ahead** (user reports) |
| Bulk redact | `BulkRedactDialog.tsx` (loaded events only) | `components/bulk-redact/` from the profile ⋯ menu, `utils/bulkRedact.ts` (server scan by period, shared with `/delete`) | parity since 19.12.2026 (row 6) |
| View source | yes | yes | parity |
| Read receipts | avatar row | both styles + read times in "seen by" | **ours is ahead** |
| Chat effects | `effects/` (6 incl. spaceinvaders) | `app/plugins/effects/`, `app/features/room/ChatEffects.tsx`: confetti, fireworks, snowfall, rainfall, hearts; skipped on reduced motion | parity (no spaceinvaders) |
| Big emoji, autoplay, code line numbers | settings toggles | jumbo emoji (`MsgTypeRenderers.tsx:152`), low animation mode; no code line numbers | minor |
| Jump to date (MSC3030) | labs `feature_jump_to_date` | `app/features/room/jump-to-time/` | **ours is ahead** |
| Mark as unread | yes | yes | parity |
| Hidden events / dev mode | yes | yes | parity |

## C. Threads

Shipped in `b3946e0`: `app/features/room/thread/ThreadSummary.tsx` shows reply count on the root,
`ThreadView.tsx` opens the thread beside the room (full screen on mobile) with its own composer.

Shipped in `652abfd` (13.12.2026):

- `ThreadListPanel.tsx` + `hooks/useThreadList.ts` — Element's `ThreadPanel`: All / My threads from
  `GET /rooms/{id}/threads`, newest activity first, unread threads on top, live updates. Opened from
  the header's Threads button (More Options on phones); a thread opened from it has Back.
- `features/thread-activity/` + `sidebar/ThreadsTab.tsx` (top bar: `TopBar.tsx`) — the cross-room
  Threads Activity Centre.
- `state/threadUnreads.ts` — per-thread counts. Sync already carries `unread_thread_notifications`
  (the sdk's default filter asks for them whenever the server supports MSC3773, `sync.ts:622`), and
  `Room.getUnreadNotificationCount` already adds them to the room badge. The sdk keeps them in a
  private map with no way to list thread ids, so the store reads it by name (checked on 45.2.0).
- Receipts (`utils/notifications.ts`, `utils/threads.ts` `receiptThreadId`): the thread view sends
  `thread_id: <root>`; the main timeline sends unthreaded while replies are shown in it, and
  `thread_id: "main"` (plus a separate fully-read marker, since `/read_markers` has no `thread_id`)
  when the new setting hides them. Servers without threaded receipts stay unthreaded.
  `roomToUnread` keeps the remaining thread counts after a threaded receipt instead of clearing.

Why not the sdk's `threadSupport`: it moves every thread reply out of the main timeline into
per-thread timelines, which contradicts the default (replies stay in the room) the user chose, and
the thread list, counts and receipts all work without it. `createThreadsTimelineSets` /
`fetchRoomThreads` are therefore unused.

Verdict: **parity** for thread list, unreads and the activity centre.

## D. Rooms, spaces, moderation

| Feature | Element | Prinny | Verdict |
|---|---|---|---|
| Knock / ask-to-join management | `RoomKnocksBar.tsx` | `app/features/room/RoomKnocksBar.tsx` | parity |
| Room upgrade | `RoomUpgradeDialog` | `common-settings/general/RoomUpgrade.tsx`, `RoomTombstone`, `/upgraderoom` | parity |
| Restricted join rules | `ManageRestrictedJoinRuleDialog.tsx` (pick any spaces) | `RoomJoinRules.tsx:89` builds `allow` from the room's own space parents only | partial |
| Mjolnir / policy lists | `MjolnirUserSettingsTab.tsx`, `mjolnir/` (labs `feature_mjolnir`) | `features/settings/account/PolicyLists.tsx`, `hooks/usePolicyLists.ts`, `utils/policyLists.ts`, `components/policy-hidden/`, setting `policyLists` (off), Element's storage | parity since 20.12.2026 (row 10); ours also sorts invites, skips notifications and hides in threads and the Inbox |
| Server ACL editing | `/acl` + room settings | `/acl` | parity-ish |
| Message retention policy | labs `feature_retention` | — | missing |
| Invite rules / block invites (MSC4155) | `InviteRulesAccountSettings.tsx`; 1.12.30 handles `M_INVITE_BLOCKED` | `app/utils/inviteBlocking.ts`, `PrivacySettings.tsx`; no `M_INVITE_BLOCKED` handling | parity (minor error-text gap) |
| Media preview controls (MSC4278) | `MediaPreviewAccountSettings.tsx` | `PrivacySettings.tsx`, `app/utils/mediaPreview.ts`, `app/hooks/useMediaPreview.ts` | parity |
| Widgets & integration manager | `WidgetStore`, `ExtensionsCard`, `SetIntegrationManager` | `app/features/room/widgets/` (add/open/remove, per-capability consent, same-origin refused), `app/plugins/widget/` | parity for room widgets; no integration manager |
| Video rooms | labs `feature_video_rooms` | — | missing |
| Space hierarchy / add existing / subspaces | yes | `features/lobby`, `features/add-existing`, space settings | parity |
| Room directory | yes | yes + public server directory | **ours is ahead** |
| Room-list sections | 1.12.26–28: user sections, Invites and People sections, persisted filters | custom sections in Element's format (`features/room-sections/`, `utils/roomSections.ts`, setting `roomListSections`, off), space folders (`app/hooks/useSidebarItems.ts`), pin-to-top, drag-ordering, archived DMs | parity for custom sections since 20.12.2026 (row 9); Invites/People are our Inbox and Chats list |
| Breadcrumbs (recent rooms) | yes | — | minor |

## E. Calls and capture

We embed Element Call (built from source with our patch queue, `cinny/element-call/`) as a widget
with our own driver (`app/plugins/call/`). DM calls also go through EC (`DmCallSplit.tsx`). Element
additionally has:

- **Legacy 1:1 calls** (`LegacyCallHandler.tsx`, `DialPad.tsx`, hold, `PipContainer.tsx`). Not worth
  porting; EC covers DMs.
- **OS-level PiP** (`stores/DocumentPipStore.ts`, 1.12.34). Missing; WebView support unverified.
- **Media device settings** (`VoiceUserSettingsTab.tsx`). Ours is `app/features/settings/general/AudioSettings.tsx`:
  input device + echo cancellation / noise suppression / auto gain, used by voice messages and calls.
  **Parity since 19.12.2026** (cinny `63a4de4`): output device and camera added, and all of it now reaches Element Call through its
  same-origin settings keys (summary row 7). `webRtcAllowPeerToPeer` / `fallbackICEServerAllowed` are legacy-call-only in Element
  1.12.36 (`VoiceUserSettingsTab.tsx`, under `enableLegacyCallsVoip`), so they have no counterpart for Element Call.

**Capture-permission plumbing status (verified in code, not at runtime):**

- Android: `MainActivity.kt` `onPermissionRequest` and `onGeolocationPermissionsShowPrompt` gated by
  `ALLOWED_CAPTURE_ORIGINS` (`MainActivity.kt:104`). Mic/camera and (since `953161e`)
  `ACCESS_COARSE/FINE_LOCATION` in the manifest; wry's chrome client asks for them at runtime.
- Linux: `connect_permission_request` handler (`src-tauri/src/lib.rs:1795`). Grants
  `UserMediaPermissionRequest` only inside a 15 s one-shot armed by our UI or while a call session is
  live. Geolocation is granted only inside its own 15 s one-shot (`arm_location_intent`,
  `src-tauri/src/location.rs`, since `953161e`); a call session does not cover it. Needs GeoClue at
  runtime, else `POSITION_UNAVAILABLE`. Denies everything else. Spell checking enabled from system languages
  (`lib.rs:1790`). Shipped in `f96ddb0`.
- macOS: `src-tauri/Info.plist` has `NSMicrophoneUsageDescription`, `NSCameraUsageDescription` and
  (since `953161e`) `NSLocationUsageDescription`/`NSLocationWhenInUseUsageDescription`. WKWebView
  denied geolocation regardless of Info.plist: WebKit's `WebPageProxy::requestGeolocationPermissionForFrame`
  denies unless the UI delegate implements a geolocation method (public one is macOS 27+), and wry's
  delegate had none. `location.rs` adds the private one at runtime and re-sets the delegate.
- Windows: WebView2 defaults; nothing custom. No Tauri permission handler is set, so WebView2 shows
  its own geolocation prompt. Not runtime-verified: the test host has Windows location services off.
- Screen-share picker: Element desktop needs `displayMediaCallback.ts` because Electron has none.
  On Linux the call session gate admits `getDisplayMedia`; the picker is WebKitGTK/portal's own.
  Not runtime-verified on any platform.

## F. Search and data

| Feature | Element | Prinny | Verdict |
|---|---|---|---|
| Server-side search | yes | yes + search operators | parity |
| Encrypted-room search | Seshat on desktop (tokenizer modes since 1.12.30); **web has none** | client-side streaming search (`features/message-search/`); desktop: persistent encrypted index (`src-tauri/src/event_index/`, `utils/eventIndex/`), merged into the Search pages | **ours is ahead on web/mobile**, parity on desktop (row 11) |
| Export chat | `utils/exportUtils/` | `app/features/room/export/` — HTML / JSON / text, attachments, date range | parity |
| File panel | `FilePanel.tsx` | `app/features/room/files/RoomFilesPrompt.tsx`; plus media gallery and feed | **ours is ahead** |
| Document viewer (PDF, Markdown) | 1.12.31–36: PDF and `.md` in the right panel, out of labs in 1.12.36 | PDF viewer `components/Pdf-viewer`, text viewer `components/text-viewer` (no Markdown render) | parity-ish |
| Notification panel | yes | `pages/client/inbox/Notifications.tsx` | parity |

## G. Account, security, sessions

| Feature | Element | Prinny | Verdict |
|---|---|---|---|
| Change password (logged in) | `ChangePassword.tsx` | `app/features/settings/account/ChangePassword.tsx` | parity |
| Deactivate account | `DeactivateAccountDialog.tsx` | `app/features/settings/account/DeactivateAccount.tsx` | parity |
| 3PID add/remove | `AddRemoveThreepids.tsx` | `ContactInfo.tsx`: add/remove email; phones listed and removable, cannot be added | partial (no phone add) |
| Identity server | `SetIdServer.tsx`, `settings/discovery/` | `account/IdentityServer.tsx`, ships empty | parity |
| Cross-signing, key backup, recovery key | `settings/encryption/*` | `BackupRestore.tsx`, `SecretStorage.tsx`, `TurnOffRecovery.tsx`, `LocalBackup.tsx`, `AskBeforeBackupRestore.tsx`, identity-key export/import | parity |
| Device verification | yes | `DeviceVerification.tsx`, `ManualVerification.tsx`, verify-after-sign-in gate | parity |
| Session manager | `SessionManagerTab.tsx` | `settings/devices/`: rename (`DeviceTile.tsx:113`), bulk sign-out (`OtherDevices.tsx:79`), last-seen IP | parity |
| QR login (MSC4108) | labs `feature_login_with_qr` | `utils/qrLogin.ts`, `components/qr-login/`, Link New Device in `settings/devices/LinkNewDevice.tsx`, Sign in with QR code in `pages/auth/login/QrSignIn.tsx`; OAuth-native sessions in `client/oauthTokens.ts` | parity (ours is not labs; the approval page is checked) |
| Device dehydration | rust-crypto | — (only skipped when counting devices) | missing (advanced) |
| Exclude insecure devices (MSC4153) | labs `feature_exclude_insecure_devices` | `settings/devices/OnlyVerifiedDevices.tsx`, setting `onlySignedDevices`, default off | parity (ours is not labs) |
| User status (MSC4426) | `feature_user_status`, default on since 1.12.30 | `app/utils/profileStatus.ts`, `/status`, call status | parity |
| Ignored users | yes | `account/IgnoredUserList.tsx` | parity |
| OIDC / SSO / token login | yes | yes | parity |
| Registration incl. captcha & fallback | yes | yes + hCaptcha, live username/token checks | **ours is ahead** |

## H. Desktop shell (Electron vs Tauri)

| Feature | Element desktop | Prinny (Tauri) | Verdict |
|---|---|---|---|
| Tray, window state, single instance, badge/overlay | yes | yes | parity (ours has Windows `SetOverlayIcon`) |
| Auto-updater | yes | yes (`release.json`) | parity |
| Spell check with language picker | `spellcheck.ts`, `SpellCheckSettings.tsx` | Harper for English on every platform (`cinny/src/app/spellcheck/`), with a dialect picker and dictionary; other languages use the system checker: Linux on, system languages (`lib.rs:1790`), WebView2/WKWebView defaults | parity (no picker for the system checker's languages) |
| Auto-launch at login | `Electron.autoLaunch` | `tauri_plugin_autostart` (`lib.rs:1643`), toggle in `General.tsx:1399`, starts minimized | parity |
| Warn before exit | `Electron.warnBeforeExit` | — (we minimise to tray) | n/a |
| Menu bar | yes | none: `src-tauri/src/menu.rs` is not compiled (`// mod menu;`, `lib.rs:6`) | minor |
| Hardware acceleration toggle | `Electron.enableHardwareAcceleration` | — | missing |
| Content protection | `Electron.enableContentProtection` | `set_content_protected` (`lib.rs:1371`), toggle `PrivacySettings.tsx:110`, default off | parity (Linux compositors ignore it) |
| Deep links (`matrix:` URIs) | `protocol.ts` | `tauri_plugin_deep_link`, `components/MatrixLinkHandler.tsx`, `app/plugins/matrix-uri.ts` | parity |
| Screen-share source picker | `displayMediaCallback.ts` | WebView/OS picker (see §E) | unverified |
| Local encrypted search index | Seshat | `src-tauri/src/event_index/` (SQLCipher + FTS5, key in the OS keyring) | parity (row 11, §F) |
| Save / copy image | `save-image.ts`, `vectormenu.ts` | in-app: Copy Image in message menu, right-click in viewer to save/copy/open | parity |

## I. Deliberately *not* worth porting

- **PostHog analytics / rageshake / bug-report dialogs** — telemetry pipeline to Element's servers.
- **Voice broadcast** — removed from Element. Don't resurrect it.
- **Jitsi widget / legacy 1:1 VoIP** — EC supersedes both.
- **Sliding sync / simplified sliding sync labs** — depends on homeserver support (MSC4186).
- **Module API** (`packages/module-api`, X.509 identity verification, banner module, document-preview
  module API added 1.12.26–36) — enterprise extension points.
- **Element's new timeline (MVVM refactor, labs `feature_new_timeline`)** — internal restructuring,
  no user feature.
- **Pinned-message banner** — we had it and removed it (`97a0ab3`); pins live in the header menu.
- **Release announcements / onboarding checklists** — product surface for a mass-market app.

## J. Where Prinny is already ahead (don't regress these)

Public server directory + homeserver autocomplete; hCaptcha/registration fallback and live
username/token checks; client-side encrypted search with search operators; configurable keybinds
with a `Ctrl+/` panel; jump-to-date (labs in Element); embeds (vxtwitter, Reddit, Bluesky, rule34,
Hacker News, Twitch, Piped, Bandcamp, soundcloak); Telegram sticker import and pack zip download;
emoji kitchen mashups, skin tones, favourite emoji; GIF picker (Klipy/Tenor/Giphy); read-receipt
style toggle with read times; notification content modes; UnifiedPush + foreground service and
share-sheet target on Android; per-message dismissable previews; media gallery and swipeable feed
for a conversation; private bookmarks; archived DMs; private notes on profiles; pronouns, banner and
bio; rich presence (incl. Extera/Zam) with Online/Away/Invisible picker and idle away; bot buttons,
reply keyboards and command menus; Discord-compatible webhooks; custom CSS with external editor,
22 extra dark themes and the Liquid design; sound packs; grouped membership events; export with a
date range; sender's local time on timestamps; JPEG XL images.

---

## Voice messages — shipped

The August appendix (implementation plan) is fully covered by `b3946e0` and `f96ddb0` (24.08.2026):

- Recorder: `app/plugins/voice-recorder/VoiceRecorder.ts` — opus-recorder 8.0.5 WASM encoder (not
  `MediaRecorder`), ogg/opus, 44 waveform buckets, 900 s cap.
- Composer: `app/features/room/voice/VoiceRecordBar.tsx`, `useVoiceRecorder.ts`,
  `MicPermissionDialog.tsx` (in-app prompt before the system one); wired into `RoomInput.tsx` and the
  existing upload/encryption path.
- Content: `app/features/room/msgContent.ts:180 getVoiceMsgContent` (MSC1767 + MSC3245 keys);
  `getAudioMsgContent` now sends `info.duration`.
- Rendering: `components/message/content/VoiceContent.tsx`, `components/media/Waveform.tsx`,
  detection in `app/utils/voice-message.ts`.
- Settings: `app/features/settings/general/AudioSettings.tsx` (input device, AGC/echo/noise).
- Platform: Linux permission handler and macOS `Info.plist` usage strings (`f96ddb0`); Android
  unchanged.

Not checked here: the plan's runtime definition of done (Element rendering our waveform, Android
backgrounding mid-recording). Those need a device.
