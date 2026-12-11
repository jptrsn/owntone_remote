# Plan — issue #108 (pause control not working from notification tray)

Run: attended host session 2026-12-10 (user present and directing; the user is
the issue reporter). Base: `develop` @ `767bcec`. Branch: `fix/108-honest-card`
(renamed from `fix/108-paused-heartbeat` after v1 was falsified — see below).
Device policy: Pixel 6 (`25071FDF600953`) is the host-run device pass for this
session (user decision lineage: dv-003/dv-004); all server mutations ran with
every output deselected (inaudible); server left `state=pause` throughout.

## INTENT

Reporter: pause/resume from the media notification, lock screen, and the
notification shade does not affect the OwnTone server "while the app is open
and connected". Investigation (full public record: the issue #108 comments
posted 2026-12-10) established the mechanism; this unit fixes it.

## ROOT CAUSE (measured 2026-12-10, Pixel 6 / Android 17, OwnTone 29.3)

- **The dispatch chain is healthy whenever the card is alive.** Shade tap
  moved the server twice (17:35; 18:45 with the system trace
  `MediaSessionService: tempAllowlistTargetPkgIfPossible …
  reason:MediaSessionRecord:pause`); a lock-screen tap moved it
  (18:47–18:50, under the wake→dump→tap-inside-awake-window protocol); the
  debug broadcast — the exact PendingIntent form the notification actions
  use — moved it (18:43: `I/DebugMediaButton: forwarding keycode=85` →
  `I/flutter: click(media)` → server pause→play).
- **The failure state is Android 14+ engagement revocation.**
  `MediaSessionService.setFgsInactiveLocked` stops the mirror's media
  foreground service exactly **600 s after the last playback-state transition
  out of play** (v1 measurement refined below: same-state republishes do NOT
  refresh the window — only a `playing` false→true edge does, via
  `AudioService.enterPlayingState`). Measured kill anchors from paused
  publishes: 18:14:14.435, 19:11:29.206, 20:40:32.275
  (`am_foreground_service_stop … duration=600061 STOP_FOREGROUND`),
  21:46:06.098. After the stop the notification loses its
  `FOREGROUND_SERVICE` flag, SystemUI renders no shade card (the detached
  record does not even get a row — screenshot) and no lock-screen tile;
  `Media button session is null` and stays null (the media-button session is
  selected from uids with active *local* audio playback, which a remote mirror
  never has).
- **Playing keeps the card alive; paused does not.** While the server plays,
  the position ticker's `playing: true` publishes are same-state (no edge —
  but the window only ever started at a transition, and a playing session
  never transitions out of play, so the FGS survives; verified: foreground
  from 18:33:30 still foreground at 19:01:30, a fully idle 11-minute stretch).
  A paused session's last transition out of play starts the 600 s countdown;
  the FGS dies ~10 minutes into any pause and resume becomes unreachable
  until the next state change or app launch. That dead window is the bug.
- **Ruled out, with evidence:** owntone_sync as the server driver (local
  just_audio, zero `/api/player` calls, not running); connection gating
  (`isConnected` is the phase machine's REST-reachability phase; taps while
  connected go through); the stale-card theory (`am force-stop` deletes the
  notification record 2→0 — a dead process leaves no tappable card); plugin
  gating (`androidStopForegroundOnPause: false` is effective — the 18:04
  play→pause kept the FGS up); coordinate/doze harness artifacts (re-verified
  under the strict protocol).
- **Consistency with the report:** at filing time (17:24 local) the events
  buffer (back to 15:26) contains no FGS or notification events for the
  package — the card was not alive at the attempt, matching the post-kill
  dead state.

## v1 — PAUSED HEARTBEAT: FALSIFIED ON DEVICE (commit `f4a1717`, reverted)

v1 republished the paused state every 5 min (half the 600 s window), betting
that any publish refreshed the window. **Device falsification (2026-12-10
evening):** a same-state paused republish does NOT refresh the window — the
card died on schedule mid-test. Only a `playing` false→true edge refreshes it
(`AudioService.enterPlayingState` restarts the countdown via
`startForegroundService` + `startForeground`; proven from background on this
device: 17:56 revoke → 18:04 background play-edge re-assert → 18:14
re-revoke). The heartbeat was reverted (`git reset --hard HEAD~1`); the
falsification is posted on issue #108 (comment 7606911443). Ecosystem check:
platform-wide behavior (androidx/media#672 "working as intended"; Pocket
Casts / AntennaPod / Spotify all lose the paused card); no upstream fix in
audio_service 0.18.19 (latest).

## v2 — THE HONEST CARD (user-approved scope 1+2)

User's product rule (verbatim): "We can't leave a card that has controls in
the UI when those controls don't do anything, so we should clear the card
from the notification tray when that happens." Approved scope:

1. **Disconnected** → clear the card; **wake-restore** on reconnect.
2. **Post-revoke lingering record** → platform-side watcher clears it.
   Working card untouched (no engagement-window gaming).

### Scope 1 — mechanism (two falsifications to the final shape)

- **a) `NotificationManager.cancel()` — REFUSED by the platform.** First
  implementation had the guard call `notificationManager.cancel(record.id)`
  on disconnect. Measured no-op on the Pixel 6 (Android 17): the record
  survived 90 s+ of polling with unchanged `when`. AOSP NMS rule: "Don't
  allow client applications to cancel foreground service notis" — the
  refusal is absolute for app callers on their own FGS notification.
  (NoMan adds `FLAG_NO_CLEAR|FLAG_ONGOING_EVENT` to FGS records;
  audio_service sets neither.)
- **b) `stopForeground(STOP_FOREGROUND_REMOVE)` via `AudioServiceBridge` —
  the sanctioned path (final shape).** The only app-side removal of an FGS
  notification is leaving the foreground from inside the service:
  `Service.stopForeground(STOP_FOREGROUND_REMOVE)` cancels the notification
  and removes it from display (SDK docs) while the service keeps running as
  a started service. `AudioService.instance` is package-private in audio_service
  0.18.19 (`static AudioService instance;`), so the bridge is a **Java** file
  in audio_service's own package
  (`android/app/src/main/java/com/ryanheise/audioservice/AudioServiceBridge.java`):
  - Kotlin cannot resolve Java package-private members at all (measured:
    "Unresolved reference 'instance'" from a same-package Kotlin file) —
    Java's own rules allow it.
  - javac needs AudioService's superclass chain
    (`androidx.media.MediaBrowserServiceCompat`) to resolve the call;
    audio_service declares `androidx.media:media:1.7.0` as `implementation`
    (hidden from consumers), so the app adds
    `compileOnly("androidx.media:media:1.7.0")` — compile-time visibility
    only; the class is already in the runtime APK via audio_service.
  - Design intent: a plugin upgrade renaming the field breaks the BUILD
    (loud), never fails silently at runtime (the reflection alternative).
- **Dart side** (`lib/src/audio/mirror_handler.dart`): `setConnected(bool)`
  (pushed from `main.dart`'s connection listener) — on disconnect: stop the
  position ticker (it would keep publishing `playing: true`) + suppress
  publishes in `_sync()` (audio_service's `updateNotification()` re-posts on
  every state message while the service believes it is foreground — one
  publish would resurrect a dead-controls card) + invoke the guard's
  `cancel`; on reconnect: `_rewakeMediaSession()` publishes
  `[playing:false, playing:true, real]` — the leading reset is load-bearing
  (the Java-side `playing` field may still be `true` from before the
  disconnect, so a true→true publish has no edge), the false→true edge
  re-enters the foreground through audio_service's own
  `enterPlayingState`, and the settle publishes the real (paused) state —
  the same shape as the boot wake.
- **Observability:** `honest-card:` Dart log lines + guard `Log.i`
  (attach/detach/cancel-requested/cancel-result/watcher polls) — the #82
  click-log precedent, so a device capture can tell "never asked" from
  "asked, platform did not comply" from "cleared".

### Scope 2 — watcher: mechanism FALSIFIED → DROPPED (user decision)

`MediaNotificationGuard.kt` polls the active notifications every 60 s and
clears a detached record (no `FOREGROUND_SERVICE` flag) only when it is the
*same post* last observed healthy (`postTime <= lastAttachedPostTime`,
2-poll hysteresis, fresh process never clears) — the rule that keeps a
re-posted working card untouched.

**Falsification (measured 2026-12-10, two incidents):** the platform's own
revoke handling RE-ENQUEUES the record — flag-stripping requires a new post
(Notification flags are immutable), so postTime jumps to the revoke moment:
incident 21:46:06 — `setFgsInactiveLocked` at 21:46:06.098, record postTime
21:46:06.117 (19 ms later), while the app was provably offline and silent
(no flutter log lines, ticker stopped, `_sync` suppressed, no reconnect since
21:36:25 — wifi was still off at 22:14 per `settings get global wifi_on`).
Consequence: for every platform-revoked record,
`postTime > lastAttachedPostTime` forever → `staleRemnant=false` → the
watcher never clears. The postTime rule cannot fire against platform
revokes. (Re-confirmation run on the v2 build pending at commit time.)

**Analysis — what job is left for the watcher:**
- A revoked-but-connected record's controls still WORK (session active,
  server reachable) — clearing it would violate "never clear a working
  card"; and on the tested device it renders nothing anyway (root-cause: no
  shade row, no lock-screen tile — screenshot evidence).
- The disconnected state (the only state where controls are provably dead)
  is fully covered by scope 1: cancel at disconnect removes the card
  (attached: stopForeground REMOVE; already-detached remnant: the guard's
  direct-cancel branch, sanctioned because the refusal applies only to live
  FGS records). Disconnect-after-revoke and revoke-after-disconnect both
  leave no record for the watcher to clear.
- Recommendation: **drop the watcher** — scope 1 satisfies the user's rule
  in every state constructible on the tested device; the watcher is dead
  code that polls forever without ever clearing. Alternative if OEM
  lock-screen rows are a concern on untested devices: a watcher that clears
  detached records *only while Dart reports disconnected* — but scope 1's
  cancel already does exactly that at the disconnect moment, so the watcher
  would only cover "process killed while disconnected" (next launch's boot
  wake re-posts over the record anyway).

**Decision (user, 2026-12-10, attended): DROP the watcher.** The guard ships
with its one job — the disconnect clear (`stopForeground` REMOVE via the
bridge + direct-cancel fallback for detached records). The 600 s paused
revoke itself stays as documented platform behavior (ecosystem-standard:
androidx/media#672; Pocket Casts / AntennaPod / Spotify behave the same).
Confirmation run on the v2 build (below) closed the falsification: revoke
22:35:32.189 = exactly 600.0 s after the last transition out of play
(22:25:32), record postTime 22:35:32.206 — 17 ms later, app silent,
`staleRemnant=false` forever.

## DEVICE EVIDENCE (v2 build, pid 8121, 2026-12-10 evening)

| Time | Event | Evidence |
|------|-------|----------|
| 22:21:32 | launch → connected | `connection: connecting → connected` |
| ~22:21:40 | baseline card | record id=1124 `flags=NO_CLEAR\|FOREGROUND_SERVICE actions=3`; `isForeground=true foregroundId=1124 types=0x2`; guard attached |
| 22:22:04.204 | disconnect (`svc wifi disable`) | `server probe failed` → `connection: connected → offline` → `honest-card: connected -> false` |
| 22:22:04.210 | guard cancel | `cancel requested: record=1124` → `cancel result: stopForeground=true before=1124 after=null attachedAfter=false` — record removed within the handler turn |
| 22:22:05 | tray state | `dumpsys notification`: **0 records** for the package; ServiceRecord still present (started service survives) |
| 22:22:54.330 | reconnect (`svc wifi enable`) | `connection: offline → connected` (12 s after wifi-on, backoff cap) → `honest-card: connected -> true` |
| 22:22:55 | restored card | record id=1124 back, `flags=NO_CLEAR\|FOREGROUND_SERVICE actions=3`; `isForeground=true` — the `[false,true,real]` wake re-entered the foreground |
| 22:24:11 | firewall trade-off test start | `svc wifi disable` → `connected → offline` + `honest-card: connected -> false` (card cleared again) |
| 22:24:20–22:25:19 | 60 s Dozing, no FGS | `mWakefulness=Dozing` throughout; no screen interaction |
| 22:25:31.947 | reconnect WHILE Dozing | `connection: offline → connected` — **no firewall deferral**: the started service + partial wake lock is enough for the per-uid network policy (the 2026-10-26 no-FGS deny finding does not apply to this state) |
| 22:35:32.189 | watcher confirmation run: platform revoke | `setFgsInactiveLocked` = exactly 600.0 s after the last transition out of play (22:25:32 re-wake settle); record postTime 22:35:32.206 (17 ms later, app silent) → guard 22:36:30 poll: `detached ... staleRemnant=false` — the postTime rule can never fire (confirms the falsification on the v2 build) |
| 22:37:46.050 | disconnect over a detached remnant | `cancel requested: record=1124` → `stopForeground=true ... after=1124 attachedAfter=false` → direct-cancel fallback fired → record count **0** |
| 22:38:01.160 | reconnect | `offline → connected` → `honest-card: connected -> true` → `isForeground=true ... flags=NO_CLEAR\|FOREGROUND_SERVICE actions=3` — card restored |
| pending | final artifact smoke (post watcher-removal rebuild) | **DONE** — see verification row 7 (pid 9103: clear + restore, 23:00:58 / 23:01:14) |

## VERIFICATION

| # | Criterion | Result |
|---|-----------|--------|
| 1 | Disconnect clears the tray card; service survives | **DONE** — 22:22:04 evidence above (record 0, ServiceRecord present) |
| 2 | Reconnect restores the card with FGS flags | **DONE** — 22:22:54 evidence above (`isForeground=true`, 3 actions) |
| 3 | Disconnect with screen off does not defer reconnect detection | **DONE** — 22:25:31 evidence above (reconnected while Dozing, no FGS) |
| 4 | Watcher behavior on a platform revoke (scope 2) | **DONE — falsified, watcher dropped by user decision** — 22:35:32 evidence above (postTime = revoke moment, `staleRemnant=false` forever) |
| 5 | Gates: `flutter analyze` 0 issues; `dart format` clean; `flutter test --exclude-tags live` green; `flutter build apk --debug` | **DONE** on the final tree (watcher removed): analyze 0 issues; format clean — **123 files** (clean-tree count; a local run reports 132 because `dart format` does not honour .gitignore and counts 9 generated `build/`/`.dart_tool/` files — the PR tree and CI carry 123; r1 review finding 2); 737/737; build ✓ |
| 6 | Old-bug regression: pause → 11 min idle → resume reachable | **NOT APPLICABLE as written** — v2 does not keep the card alive through the dead window (platform behavior, ecosystem-standard); the honest card is gone by design. The user-facing improvement: no dead-controls card ever; reconnect restores the card in seconds (measured). Watcher dropped by user decision. |
| 7 | Final artifact smoke (post watcher-removal rebuild, pid 9103) | **DONE** — connect 23:00:27 → `isForeground=true`; disconnect 23:00:58 → `stopForeground=true ... after=null`, record 0; reconnect 23:01:14 → `honest-card: connected -> true` → `isForeground=true ... NO_CLEAR\|FOREGROUND_SERVICE` |

## REVIEW RECORD

- **Round 1 (2026-12-10/11, independent reviewer, attended session):**
  APPROVE — 0 blocker / 0 major / 2 minor / 1 nit. Report posted to PR #109
  (comment 7623865356): mutation log (a)/(c)/(d) killed, (b)/(b1) exposed the
  finding-1 gap; claims audit held every derivable figure (600.0 s anchor,
  postTime deltas, gate counts except the format figure, audio_service/SDK
  source citations).
- **Fix round (same branch):** finding 1 — added the stopped-branch
  suppression test (the entry-guard-only mutation now goes red; verified by
  mutation run, restored from backup per the repo trap rule); finding 2 —
  the format figure corrected to the clean-tree count (123) here and in the
  session log; finding 3 (nit) — the stale "watcher" wording in the
  `mediaNotificationChannel` declaration comment reworded. The probe-race
  test stays a documented residual (needs a delay-capable artwork fake;
  reviewer-scoped optional; noted in the test suite header).

## RISKS / NOTES

- **The paused card is still revoked after 600 s** — v2 does not fight the
  platform (v1's goal). What v2 changes: the tray never holds a card whose
  controls cannot be honoured (user's rule), and reconnect restores the card
  within one backoff tick (measured ≤ 30 s + connect time).
- **FGS loss while disconnected** (stopForeground REMOVE drops foreground
  priority): measured NO deferral on the Pixel 6 (evidence row 3). Deeper
  Doze (10+ min) untested — documented as a known-unknown, not a blocker.
- **The service survives disconnect as a started service** with its partial
  wake lock held (audio_service acquires on `enterPlayingState`, releases
  only on `exitForegroundState` — not reached on this path). The process is
  not frozen (running service) and the reconnect loop keeps probing.
- **Android < 14**: no engagement revocation exists there; the card lives as
  before; scope 1's clear/restore is inert-but-correct (cancel works, wake
  re-posts).
- **audio_service upgrade risk**: the bridge breaks the BUILD if
  `AudioService.instance` is renamed/removed (loud direction, by design);
  the `compileOnly` androidx.media pin breaks the build if audio_service
  drops/changes it — both are compile-time signals, never silent runtime
  failures.
- **The watcher was dropped** (user decision 2026-12-10) after its
  mechanism was falsified on device (platform revoke re-enqueues the record;
  postTime rule can never fire) and its remaining job analyzed to zero
  (revoked-but-connected records have working controls and render nothing;
  disconnected is fully covered by scope 1). The 600 s paused-revoke itself
  is documented platform behavior — the honest card is gone by design;
  reconnect restores it within one backoff tick (measured ≤ 30 s + connect).
  OEM lock-screen rows on untested devices remain a known-unknown (the
  record renders nothing on the tested Pixel 6).
