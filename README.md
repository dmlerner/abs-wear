# ABS Wear

> **booksync fork.** This is a modified copy of abs_wear v1.2.0+22
> (https://github.com/RasmusKoit/abs_wear, GPL-3.0, see LICENSE), changed for
> Alex's booksync project (`devtools/booksync`, ticket BSYNC-oji1sx) on
> 2026-11-26. Changes:
>
> - **Own app id** `dev.koit.abs_wear.booksync`, label "ABS Wear bs", signed with the
>   local debug key. It installs next to the Play/GitHub build (signed with its
>   author's key), so neither replaces the other.
> - **Progress posts every minute while playing** (`postEveryTicks` 10 -> 1).
> - **Stale-clobber guard**: before every post the app reads
>   `GET /api/me/progress/:id`. If another device updated it after this watch's last
>   post, to a different position, and nobody pressed play or seeked on the
>   watch since, the watch moves there and posts that position instead of its own.
> - **Play adopts newer progress first** (BSYNC-0eb9sl): Play on a book that is
>   still open (the controller is reused, so the open-time resume check doesn't
>   run) first reads the server's progress (1.5 s timeout; skipped offline) and
>   moves to it if another device wrote it after this watch's last post or
>   play/seek. A second tap during the check is ignored (1.2.0+38; it used to cancel). A seek before the
>   audio is loaded (`preload: false`) now only sets the pending position and Play
>   loads the sources there (just_audio's idle `seek` dropped the start position,
>   so playback began at 0).
> - **Offline stops are delivered, unchanged positions aren't re-posted**
>   (BSYNC-e9ner3):
>   - With no default network (or Android blocking the app's) a sync fails at
>     once instead of hanging for the 8 s + 20 s timeouts.
>   - An event channel `booksync/network` (`BookSync.kt`) fires when the network
>     is usable again. A sync that failed (a stop while offline), an offline
>     session or unverified offline progress is then retried after 1, 3, 6, 15
>     and 30 s, ignoring the paused backoff (2, 4 … 30 min), which still applies
>     after that burst.
>   - A failed (owed) sync posts only once the server's progress could be read,
>     so the guard above can adopt a newer write from another device instead of
>     overwriting it with the late stop.
>   - After adopting, the watch doesn't post: the server already has that
>     position, and a post would only move `lastUpdate` on (which makes ABS ignore
>     another device's later-arriving offline progress). Unreported listening
>     time goes with the next real post. A close after adopting closes the
>     session without a position.
>   - A paused position within 0.5 s of the last synced one counts as unchanged,
>     so the minute tick doesn't re-post a seek target the player reports a few
>     ms off.
> - **Local position saved every 15 s** while playing (upstream: 60 s), so a kill
>   loses at most 15 s.
> - **Per-track local play**: a partly downloaded book plays the files it has and
>   streams only the missing ones straight from the server, if each missing file
>   can be streamed directly (mp3/flac/ogg/...). Otherwise the whole book streams,
>   as upstream does. Offline, a partial book still needs the full download (as upstream).
> - **Search finds authors too** (todo 9979, 1.2.0+41): after the title matches come
>   the other books by matching authors (up to 3), newest in the library first. Upstream
>   dropped the author matches in the server's reply.
> - **Free-space check** before a download: refused ("no space") unless the rest of
>   the book plus 1 GB fits.
> - **Streaming badge** on the player: an amber "Stream Wi-Fi / LTE / BT" (BT = the
>   phone's Bluetooth proxy) at the top while the current track streams, or (paused)
>   while the track at the current position would stream. Nothing for a downloaded
>   file. It follows track changes, seeks, downloads and (every 15 s while playing)
>   network changes; "Stream Offline" when the network is gone.
> - **Headphone battery** (todo vyae, 1.2.0+39): beside the streaming badge, a
>   headphones icon and the connected Bluetooth headphones' level ("72%", red at
>   20% or less); nothing without headphones, while casting, or when they don't
>   report a level. `Headset.kt` (event channel `booksync/headset`, only while
>   the player shows) reads the level the system Bluetooth stack last heard, via
>   the hidden `BluetoothDevice.getBatteryLevel` (greylisted, reflection works
>   on API 34 and 36; logcat `booksync.headset` says so at start) plus the
>   `BATTERY_LEVEL_CHANGED` broadcast and a 60 s re-read. Needs
>   BLUETOOTH_CONNECT, asked the first time the player shows with Bluetooth
>   audio connected. One number per device (what Wear's Bluetooth settings show).
> - **Metrics** for the booksync collector:
>   `/sdcard/Android/data/dev.koit.abs_wear.booksync/files/booksync-metrics.jsonl`
>   (readable with `adb shell cat`). It gets one JSON line per play, pause, sync,
>   failed sync, adopt and close. Each line has `ts, event, item, pos, track,
>   source (local|stream), via, offline, playing` and, per process run,
>   `localSec, streamSec, streamRxBytes, appRxBytes`. It rotates to `.1` at 1 MB.
>   Byte counts are the app uid's (TrafficStats), which include just_audio's
>   loopback header proxy: streamed audio is counted about twice. Upstream's
>   15 min / 16 MB forward buffer also fetches a missing track that starts within
>   15 min while a local one plays; that shows in `appRxBytes`, not `streamRxBytes`.
> - **Local AARs**: `android/app/libs/*.aar` are linked (for BSYNC-fm7s7v's tsnet).
> - **Tailnet bridge** (BSYNC-fm7s7v): the server URL is `http://127.0.0.1:13378`,
>   a Go forwarder in the app (`android/tsnet/`, AAR built by `../tools/build-tsbridge.sh`,
>   Kotlin side `Tailnet.kt`). Each connection goes straight to ABS when it answers
>   directly (192.168.0.10 on home Wi-Fi, or 100.64.0.10 through a system VPN that
>   was already up, e.g. the phone's Tailscale behind the Wear BT proxy). A direct
>   target counts only when it answers `GET /ping` (the BT proxy fakes TCP connects;
>   1.2.0+23, todo tfks), cached 20 s. On home Wi-Fi a missed probe is retried once
>   with 3 s / 5 s before the node starts (a dozing radio; 1.2.0+27, BSYNC-ohsz88). Else through an embedded userspace Tailscale node
>   (`booksync-watch`; Wear OS has no VPN service). The node starts only when a
>   connection needs it and stops after 2 min without tunnel traffic; nothing runs
>   while the app process is gone. Saved logins on the old URLs (`legacyServerUrls`)
>   move to the bridge on start, with their downloads and offline progress. The
>   login page shows "tailnet: up / off (home) / login needed". Events (listen, route,
>   up, running, down + reason, blocked/unblocked, netif, direct_retry) go to `.../files/tsbridge.jsonl` (0660, adb-readable) and logcat `GoLog`.
>   While Android blocks the app's network (background, Data Saver) the bridge fails fast and never starts the node.
>   Each metrics line carries `tsState, tsRoute, tsWakes, tsUpSec, tsBytesTailnet,
>   tsBytesDirect`. adb hooks: `am start -n dev.koit.abs_wear.booksync/dev.koit.abs_wear.MainActivity
>   --es booksync_tailnet auto|tailnet|direct|login|status` (logcat `booksync-tailnet`).
>   The app uid's byte counters now include the 127.0.0.1 hop too; use the `ts*` fields.
> - **Crown volume** (BSYNC-cqthcu): one system volume step (1/15 on the watch
>   speaker) per N crown events in one direction, default 6 (upstream: 5 % per
>   event); reversing or a 1.5 s pause starts the count over; a haptic tick
>   (`HapticFeedback.selectionClick`) per step, none at 0 or max. The first event
>   of a run only shows the level. Sensitivity on the Controls page ("Crown volume"
>   1/5..5/5 = 12/9/6/4/2 events per step), saved in SharedPreferences
>   `crownEventsPerStep`. The Controls page -/+ buttons also move one system step
>   (upstream: 10 % = 1.5 steps, rounded unevenly) and ignore taps in the first
>   0.7 s after the page appears (swiped in, or rebuilt leaving ambient). Steps go
>   through the `media_volume` channel (`MediaVolume.kt`: read, clamp, set in one
>   call, no system panel). Tests: `test/player/crown_volume_test.dart`.
>   **Crown mode** (1.2.0+33, todo wy32): the Controls page "Crown volume" button
>   cycles **Off** (default: the crown does nothing on the player; Alex kept
>   changing the volume by mistake), **On** (as above) and **Big turn** (the first
>   30 events of a run, about most of a turn, do nothing, then one step per N as
>   above; the level shows from event 16). SharedPreferences `crownVolumeMode`;
>   the speed row shows only when not Off. Crown scrub (long press) works in all modes.
> - **Remembered settings** (BSYNC-59agxm; table in booksync `docs/watch-eval.md`):
>   speed per book (`playbackSpeed.<itemId>`, new books get the last speed), the
>   last sleep timer length as the first tap's choice (`sleepTimerChoice`, never
>   armed by itself), and the app's **own media volume per output**
>   (`lib/player/app_volume.dart`, `appVolume.<output>`): saved on crown/Controls
>   steps and at pause, applied on play/resume (on-screen Play: before play()),
>   never above the saved value, untouched where nothing is saved, not restored
>   on pause. `MediaVolume.kt` replies name the output (`speaker` /
>   `bt:<name>:<address>`) and `set` caps at `atMost`. Tests:
>   `test/player/app_volume_test.dart`, `integration_test/media_volume_test.dart`
>   (headless `-no-audio` emulator only).
> - **Play on open** (1.2.0+31, todo 41zn; on by default, Controls › "Play on
>   open: on/off", SharedPreferences `booksync_play_on_open`): opening the app
>   opens the player of the last book and presses Play (the on-screen path:
>   app volume first, the pre-play check for newer server progress).
>   - **An open** (`ContinueTile.kt`): the activity is created (any intent), gets
>     a new intent (launcher, tile, media notification), or restarts after a
>     stop with the screen on (it was left: crown button, another app). Not a
>     restart after the screen went off (wrist down / up), not intents with
>     `booksync_tailnet`, and never while the watch is plugged in (that is when
>     agents have adb: test launches stay silent). Decided once the activity's
>     lifecycle step is over (a posted check, so a restart plus its new intent is
>     one open). Dart takes it with `continue_tile` `takeLaunch` (valid 15 s).
>   - **The last book** (`LibraryPage.lastBook`): the book playing on the watch;
>     else the server's Continue Listening first entry (newest progress from any
>     device; 3 s at most); else the book still loaded on the watch; else the
>     saved shelf. A tile tap plays the tile's book (opens it unplayed on the
>     charger: `plugged` in the `take` map). Nothing in progress: the
>     library shows.
>   - Signed in on the home page, an open goes to the library and then the
>     player (`LibraryPage.playLast`); otherwise the library page handles it.
>   - `PlayerPage.autoplay`: after the book loads, waits for the cast check
>     (1.5 s at most) and plays unless the book already plays here or on a
>     cast device. Tests: `test/player/play_on_open_test.dart`, the "Continue
>     listening tile" groups in `test/library/library_page_test.dart` and
>     `test/login/login_page_test.dart`, `test/app/continue_tile_test.dart`.
> - **Player controls** (1.2.0+24, todo 1pbf):
>   - **Seek bar** over the current chapter, with elapsed and `-remaining` (at the
>     playback speed) at its ends. Drag sideways and the player seeks when you lift;
>     a tap or a short wiggle (under 6 px) does nothing. Wear's system swipe-back is
>     turned off for touches that start on the bar (`noSwipeBack` →
>     `MainActivity.dispatchTouchEvent`), so a rightward drag can't close the player.
>   - **Buttons:** previous/next chapter around play. Skip back/forward show their
>     size (10 s / 30 s / 1 min / 5 min, default 30 s); long-press either skip button
>     for the next size.
>   - **Chapter list:** tap the chapter name, or Controls › Chapters. The list opens
>     on the current chapter; tap a chapter to jump to it.
>   - **Controls page:** a Skip −/+ row and a Chapters button (crown volume speed:
>     see Crown volume above).
>   - Code: `chapter_seek_bar.dart`, `chapters_page.dart`, `player_prefs.dart`.
>     Tests: `test/player/booksync_player_controls_test.dart`.
> - **Crown scrub** (1.2.0+26, BSYNC-92yigj; optional, the crown stays volume by
>   default): long-press the chapter seek bar and the crown moves the bar's target
>   (1/200 of the chapter per crown event, 1–15 s; a haptic tick per 5 events), the
>   times preview it, and the player seeks 0.8 s after the last turn. A ring round
>   the thumb shows the mode. 6 s without a turn, another long press, a tap on the
>   bar, a drag or paging to Controls gives the crown back to volume. Hook:
>   `crownScrub` in `crown_volume.dart`, set only while the mode is on. The long
>   press is not a semantics action (the 20 px bar would fail the 48 dp tap-target
>   check; screen readers use the slider's increase/decrease). Not saved: it is a
>   mode, not a setting. Tests: `test/player/crown_scrub_test.dart`.
> - **Cast and bigger buttons** (1.2.0+28, todo te5y):
>   - **Player layout** (`PlayerLayout` in `player_view.dart`, sizes in dp on the
>     192 dp screen, scaled with the screen): title and tappable chapter name (one
>     line each), seek bar, then skip back | play/pause (filled circle, up to 64,
>     57 at text x1) | skip forward (56, icon 35), and chapters (50, icon 28) and
>     Cast (52, icon 26) along the bottom edge. The main row gets the room the text
>     leaves (48 at least); every button's square stays inside the circle. The
>     "Streaming" line, or while casting the cast icon and the device's name
>     ("Casting to X" for screen readers), sits at the top edge, as wide as the
>     circle is there.
>   - **Controls page:** −/+ buttons 56x52 (icon 30), text buttons 52 high.
>   - **Cast** (booksync `docs/cast.md`): the Cast button opens a crown-scrollable
>     list of the desktop's `booksync-cast` devices (`http://127.0.0.1:13379`
>     through the forwarder, ABS bearer token); "Cast service unreachable" with
>     Retry; an empty list asks again up to 3 times. A tap pauses the watch (the
>     normal pause and post) and `POST /cast/start`s from there. While casting, the
>     player is a remote: play/pause, skips, chapter prev/next, seek-bar drags,
>     chapter-list jumps, speed and media buttons go to `POST /cast/control`; the
>     crown and the Controls volume row set the cast volume (±0.05 per step); the
>     position follows `GET /cast/status`, polled each second only while the player
>     shows, on screen and not ambient. The watch neither plays nor posts. "This
>     watch" (top of the list while casting) stops the cast; the player then moves
>     to the cast's last position, paused, without posting it (the service did).
>     A cast that ends by itself does the same, with a "Casting ended" toast.
>     Opening the player picks up a running cast of its book (one status request).
>   - While casting the watch's own player has gain 0 (a media button's play may
>     start it for a moment before it is paused; silent), the sleep timer runs on
>     the service (`sleep`), and a failed stop stays a remote once (a second
>     failed stop leaves cast mode).
>   - Code: `lib/player/darts/cast_client.dart`, `cast_session.dart`,
>     `lib/player/view/cast_page.dart`; hooks marked `booksync (te5y)` in
>     `audio_player.dart`, `player_view.dart`, `player_page.dart`,
>     `controls_view.dart`, `crown_volume.dart` (`RemoteVolume`) and
>     `headphone_prompt.dart`. Tests: `test/player/cast_test.dart`.
> - **A losing watch position is kept** (1.2.0+25, BSYNC-qazmzm, booksync
>   `docs/lost-listening-2026-11-26.md`). Last write wins stays, but when the
>   watch's own position loses to a newer server write (opening the book, the
>   reconnect check, the background push, or adopting another device's
>   position), and it is 30 s or more from the server's, it is saved as:
>   - an **ABS bookmark** on the book, "Watch offline MM-DD HH:MM" (when the
>     watch last saved it; adopting while online uses the same title). One tap
>     from any client's bookmark list. Queued in the app's
>     `pending_bookmarks.json` while offline and sent on the next sync or push.
>     Podcast episodes are journaled only (ABS bookmarks are per item).
>   - a line in `/sdcard/Android/data/dev.koit.abs_wear.booksync/files/superseded.jsonl`
>     (`ts, item, pos, listenedMs, serverPos, serverLastUpdate, localUpdatedAt,
>     reason (open/verify/adopt/push/recut), oldFiles, title, user`).
>   - The same position losing to the same server write is recorded once
>     (`superseded_seen.json`), whichever path sees it.
> - **Offline saves are journaled**: each 1-min offline save writes a `save`
>   line to `booksync-metrics.jsonl`, so `booksync.guard preflight` sees the
>   newest watch position even if the app was killed.
> - **Re-cut books**: the local progress file stores the download's track
>   durations (`trackDurations`). If the server's tracks differ (another count,
>   or any track over 0.5 s off: the book was re-cut, as the HPMOR trim did),
>   the watch never posts that position. It becomes a "Watch offline, old file
>   version" bookmark, and the download is marked stale (`stale.json` in its
>   folder): it no longer counts as downloaded, online opens stream, offline
>   play of the old files still works, and a reconnect while playing them stays
>   offline. Re-downloading clears the mark and removes the old track files.
>   Code: `lib/player/darts/superseded.dart`; tests `test/player/superseded_test.dart`.
> - **Browser remote (1.2.0+32)** (booksync `docs/remote-plan.md`). The watch is
>   a device of the desktop's remote hub (`booksync-cast`), so a browser page can
>   show it and send play, pause, seek, skip, speed and sleep. `RemoteLink`
>   (`lib/player/darts/remote_link.dart`) POSTs `/remote/poll` to
>   `http://127.0.0.1:13379` (the tailnet forwarder, the ABS Bearer token) with
>   the device (stable install id, "Pixel Watch", caps) and the state (book,
>   position, duration, playing, speed, sleep left, casting); the reply's
>   commands run as if tapped (play/pause toggle only when the state differs;
>   seek `jumpTo`; skip `seekRelative`; speed; sleep to the nearest of the fixed
>   15/30/45/60 min, 0 clears). Remote play and seeks take the normal play and
>   seek paths, so the guard counts them as the watch's own. A play older than
>   20 s, or any other command older than 90 s (the hub's clock), is dropped.
>   While casting it reports `casting: true` and ignores commands (the hub
>   drives the cast). Each command writes a `remote_cmd` line to the metrics
>   file (`result`: done, noop, expired, casting, unsupported, error).
>   - **Battery:** it polls only while a book is open and playing, or within
>     10 min of a pause, or the app is on screen and not ambient; otherwise no
>     request. Wi-Fi or the phone's BT proxy: one held request (`wait=50`),
>     re-sent at once (the held one aborted) when play, pause, a seek, the
>     speed, the sleep timer or casting changes. Cellular: no held request,
>     one `wait=0` poll after each 60 s sync tick (plus one at once when
>     it brought commands, to ack them), nothing pushed in between.
>     Offline: nothing. Failures back off 5, 15, 60 s, then one try per tick;
>     a 404 (older service) turns the link off until the app restarts.
>   - **Controls page: "Remote: on/off"** (default on, next to "Play on open").
>   - The ABS session `deviceInfo` now carries `deviceId` = the install id, so
>     the hub can match the watch's listening sessions to this device
>     (`absDeviceId`); before, ABS chose the id.
>   - Tests: `test/player/remote_link_test.dart` (mapping, expiry, backoff,
>     abort on change, cellular, casting).
> - **Chapter names readable (1.2.0+34, todo egg4).** Titles like `001 - Chapter 1 -
>   A Day of Very Low Probabilty` used to show as one small scrolling line, so only
>   the numbers were visible. `ChapterTitle.parse` (`lib/player/components/chapter_title.dart`)
>   drops a leading track number and splits off the label (`Chapter 1`, `Chapters 2 & 3`,
>   `Ch. 12`, `Part IV`). The player shows `label · book title` on the small top line
>   and the name below it, larger, wrapped on up to 3 lines (2 on small screens or
>   large text), shrunk up to 20% to fit before an ellipsis; nothing scrolls. The
>   always-on screen and the chapter list (name on 2 lines, `label · start · length`
>   under it) use the same split. Tests: `test/player/chapter_title_test.dart`, the
>   player screen test now uses HPMOR's longest title.
> - **Watch face when the screen dims (1.2.0+37, todo 7vf7).** Upstream kept the app on
>   top in ambient mode, showing its always-on player (title, chapter, minutes left), and a
>   wrist raise came back to the app. Now `MainActivity`'s `onEnterAmbient` calls
>   `moveTaskToBack(true)`: the watch face takes over, dimmed and after the wrist raise.
>   Playback, downloads and casting carry on in their services. Coming back to the app
>   (launcher, tile, media notification) counts as an open for Play on open
>   (`ContinueTile.leavingForWatchFace`), as after the crown button. The ambient player
>   code stays as the fallback if the move fails.
> - **One tap plays (1.2.0+38, todo 2tb1).** Play waited up to ~3.5 s with a plain Play
>   button (cast check 1.5 s, volume 0.5 s, server position check 1.5 s, longer on a slow
>   tailnet/BT link). A tap in that time cancelled the pending play, or paused it right
>   after it started, so a Play on open looked like it never came and Play took several
>   taps. Now `AudioPlayerController.starting` is set from the tap (and from the moment an
>   autoplaying player page opens) until `player.play()`: the button shows a spinner and
>   `togglePlayChecked` ignores taps meanwhile, and a Pause tap within 0.8 s of the play
>   starting (a hurried double tap). After that a tap pauses as before.
>
> Code: `lib/player/darts/booksync.dart`, `android/.../BookSync.kt` and comments
> marked `booksync` in `audio_player.dart` and `player_view.dart`. Tests:
> `test/player/booksync_test.dart`. Upstream's sync tests pin the old cadence and
> turn the guard off in their `setUp`. Build: `../tools/build-abs-wear.sh`
> (Flutter 3.47.9, builds in `~/.local/share/booksync/build`, APKs in `~/.local/share/booksync/apks/abs_wear-fork/`).

![ABS Wear][abs_wear_header]

[![style: very good analysis][very_good_analysis_badge]][very_good_analysis_link]
[![License: GPL-3.0][license_badge]][license_link]

[Audiobookshelf][abs_github_link] on your Wear OS watch: a standalone app for listening to your audiobooks and podcasts, no phone needed.

⌚ **[Get ABS Wear on Google Play][play_store_link]** ⌚

<p align="center">
  <img src=".github/pictures/library.png" width="200" alt="Library: Continue Listening with covers">
  <img src=".github/pictures/player.png" width="200" alt="Player with chapter controls">
  <img src=".github/pictures/controls.png" width="200" alt="Volume, speed and sleep timer">
  <img src=".github/pictures/episodes.png" width="200" alt="Podcast episodes">
</p>

---

## Features

- **Audiobooks and podcasts**: Continue Listening, browse your libraries, switch between them.
- **Stream or download**: listen offline; progress syncs when you're back online.
- **Player**: chapters, 10-second skips, playback speed, sleep timer and volume.
- **Plays in the background** with media controls, also with the screen off.
- **Made for the watch**: rotary crown scrolling, ambient mode, large text and screen reader support.
- **Password or SSO login**, right on the watch.
- **18 languages**.

Needs Wear OS 3 or newer and your own [Audiobookshelf][abs_github_link] server.

---

## Logging in

Enter your server address and tap **Next**. The watch shows the login options your server offers, one question per screen.

- **Password**: your Audiobookshelf username and password.
- **SSO ([OpenID Connect][abs_oidc_docs])**: sign in with your identity provider right on the watch, over Wi-Fi or LTE. Works with Authentik, Authelia, Logto, VoidAuth, tinyauth, Keycloak, Gitea and Pocket ID (approve on another device). Forgejo, Dex, Kanidm and Zitadel should work but are untested. Passkeys and captchas aren't supported. More providers: [#80][sso_providers_issue].
- **Continue on phone**: when the watch can't sign in by itself (for example Google or a passkey), the sign-in opens on your paired Android phone. Nothing extra to install. Microsoft Entra ID doesn't work this way yet ([#82][ms_phone_issue]).

**SSO setup for the server admin:** in Audiobookshelf, **Settings → Authentication → Allowed Mobile Redirect URIs**, add `abswear://oauth`, and for Continue on phone also `https://wear.googleapis.com/3p_auth/dev.koit.abs_wear`. The identity provider needs the same redirect URIs as for the official Audiobookshelf app (`/auth/openid/callback` and `/auth/openid/mobile-redirect`).

After login the watch only talks to Audiobookshelf. To cut off a user's access, disable them there, not in the identity provider.

---

## Installing

The easiest way is [Google Play][play_store_link].

To install a release by hand instead, download the APK for your watch from the [releases page][releases_page]:

- `app-armeabi-v7a-production-release.apk`: most watches, including 32-bit ones like the OnePlus Watch 2.
- `app-arm64-v8a-production-release.apk`: 64-bit ARM watches.
- `app-x86_64-production-release.apk`: the Wear OS emulator.

Then turn on ADB debugging on the watch and install it with [adb][android_platform_tools]:

```bash
adb connect <watch-ip>:<port>   # Wi-Fi debugging; skip when connected by cable
adb install app-armeabi-v7a-production-release.apk
```

---

## Development 🚀

The app has three flavors, each its own app on the watch:

```sh
flutter run --flavor development --target lib/main_development.dart
flutter run --flavor staging --target lib/main_staging.dart
flutter run --flavor production --target lib/main_production.dart
```

### Tests 🧪

```sh
flutter test --coverage --test-randomize-ordering-seed random
```

End-to-end tests run on a watch or emulator against a throwaway Audiobookshelf server. [tool/abs_test_server](tool/abs_test_server) sets it up, including the demo library used for the screenshots above:

```sh
bash tool/e2e.sh <device-id>
```

### Translations 🌐

Strings live in `lib/l10n/arb/` ([flutter_localizations][flutter_localizations_link]). Add a key with a description to `app_en.arb`, add it to every other `app_*.arb` file, and use it with `context.l10n.yourKey`. A test checks that every language has every key.

---

## Special thanks 😊

- [advplyr][advplyr_github_link], author of Audiobookshelf
- [nyxholas][nyxholas_github_link], moderator and contributor of Audiobookshelf

ABS Wear is a third-party app and isn't affiliated with the Audiobookshelf project. Screenshots show a demo library of public-domain titles.

[abs_github_link]: https://github.com/advplyr/audiobookshelf
[abs_oidc_docs]: https://www.audiobookshelf.org/docs/documentation/server-management/oidc-authentication
[abs_wear_header]: .github/pictures/ABS_Wear_header.png
[advplyr_github_link]: https://github.com/advplyr
[android_platform_tools]: https://developer.android.com/tools/releases/platform-tools
[flutter_localizations_link]: https://api.flutter.dev/flutter/flutter_localizations/flutter_localizations-library.html
[license_badge]: https://img.shields.io/badge/license-GPL--3.0-blue.svg
[license_link]: LICENSE
[nyxholas_github_link]: https://github.com/nichwall
[play_store_link]: https://play.google.com/store/apps/details?id=dev.koit.abs_wear
[releases_page]: https://github.com/RasmusKoit/abs_wear/releases/latest
[sso_providers_issue]: https://github.com/RasmusKoit/abs_wear/issues/80
[ms_phone_issue]: https://github.com/RasmusKoit/abs_wear/issues/82
[very_good_analysis_badge]: https://img.shields.io/badge/style-very_good_analysis-B22C89.svg
[very_good_analysis_link]: https://pub.dev/packages/very_good_analysis
