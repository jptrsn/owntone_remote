# Plan — issue #103 (server-side shuffle + Now-Playing landing)

Run: attended host session 2026-12-01 (user present and directing).
Spec: GitHub issue #103 (verbatim acceptance criteria). Base: `develop`
@ `fc64cbf`. Branch: `fix/issue-103-server-side-shuffle`.
Device policy deviation from unattended PROCEDURE: **user explicitly
authorized the Pixel 6 (`25071FDF600953`) for the host-run device pass**;
the builder/fixer subagents stay hardware-free (all device rows
`BLOCKED-PENDING-HOST-VERIFICATION` until the host pass fills them).

## INTENT

Fix the two defects of issue #103:

1. Shuffle on playlist/album/artist-albums detail builds the queue
   client-side (unbounded `limit=-1` fetch + client shuffle + one giant
   comma-joined POST). Replace with the docs-blessed single server-side
   call: `POST /api/queue/items/add?uris=<container>&clear=true&
   shuffle=true&playback=start`.
2. No browse-screen play affordance lands on Now Playing. Promote
   search's `play()` into one shared helper that navigates **only on
   success** and use it for EVERY playback-initiating action.

Retire the R-19 "shuffle without toggling global mode" clause (documented
consequence: after Shuffle the server's shuffle mode is ON until the user
turns it off).

## APPROACH (file set = issue's "Where"; nothing else)

1. `lib/src/api/owntone_api.dart` — `playUris` gains
   `{bool shuffle = false}`; send `query['shuffle'] = 'true'` ONLY when
   true (never `shuffle=false` — docs: any other value DEACTIVATES the
   mode; omitted leaves it untouched). Update the playUris doc comment.
   `addUris` (Play Next / Add to Up Next path) must NOT gain or send a
   shuffle param — its "never sent" comment (:325-328) stays.
2. `lib/src/queue/queue_controller.dart` — delete `playUrisShuffled`
   (:231-245), add `Future<bool> shufflePlay(String containerUri)` riding
   `_action` verbatim (unit-011 single-flight + trailing refresh; no
   second refresh path): `api.playUris([containerUri], clear: true,
   startPlayback: true, shuffle: true)`. Rewrite its doc: R-19 amended —
   server-side shuffle mode is the mechanism; **Supervised** (play-class).
3. `lib/src/ui/browse_screens.dart` — delete `_shufflePlaySet`
   (:92-119) and its dead comments. Wire the three Shuffle overflow
   entries to `queue.shufflePlay(<container>)`:
   `PlaylistTracksScreen` → `playlist.uri` (:242), `ArtistAlbumsScreen` →
   `'library:artist:${artist.id}'` (:350), `AlbumTracksScreen` →
   `album.uri` (:493). Update comments :233-235, :336-341 (artist-albums
   Shuffle semantics CHANGE: whole-discography track shuffle replaces the
   album-block shuffle — intentional improvement, PR calls it out),
   :485-487.
4. `lib/src/ui/root_screen.dart` — add the shared playback-initiation
   helper next to `showNowPlaying` (name per builder's taste, e.g.
   `playAndShowNowPlaying`), semantics:
   `Future<void> helper(BuildContext, {required Future<bool> Function(
   QueueController)})` — read controller, AWAIT the action, on success →
   `showNowPlaying(context)` if `context.mounted`; on failure → snackbar
   with `queue.actionError ?? '<Label> failed.'` via
   `ScaffoldMessenger.of(context)` if `context.mounted`, stay on the list.
   (The existing `actionErrorSeq` snackbars live in NowPlaying/Queue/
   Outputs screens only — a browse screen's failure is NOT otherwise
   visible, so the helper surfaces it.)
5. Wire EVERY playback-initiating affordance through the helper —
   replace each `unawaited(...playUris(...))` / shuffle call:
   `PlaylistsScreen` row play (:206); `PlaylistTracksScreen` Play All
   (:239), Shuffle (:242), row play (:267); `ArtistsScreen` row play
   (:306); `ArtistAlbumsScreen` Play All (:345), Shuffle (:350), row play
   (:380); `AlbumsScreen` row play (:414); `AlbumTracksScreen` Play All
   (:491), Shuffle (:493), row play (:510); `TracksScreen` row play
   (:458); `GenreAlbumsScreen` row play (:580).
   `lib/src/ui/search_screen.dart` `play()` (:327-330) — move onto the
   SAME helper (its current unconditional `showNowPlaying` becomes
   success-gated). Do NOT navigate for Play Next / Add to Up Next /
   `onOpen`.
6. `docs/REQUIREMENTS.md` R-19 (:234-245) — amend acceptance: "Shuffle
   plays the set via server-side shuffle mode: single add call with
   container uri + `clear=true&shuffle=true&playback=start`; documented
   consequence: global shuffle mode is ON afterwards" (note the 2026-12-01
   amendment + issue #103). No other R-ID changes.

## VERIFY-LIVE (host confirms; builder codes against docs + these records)

VL1 — container-URI single-request expansion with `shuffle=true`:
official json-api docs (issue-cited, docs-mcp) + repo's own live history
(container-uri Play All verified 2026-11-20; add-time shuffle param
verified global-setter 2026-11-20). End-to-end re-observation is device
check D1-D5 below.
VL2 — after the shuffle add, `GET /api/player` reports `shuffle:true`
(device check D2).

If VL fails live during the host pass in a way that contradicts the
design, the build stops before merge (report § Corrections + unit
blocker).

## TESTS (derive from REQUIREMENTS.md; cite R-IDs; fakes only, no network)

- `test/detail_overflow_test.dart`:
  - Flip the `QueueController.playUrisShuffled (R-19)` group (:283+):
    `shufflePlay` fires EXACTLY ONE `POST /api/queue/items/add` whose
    `uris` is the single container URI, with `clear=true`, `shuffle=true`,
    `playback=start`; NO `?limit=-1` tracks GET; no comma-joined track-URI
    list. (Tests that assert the OLD "no ?shuffle" contract must flip —
    a green suite with or without them is not truth.)
  - Keep (and keep passing) the Play All / Play Next / Add to Up Next
    request-capture assertions: those three send NO `shuffle` param
    (:162-165, :451-476 region).
  - Per-screen overflow Shuffle taps (playlist/album/artist-albums) hit
    the fake with the correct single container URI.
- Navigation tests (pattern: `test/search_screen_test.dart:526` group;
  harness per `test/app_drawer_test.dart`): for each playback-initiating
  tap above — success (fake controller true) → route stack collapses to
  root NowPlayingScreen; failure (false) → no navigation + error surfaced
  (snackbar text). Play Next / Add to Up Next / `onOpen` → NO navigation.
- Search `play()` test: success navigates (existing), NEW: failure does
  NOT navigate.

## DEVICE (host-run on Pixel 6, user-authorized; builder records BLOCKED)

Preconditions (host, every step): `curl /api/player` `state==pause`
re-verified immediately before any play-class action; all outputs
deselected (`PUT /api/outputs/set {"outputs":[]}`) so playback is
inaudible — snapshot originals [ESP-CAAC64, Volumio Kitchen] and restore;
queue snapshot (`GET /api/queue` → /tmp file); shuffle baseline = true.
OwnTone v29.3 @ 192.168.1.13. Harness: `flutter run` debug +
flutter-agent-lens / VM `evaluate_expression` (uiautomator bridge is dead
on this device — AGENTS). Beware autonomous owntone_sync on the device.

- D1: Shuffle a playlist from the app → queue lands in one shot (single
  refetch shows full expanded set; no per-item trickle), queue size ==
  playlist total.
- D2: `GET /api/player` shows `shuffle: true` afterwards.
- D3: app screen is Now Playing (route stack root) after the tap.
- D4: playback order shuffled (queue order != playlist order for a
  multi-track playlist).
- D5: toggle shuffle off on Now Playing → replays in playlist order.
- Restore: `PUT /api/player/shuffle?state=true` (original),
  `PUT /api/queue/clear` (issue-prescribed restore; snapshot kept as
  evidence), re-select the two original outputs + verify selection,
  verify `state==pause`.

## SAFETY

- Builder/fixer: ZERO server writes (GETs at most, prefer docs-mcp), zero
  adb/emulator/Pixel-6, no AVDs. All playback-class device rows →
  `BLOCKED-PENDING-HOST-VERIFICATION`.
- Host device pass: nothing play-class unless paused-verified + outputs
  deselected (inaudible); next/previous are play-class (AGENTS 2026-11-27
  correction); snapshot/restore everything mutated; incident →
  SESSION-LOG entry.
- No `flutter test` touches the server (all `live`-tagged excluded from
  gates).

## RISKS

- Global shuffle mode left ON after Shuffle — accepted, documented
  (R-19 amendment + RELEASE-adjacent notes in PR body).
- Artist-albums Shuffle semantics change (block → per-track) —
  intentional per issue §3; called out in PR.
- Search `play()` failure path changes (no more navigate-on-failure) —
  required by issue §5.
- Restoring the 1317-item queue is NOT attempted (issue's own restore =
  `PUT /api/queue/clear`); snapshot file recorded as evidence.

## OPEN-QUESTIONS

(none — the issue froze the shape)
