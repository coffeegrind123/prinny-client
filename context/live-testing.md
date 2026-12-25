# Live testing against a real homeserver

Run the actual web client, logged in to a throwaway Matrix server, in Chrome,
and drive it with real keystrokes and clicks. Use this before a fix, not after
it. Reasoning about slate, React and the browser here has repeatedly produced
confident explanations that were wrong.

The "text types in backwards" bug had five fixes, each with a detailed and
plausible mechanism, and it survived all of them. With this setup the real
cause turned up in one session: picking an emoji from the board with the
keyboard left the caret at the start of the message. The same session found
that bare-letter message shortcuts ate the first letter typed. Neither was on
anyone's list of suspects.

```
 scripts/live-test/homeserver.sh ──► Conduit in Docker (127.0.0.1:8228)
                                         ▲
 scripts/live-test/serve.sh ──► vite preview of a production build (127.0.0.1:5199)
                                         ▲  the page talks to the homeserver
 Chrome (browser MCP) ◄── scripts/live-test/cdp.mjs  (trusted input, state readout)
```

## Quick start

From `prinny-desktop/`:

```bash
export PRINNY_LIVE_DIR=/tmp/prinny-live-test     # use your scratchpad in a Claude session

scripts/live-test/homeserver.sh up               # Conduit in Docker, waits until it answers
scripts/live-test/homeserver.sh seed             # alice + bob, room "Live Test", one message
scripts/live-test/serve.sh build                 # 4–15 min; see "Gotchas"
scripts/live-test/serve.sh start                 # http://127.0.0.1:5199/
```

Start the browser with the browser MCP: `start_browser` with `low_memory: true`
and `window_size: "1400x900"`. Then use `navigate` to open
`http://127.0.0.1:5199/`, and log in with:

```bash
node scripts/live-test/cdp.mjs login "$PRINNY_LIVE_DIR/alice.json"
```

Use the MCP's `screenshot` to look at the page. Use `cdp.mjs` for all input.

Teardown:

```bash
scripts/live-test/serve.sh stop
scripts/live-test/homeserver.sh down             # deletes the container and all its data
```

(also `stop_browser`)

## The one rule: input must be trusted

The browser MCP's input tools are not a keyboard:

| tool | what it really does | consequence |
|---|---|---|
| `press_key` | dispatches an untrusted synthetic `KeyboardEvent` | `isTrusted: false`, and the browser inserts nothing |
| `type_text`, `human_type` | inserts text via CDP with **no keydown at all** | skips the keydown path, which is where every composer bug has lived |

A test driven by these tools never exercises that path, so it can pass while
the bug is still there.

`cdp.mjs` sends `Input.dispatchKeyEvent` and `Input.dispatchMouseEvent`, the
same events a real keyboard and mouse produce:

```bash
node scripts/live-test/cdp.mjs click '[data-slate-editor]'
node scripts/live-test/cdp.mjs type 'hello world'          # one keyDown/keyUp per character
node scripts/live-test/cdp.mjs key Enter
node scripts/live-test/cdp.mjs hover '[data-message-id]'
node scripts/live-test/cdp.mjs composer                    # the diagnostic, see below
node scripts/live-test/cdp.mjs eval 'document.title'
```

The Chrome debugging port is read from the running Chrome's command line. Set
`CDP_PORT` if more than one Chrome is running.

### `composer` — read both carets, not just the text

```json
{
  "text": "hi 😄abcdef",
  "focus": "composer",
  "domCaret": "text:\"﻿\"@1",
  "model": { "selection": { "anchor": { "path": [0, 2], "offset": 0 }, … },
             "doc": [["hi ", "<emoticon>", ""]] }
}
```

The browser's caret (`domCaret`) and Slate's selection (`model`) can disagree,
and which one is wrong is the diagnosis. The model is read from the `editor`
prop on the `Editable`'s React fiber, so it needs no debug hooks in the app.
Run `composer` between steps, not only at the end. The emoji bug showed up as
`domCaret …@0` immediately after the board closed, before a single character had
been typed.

## Seeding the room

Seed events with the client-server API. It's faster and more exact than doing
it through the UI. The tokens are in `$PRINNY_LIVE_DIR/{alice,bob}.json`:

```bash
HS=$(jq -r .hs_base_url "$PRINNY_LIVE_DIR/alice.json")
A=$(jq -r .access_token "$PRINNY_LIVE_DIR/alice.json")
R=$(cat "$PRINNY_LIVE_DIR/room.txt")

# a message — the transaction id MUST be unique (see Gotchas)
curl -s -X PUT "$HS/_matrix/client/v3/rooms/$R/send/m.room.message/t$(date +%s%N)" \
  -H "Authorization: Bearer $A" -H 'Content-Type: application/json' \
  -d '{"msgtype":"m.text","body":"hi"}'

# an attachment: upload, then send m.audio / m.file / m.image pointing at it
MXC=$(curl -s -X POST "$HS/_matrix/media/v3/upload?filename=beat.wav" \
  -H "Authorization: Bearer $A" -H 'Content-Type: audio/wav' --data-binary @beat.wav | jq -r .content_uri)
```

Register more users with `homeserver.sh` as a model (`m.login.dummy`
registration), then invite, join and leave them to produce membership churn.
Conduit serves **authenticated media**, so attachments take the same blob path
as on any modern homeserver. That path is where the unnamed-download bug lived.

After seeding, reload the page (`cdp.mjs reload`) so the client picks up the
events straight away.

## Registration (Synapse + mailpit)

Conduit has no registration tokens and no email, so sign-up runs against
Synapse, with mailpit catching the mail. `scripts/live-test/synapse.sh` owns
all three containers:

```bash
scripts/live-test/synapse.sh up              # mailpit, Synapse, Caddy TLS proxy on :8240
scripts/live-test/synapse.sh token goodtoken # 5-use registration token
```

The client only talks https to a homeserver (`autoDiscovery` in `cs-api.ts`),
so Caddy fronts Synapse with its own internal CA. Chrome rejects that
certificate until you accept it once per `up` from scratch (a new volume means
a new CA, and the old exception no longer applies): `navigate` to
`https://host.docker.internal:8240/_matrix/client/versions`, then
`CDP_PAGE=8240 node scripts/live-test/cdp.mjs type thisisunsafe`. After that,
open `http://127.0.0.1:5199/#/register/host.docker.internal:8240`.

The flow is token + email. mailpit accepts only `@example.com` recipients;
any other address is refused at SMTP, which Synapse answers with a bare
500 `M_UNKNOWN`: the path the client words as a likely typo. `synapse.sh link`
opens the verification link in the newest mail (`synapse.sh mails` lists
them), which is what the email stage's poll is waiting for.

Check results server-side, not on screen: count `POST .../register` lines in
`docker logs prinny-reg-synapse` before and after a click, and read the new
user with the admin API (`/_synapse/admin/v2/users/@name:localhost`; the
admin's password is in the script).

`synapse.sh down` removes the containers, the volume and the network.

## Calls (Synapse + LiveKit)

Conduit has no MatrixRTC, so calls run against `scripts/live-test/call.sh`:
Synapse 1.167+ with `matrix_rtc` transports, a LiveKit SFU, and
lk-jwt-service as an application service (Synapse forwards
`/rtc/livekit/*` to it). That is the current deployment shape, so a call
exercises our whole path: `CallWidgetDriver.getRtcTransports` (the
`/rtc/transports` endpoint) and `getRtcLivekitToken` (MSC4533).

```bash
scripts/live-test/call.sh up       # alice + bob, room "Call Test"; sessions in $PRINNY_LIVE_DIR/call-*.json
scripts/live-test/call.sh status   # call member state events + LiveKit joins
scripts/live-test/call.sh down     # also detaches this container from the call network
```

Media goes over UDP straight to LiveKit at a fixed address on the
`prinny-call` Docker network; `up` attaches the dev container to it (and
`down` detaches it). Signalling is `ws://host.docker.internal:7880`, plain
ws, which a page on `http://127.0.0.1` may use.

A call needs two sessions and a camera, which the browser MCP cannot give
(no launch flags). Start your own Chrome on the Xvfb display:

```bash
google-chrome-stable --no-sandbox --remote-debugging-port=9411 \
  --user-data-dir=$PRINNY_LIVE_DIR/chrome --use-fake-device-for-media-stream \
  --use-fake-ui-for-media-stream --ignore-certificate-errors \
  --no-first-run --window-size=1400,900 http://127.0.0.1:5199/ &
curl -s -X PUT "127.0.0.1:9411/json/new?http://localhost:5199/"   # second origin = second session
export CDP_PORT=9411
CDP_PAGE=127.0.0.1:5199 node scripts/live-test/cdp.mjs login $PRINNY_LIVE_DIR/call-alice.json
CDP_PAGE=localhost:5199 node scripts/live-test/cdp.mjs login $PRINNY_LIVE_DIR/call-bob.json
CDP_PAGE=127.0.0.1:5199 node scripts/live-test/cdp.mjs shot /path/a.png   # look with Read
```

`127.0.0.1` and `localhost` are different origins, so the two tabs keep
separate sessions; both count as secure contexts for `getUserMedia`.
`--ignore-certificate-errors` replaces the `thisisunsafe` step. The fake
camera shows a green test pattern with a running clock, so a frozen remote
video is visible in a screenshot.

Check results on the server as well as on screen: `call.sh status` lists the
member events, and `docker logs prinny-call-livekit` shows `participant
active` with the selected ICE pair and `mediaTrack published` per track.

The seeded room lets members send call member events (power level 0), like a
room made with Create Room (`create-room/utils.ts`). A room made through the
API with a preset alone leaves them at 50, and the client then correctly says
"You don't have permission to join!".

For the Android app, start it with `PRINNY_CALL_EMULATOR=1 bash scripts/live-test/call.sh up`
(after a `down`: the mode is fixed when the stack is created). The app talks
plain http and ws to loopback only, so `adb reverse` ports 8251 and 7880; media
goes to `10.0.2.2`, the emulator's name for its host. `call-peer.sh`
brings the relay a Chrome in this container needs, because the SFU URL is then
`ws://localhost:7880`.

Join spinning forever with `chrome-error://` in the widget's frame means the
page is not allowed to frame itself: `frame-ancestors 'none'` or
`X-Frame-Options: DENY` on `/public/element-call/index.html`. That shipped from
August to December 2026 in the apps and the self-host nginx configs. `vite
preview` sends no such headers, so calls tested against it kept working.
`scripts/check-csp.mjs` now fails the build on it.

Only the front tab renders. A hidden tab runs no ResizeObserver callbacks
(not even the first one `observe()` promises), so the call embed looks stuck
after a resize there. Bring the tab forward before measuring layout:
`curl -s 127.0.0.1:9411/json/activate/<id>` (ids from `/json`).

## OAuth homeserver (Synapse + MAS)

What only an OAuth-delegated homeserver has: sign in with QR (MSC4108, 2024 version), the device
authorization grant, rotating refresh tokens. Synapse refuses `msc4108_enabled` unless
`matrix_authentication_service` is on, so neither Conduit nor `call.sh` can serve it.

```bash
scripts/live-test/oauth.sh up          # Postgres, MAS, Synapse, Caddy; alice + bob registered in MAS
scripts/live-test/oauth.sh login alice # compat password login (through MAS), session JSON on stdout
scripts/live-test/oauth.sh logs
scripts/live-test/oauth.sh down        # containers, network and volumes
```

Homeserver `https://host.docker.internal:8260`, MAS `https://host.docker.internal:8261`, both behind
Caddy's internal CA (start your Chrome with `--ignore-certificate-errors`, as for calls). The server
name is `host.docker.internal:8260`, not `localhost`: a signed-in device names its server in the QR
protocol, and the new device resolves that name through `/.well-known/matrix/client`, which Synapse
serves at the public host. With `localhost` the sign in stops with "QR code sign in not available".
Compat `/login`, `/logout` and `/refresh` are routed to MAS; a compat session is not OAuth-native
(no refresh token).

**The other device** is `scripts/live-test/qr-peer/` (`npm install` there once). `peer.mjs` runs
the same matrix-js-sdk and crypto WASM as the client (from `cinny/node_modules`) and reads the QR
code from a screenshot, so it decodes what Prinny actually renders. Two drivers run a whole flow:

```bash
export PRINNY_LIVE_DIR=... CDP_PORT=<your Chrome's debug port>
bash scripts/live-test/qr-peer/link.sh     # Link New Device, from Settings > Devices on 127.0.0.1:5199
bash scripts/live-test/qr-peer/signin.sh   # Sign in with QR code, on the login page at localhost:5199
```

Both need a MAS tab open in that Chrome. `link.sh` needs Prinny signed in on 127.0.0.1 with
cross-signing set up and MAS signed in as the same user. `signin.sh` registers a new user each run
(the peer's identity lives in memory, and replacing cross-signing keys needs MAS's approval).

Timing is the hard part. **Synapse gives an MSC4108 session 60 s from creation and never extends
it** (measured: the `Expires` header is creation + 60 s on POST, PUT and GET; `msc4108_session_ttl`
does not exist, only `msc4388_session_ttl` for the 2025 version), and the sdk cancels on that
timer. Scanning, the check code, the MAS approval and the secrets must all fit. The peer loads
the sdk and WASM before the code is shown (about 20 s off the 9p mount) and waits for the
screenshot file. A real run takes about 16 s.

**MAS 1.31 asks for the user code by hand.** `device_code_user_code_auto_fill_enabled` defaults
to false, so the device authorization answer has no `verification_uri_complete` and `/link`
ignores `?code=`. The approving user types the code the new device shows, then ticks "Yes, I
confirm" and presses Grant access on `/device/<id>`.

Check results on the server: `/keys/query` for the master key (equal to the one the peer received
or sent) and the device's signature by the self-signing key. To watch token refreshes, attach a
CDP session to each tab with `Network.enable`. The `oauth2/token` request body shows which refresh
token was spent; a refresh token spent twice is the multi-tab bug. MAS access tokens live 5 min.

## Android app on an emulator

The release APK, driven over DevTools and adb. Never build Android here: install
a release, and load an unreleased frontend into it (step 5).

```
 dev container                          Windows
 adb client ───────────────────────► adb server :5037 ──► emulator-5554
 cdp.mjs ─► relay :9334 ─► adb forward :9433 ──────────► the app's WebView
 homeserver in Docker (published port) ◄── adb reverse ── http://localhost:<port>
```

The emulator and the adb server run on the machine with the Android SDK, which
can be another one than the container (`host.docker.internal` below).

1. **Start the emulator**, on that machine. `-read-only -no-snapshot` keeps the
   AVD as it was. Run it detached; it takes about a minute to boot.

   ```powershell
   & "$env:LOCALAPPDATA\Android\Sdk\emulator\emulator.exe" -list-avds
   & "$env:LOCALAPPDATA\Android\Sdk\emulator\emulator.exe" -avd Pixel_6a_API_33 -port 5554 `
     -read-only -no-snapshot -no-audio -no-boot-anim -camera-back emulated -camera-front emulated
   ```

2. **Get adb in the container** (no install needed) and point the scripts at it.

   ```bash
   export PRINNY_LIVE_DIR=/tmp/prinny-live-test      # your scratchpad in a Claude session
   mkdir -p "$PRINNY_LIVE_DIR" && cd "$PRINNY_LIVE_DIR"
   curl -sfLO https://dl.google.com/android/repository/platform-tools-latest-linux.zip
   python3 -I -m zipfile -e platform-tools-latest-linux.zip . && chmod +x platform-tools/adb
   export ADB="$PWD/platform-tools/adb -H host.docker.internal"
   export CDP_HOST=host.docker.internal FORWARD_PORT=9433
   $ADB devices
   ```

   A real phone may be on the same adb server. Every command needs
   `-s emulator-5554`; the scripts add it and refuse any other kind of device.
   If `adb forward` says "Only one usage of each socket address", the port is
   taken on the adb server's machine: choose another `FORWARD_PORT`.

3. **Install the release.**

   ```bash
   gh release download vX.Y.Z -R coffeegrind123/prinny-client -p 'prinny-android-universal.apk*'
   sha256sum -c prinny-android-universal.apk.sha256
   $ADB -s emulator-5554 shell pm disable-user --user 0 com.android.vending   # see the share sheet notes
   $ADB -s emulator-5554 install -r prinny-android-universal.apk
   ```

4. **Run the scripts**, from `prinny-desktop/`.

   ```bash
   bash scripts/live-test/android-permissions.sh location
   PRINNY_CALL_EMULATOR=1 bash scripts/live-test/call.sh up
   bash scripts/live-test/android-permissions.sh calls
   bash scripts/live-test/android-share.sh            # needs homeserver.sh up + seed
   ```

5. **Try a frontend change before releasing it**: `bash scripts/live-test/serve.sh build`,
   then put `FRONTEND=$PRINNY_LIVE_DIR/dist` in front of `android-permissions.sh`.
   `android-frontend.mjs` answers the app's requests from that build. The native
   half stays the installed one, and so does everything in `tauri.conf.json`: the
   build is served without the CSP header, so a CSP problem only shows in a
   release. Repeat the run on the released APK.

6. **Clean up**: `bash scripts/live-test/call.sh down`, then `adb -s emulator-5554 emu kill` on the
   emulator's own machine. From the container it fails with "could not connect to
   TCP port 5554": that command does not go through the adb server.

Looking around by hand:

- `cdp.mjs shot` hangs on a WebView. Use
  `$ADB -s emulator-5554 exec-out screencap -p > shot.png`.
- For `cdp.mjs`, forward `localabstract:webview_devtools_remote_<pid of in.prinny.app>`
  and go through the relay in `android-permissions.sh`: WebView's DevTools only
  accepts a localhost Host header. Then `CDP_PORT=9334 CDP_PAGE=:44548`. The
  forward dies with the process.
- `pm revoke` kills the app; `pm grant` doesn't, so a grant can be made mid-test
  as if in the settings.
- "Permanently refused" without tapping twice:
  `pm set-permission-flags in.prinny.app <permission> user-set user-fixed`.
- System dialogs are not in the page. `uiautomator dump` lists their buttons.
- Whether media arrived is LiveKit's to say: `docker logs prinny-call-livekit`,
  `mediaTrack published` with its `source`.

## Android share sheet

`android-share.sh` shares into the installed release APK on an emulator. It
checks that the app stays open and the share arrives, including when Android
replaces the activity (`CLEAR_TASK`, a share right after a swipe-away), and that
30, 60 and 95 MB files reach the composer.

```bash
scripts/live-test/homeserver.sh up && scripts/live-test/homeserver.sh seed
bash scripts/live-test/android-share.sh                        # or: activity | files
```

- On a Play Store image, disable `com.android.vending` first. It updates WebView
  a few minutes after boot, which kills the app mid-run and looks like the bug.
- If the adb server is on another machine, the homeserver has to be on that
  machine's loopback.
- An app that closes this way leaves no crash log. The record is
  `adb shell dumpsys activity exit-info in.prinny.app`: `EXIT_SELF`, `status=0`.

## Calls on Android

`android-calls.sh` checks what the system does with a call and with the service
that keeps the connection. Same setup as `android-permissions.sh calls`.

- **A silenced microphone is not an error.** From Android 11 on, an app in the
  background records silence unless its foreground service has the `microphone`
  type. The track stays live and LiveKit still counts it. `dumpsys audio` knows:
  the capture's line says `silenced:true`.
- **`dataSync` services get 6 hours in the background** (Android 15, for apps
  targeting it), counted anew each time the app is opened. Then Android crashes
  the app with `ForegroundServiceDidNotStopInTimeException`, and restarts only the
  service, without a page. We use `specialUse` for that reason. To see a limit run
  out in half a minute:
  `device_config put activity_manager data_sync_fgs_timeout_duration 30000`, and
  `device_config delete activity_manager data_sync_fgs_timeout_duration` after.
- **Exact alarms need a permission from Android 12 on** and throw without it.
  `dumpsys alarm` lists what is really set.
- **A real phone** needs its serial in both `ANDROID_SERIAL` and
  `ANDROID_PHONE_OK`: the checks take permissions away and stop the app. Give a
  second device its own `FORWARD_PORT`, `RELAY_PORT` and `PRINNY_ACCOUNT` (`bob`).

- **Incoming calls**: only a direct chat rings, so `call.sh up` makes two for
  alice and bob, one encrypted (`PEER_ROOM=call-dm-encrypted call-peer.sh ring`).
  - An encrypted ring that never shows may be the setup's fault: a session used in
    a second browser or app gets no keys ("never sent this device the key"). `call.sh down` and `up`.
  - When and why a notification went: `logcat -b events`, `notification_canceled`.
    The number after its key is the reason: 8 the app, 19 its timeout.
  - A push for a call names its type and lifetime in a plain room. In an
    encrypted one it is only `m.room.encrypted`, with a readable `m.reference`
    relation, which poll answers have too. Nothing is pushed when the caller gives up.
- **Start the app with the launcher's intent** (`MAIN` + `LAUNCHER`), as
  `android-lib.sh` does. Other starts change what Back does.
- **`adb root` breaks the media scan** `android-share.sh files` needs: `adb unroot` first.
- **A command that fails only in a release** may be missing `@InvokeArg` on its
  arguments class: R8 then removes the constructor. The error reaches only the
  page, so call it there: `window.__TAURI_INTERNALS__.invoke(…)`.
- **What differs by version**: 13 silences a background microphone after 7 s. 14
  has emulator images that allow `adb root`. 17 closes a permission dialog only
  with Back, and starts no permission screen once blocked. A current WebView (156)
  keeps the page at full height under the keyboard and pans it.
- **"Don't keep activities"** needs a root image: `settings put global
  always_finish_activities 1`, then `stop; start`. It is read only at boot.

**A phone in the call**: start the stack with `PRINNY_CALL_LAN_IP=<LAN address of
the Docker host> call.sh up`. The phone, an emulator and `call-peer.sh` can then
share one call. TCP 7881 and UDP 50100-50120 are open to that network until `down`.

**Push and calls while Prinny is closed**: `android-push.sh`, with the stack
started as `PRINNY_CALL_PUSH=1 PRINNY_CALL_EMULATOR=1 call.sh up`. That adds ntfy
on `http://localhost:2586`. The device needs the *debug* APK of the ntfy app
(its GitHub releases have one): only there can adb set the server. Prinny
registers https endpoints only, so the script sets the pusher itself.

- `adb root` and an adb restart drop every `adb reverse`. A push that then never
  arrives looks like a closed app that does not ring; send an ordinary message
  first as the control.
- Without a page the app asks the server with a copy of the session
  (`PushSession.kt`). Only QR sign-ins have tokens that expire. To test those, put
  a proxy with single-use refresh tokens in front of Synapse and write
  `refreshToken` and `oauthClientId` into the page's stored session. The SDK does
  not refresh at all, and says so only in its log, unless `/auth_metadata` has
  both `query` and `fragment` in `response_modes_supported`.

**The other end**: `call-peer.sh join bob` puts the web client, in a Chrome in the
container, into the same call. `call-peer.sh levels bob` prints how loud each of
the others is; 0 is what a silenced microphone sends. It needs `serve.sh start`.

## Android permission prompts

`android-permissions.sh location` refuses the location twice and then asks a third time.
It checks that each refusal reaches the page and that Android's permission
screen opens once per request. A refused location used to reopen it several
times a second, because the WebView repeats a pending location request every
time the screen closes. No login or homeserver needed.

`android-permissions.sh calls` refuses the microphone and the camera in a call,
then allows them in the settings. It needs the call stack in emulator mode (see
"Calls") and checks on LiveKit's side that the track arrived. Element Call tells
its host nothing about a refused device, so `captureFailures.ts` wraps the
widget's `getUserMedia`. A video call asks for both at once, and WebView refuses
both if the user allowed only one.

- After two refusals Android refuses by itself and shows nothing. To start over:
  `pm revoke in.prinny.app <permission>` and `pm clear-permission-flags
  in.prinny.app <permission> user-set user-fixed`.
- Android rejects a permission request made while another one's dialog is open.
  A script that clicks in the page under a dialog sees that as a refusal.
- WebView has no `navigator.permissions`.

## Recipes that found real bugs

**Emoji picked by keyboard lands at the start** (fixed in `focusEditorDOM`,
`cinny/src/app/components/editor/utils.ts`):

```bash
C="node scripts/live-test/cdp.mjs"
# the emoji button has no stable selector; tag it (the last aria-pressed button
# in the composer's button row)
$C eval "(() => { let n = document.querySelector('[data-slate-editor]');
  while (n && n.querySelectorAll('button[aria-pressed]').length < 2) n = n.parentElement;
  const b = [...n.querySelectorAll('button[aria-pressed]')];
  b[b.length - 1].setAttribute('data-t', 'emoji'); return b.length; })()"
$C click '[data-slate-editor]'; $C type 'hi '
$C click '[data-t=emoji]'; sleep 0.7
$C type smile; sleep 0.3           # let the board's search catch up, or Enter picks nothing
$C key Enter; sleep 0.5
$C composer                        # was: domCaret "hi "@0 — caret at the start
$C type abcdef; $C composer        # was: "abcdefhi 😄"
```

**Emoji picked from the `:` autocomplete after arrowing types backwards**
(fixed in `7e6e048`, `focusEditorDOM` / `safeFocusEditor` in
`cinny/src/app/components/editor/utils.ts`):

```bash
C="node scripts/live-test/cdp.mjs"
$C click '[data-slate-editor]'
$C type ':cry'; sleep 0.6           # list: cry, crystal_ball, crying_cat_face, sob
$C key ArrowDown                    # one is enough; focus moves into the menu
$C key Enter; sleep 0.5             # Tab picks the same way
$C composer                         # was: model [0,2]@1, domCaret "SPAN@0"
$C type xyz; $C composer            # was: "zyx😢 "
```

Enter *without* arrowing was fine, because the composer never lost focus.
Sending is not needed: the caret is wrong from the moment of the pick. The
cause was slate's private `IS_FOCUSED` flag staying unset while the composer
held DOM focus. The menu's FocusTrap refocuses the composer from
`onPostDeactivate`, which runs inside React's commit, and React drops every
event during a commit, so `Editable`'s `onFocus` never ran. slate-react
writes its selection to the DOM only while `IS_FOCUSED` is set. Two probes
told this apart from a selection bug:

- **Is slate's view of focus wrong?** In the broken state, change the
  selection through the model (`editor.select(...)` on the fiber's `editor`
  prop, as `composer` finds it). The DOM caret did not follow. After
  `el.blur(); el.focus()` it did.
- **Did React see the focus?** Wrap the editable's `__reactProps$….onFocus`
  to log, then repeat the pick. It logged on a plain blur/focus (the control)
  but not on the pick.

Clean up between runs. A broken run leaves reversed text in the composer, and
the next `:cry` is typed in reversed (`yrc:`), so the menu never opens. Send
it, or `blur()`/`focus()` and send, before repeating.

**First letter swallowed by a bare-letter shortcut** (fixed in
`MessageKeybinds.tsx`). Click a room in the sidebar so the pointer is off the
timeline and focus is outside the composer. Then `type foobar`: before the fix
the result was `oobar`, and the same happened for `e`, `p` and `r`. Always
include a control word that starts with an unbound letter (`bazqux`), so that
"everything fails" and "bound letters fail" can be told apart.

**A shortcut that should act.** Run `hover` on the row, blur the composer
(`eval 'document.activeElement.blur()'`), press the key, then check the effect
server-side. For example, read `m.room.pinned_events` over the API instead of
trusting what's on screen.

**Register needs two clicks after an email typo** (fixed in `f038f4c`). With a
typo'd provider in the email field (`dave@gmial.com`) and Register in view,
click Register straight from the field. The "Did you mean" line appeared on
blur, which happens at mousedown, and pushed the button 36 px down before
mouseup: no `POST /register` in Synapse's log. The control is a second click,
which submits because nothing moves. Measure the button's `y` before and after.

## Scripts that check the app by themselves

`prinny-mono/design/checks/live/` runs a build in its own headless Chrome against
this homeserver, encrypted rooms included. Run `seed.mjs` once, then `accounts`,
`presence`, `card`, `keys`, `axe`, `reach` or `themes`; each says how on its first
line. `app.mjs` is what they share. Run at most four at once, and rerun a failure
alone before believing it: under load the app can miss a test's timeout.

## Gotchas

| symptom | cause | do this |
|---|---|---|
| `vite` dev server: "Error during dependency optimization: Not implemented" | Vite 8's rolldown optimiser vs `@esbuild-plugins/node-globals-polyfill` | test a production build (`serve.sh`); there is no dev mode |
| build takes 15 min instead of 4 | memory pressure (another build, many sessions) | wait on the process's exit status, not a log grep; see the ENOMEM recipe in the global CLAUDE.md |
| second room's message never arrives | Conduit deduplicates transaction ids **per device across all rooms** | unique txn id per send (`t$(date +%s%N)`) |
| a click "does nothing", reproducibly | the "Connecting to …" banner appeared or disappeared and shifted the layout | `cdp.mjs click <css>` measures at the moment of the click; never reuse coordinates across steps |
| hovering a row does nothing | `react-aria`'s `useHover` needs the pointer to *enter* the element | `cdp.mjs hover` moves twice; check `el.matches(':hover')` if in doubt |
| Enter in the emoji board picks nothing | the search results had not updated yet | `sleep 0.3` between typing the query and Enter |
| `hover '[data-message-id]'` hovers nothing | the first match is scrolled out of view | target the row you mean (`:last-of-type`, or tag it by content) |
| a "message" row that is really a state event | `[data-message-id]` is on state-event rows too | select by content (`innerText.includes(…)`) when the test needs a message |
| homeserver unreachable from the page | inside the dev container, `localhost:8228` is the container itself | `homeserver.sh` uses `host.docker.internal` when `/.dockerenv` exists; override with `PRINNY_HS_URL` |
| test build ends up in the desktop app | building into `cinny/dist` | `serve.sh` builds into `$PRINNY_LIVE_DIR/dist` on purpose |
| `pkill -f "vite preview"` kills your own shell | the pattern matches the shell's own command line | `serve.sh stop`, which kills the server's own process group |
| `serve.sh start`: "element-call/dist does not hold element-call-…" | `vite preview` loads `vite.config.js`, which checks the Element Call queue | `PRINNY_ELEMENT_CALL=npm scripts/live-test/serve.sh start`; preview only serves files |
| serving the CI build (`webapp-release`) shows "Failed to load client configuration file" | that branch ships `config.sample.json` only | copy its `dist/` into `$PRINNY_LIVE_DIR/dist`, then `cp config.sample.json config.json` there |
| `cdp.mjs`: "no tab whose URL contains :5199" | another session's Chrome answered first | find yours: `curl -s 127.0.0.1:<port>/json \| grep -c 5199` for each `--remote-debugging-port`, then `CDP_PORT=<port>` |
| `cdp.mjs type` drops `.` or `-`, or moves the caret (before `2a4d246`) | the char code was sent as the virtual key code: `.` = 46 = Delete, `-` = Insert, `( & % '` arrows, `$ #` Home/End | fixed; re-check with a textarea: type every printable ASCII char and compare the value |
| a click on something below the fold did nothing (before the scroll fix) | the point was outside the viewport | `cdp.mjs click` now scrolls an off-screen target to the centre first, and warns when something else covers its centre |
| a new build does not show up after `goto` | `goto` to the same page with another `#/…` route does not reload, and the service worker serves the old bundle | `cdp.mjs reload`; check the version in the page footer |
| two tabs of one origin disagree about a value just written to localStorage | each Chromium renderer holds its own copy; other tabs' writes arrive later | anything tabs must agree on under a lock belongs in IndexedDB (see `cinny/src/client/oauthTokens.ts`) |
| a peer that `close()`s the rendezvous right after sending loses its last message | the receiver polls every second and reads 404 after the DELETE | let the rendezvous expire, as Element's existing-device side does |
| a dialog cannot be found by `[role=dialog]` | folds' `Dialog` carries no role | find it by text (`innerText.includes(…)`), tag buttons with `data-t` |
| `emoji` / other toolbar buttons have no stable selector | icon-only buttons with no label | tag them first with `eval`, e.g. walk up from `[data-slate-editor]` to the container holding the `button[aria-pressed]`s and set `data-t` on the one you want |

## What this setup cannot do

- **Desktop shell (Tauri) behaviour.** The Rust side is out of the loop:
  single-instance, notifications, the native media proxy, and WebView2's or
  WebKitGTK's own handling of downloads. Use the real app for those, over
  `claude-host-bridge` on Windows.
- **Android WebView and IMEs.** Chrome desktop's input pipeline is not the
  Android input manager that slate special-cases.
- **Federation.** It is off; there is one server.
