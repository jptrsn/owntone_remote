# SCREENS — OwnTone Remote

**Status: partial.** The **now playing** screen + persistent notification
(unit 002) are specified below — **reviewed and approved by the user
2026-10-11, no changes requested** (decisions: no tap-to-fullscreen text
in v1; drag-state sliders; optimistic updates + rollback snackbar;
notification metadata title/artist/album with play/pause/next/previous
controls; stopped state keeps play enabled). All other screens
are the job of the `spec-authoring` intent (never run yet) — this file is
created early so remote-app units have a finish line, and each section is
added there.

Behaviour-based, Material 3 (D6): this documents *what* each screen shows
and does, mapped to JSON endpoints — not ReTune's pixels (D5 clean-room).
The UX *shape* mirrors ReTune's information architecture: a remote that is
always looking at the server's now-playing state, with the library
reachable one tap away.

| Screen | Spec | Required by |
|---|---|---|
| **Settings** (server, rocker step, About entry) | below (units 001 + 008) | R-01, R-14 |
| **About** | below (unit 008) | R-14 |
| **Now playing** | below | R-03, R-04, R-05, R-07 |
| Notification (persistent) | below | R-07 |
| **Outputs / speakers** | below (unit 004) | R-09 |
| Library browse (playlists / artists / albums / genres) | TBD | R-10 |
| Queue | TBD | R-11 |
| Rating (stars on rows + now playing) | below (unit 006) | R-12 |
| Search | below (unit 007) | R-13 |

---

## Now playing (R-03, R-04, R-05, R-07)

The app's home screen and the live mirror of the server's player. Single
source of truth: `PlayerController` (REST refetch on every WS
invalidation, D2); the screen and the notification are both projections
of it.

### Layout (top → bottom, fixed, never scrolls)

All controls must be visible in the viewport without scrolling; the
artwork absorbs the slack and shrinks (1:1 preserved) — user requirement
2026-10-11, unit 001 criterion 8.

1. **App bar** — app name; `OwnTone <version>` (from `/api/config`);
   sync label derived from the WS phase (`sync: live` /
   `sync: reconnecting…` / `sync: off (server)`); settings action →
   Settings screen.
2. **Offline banner** (app-wide, unit 001) — shown whenever the
   connection is not `connected`; all controls below are disabled while
   it is up.
3. **Output line** — `Playing via: <selected output names>` (from
   `/api/outputs`); hidden when there are no outputs.
4. **Artwork** — square, `maxwidth=600` downscaled from the server
   (`/artwork/…`); centered in the remaining vertical space.
5. **Title** — headline, up to 2 lines, ellipsis.
 6. **Artist · Album**, and below it the **rating** — artist · album on
    one line, ellipsis; the tappable 5-star control (R-12, unit 006) on
    its **own row, centered, below** that line, for the current *track*
    (hidden when stopped) — design intent per issue #25, not inline.
    The extra row's fixed height is absorbed by the viewport-fit contract
    (criterion 8, unit 001): the artwork sits in an `Expanded` and
    shrinks, and the entry row was tightened 32→24px; pinned by the
    short-viewport tests (reverting the tightening overflows a 360×560
    surface by 6px — mutation-verified).
7. **Progress row** — elapsed time (left) · seek slider · total time
   (right).
8. **Transport row** — previous · play/pause (large) · next.
9. **Mode row** — shuffle · repeat · consume · stop.
10. **Volume row** — `volume_down` icon · slider 0–100 · numeric label
    (0–100) · `volume_up` icon.

### Data

- `/api/player` → state, repeat, consume, shuffle, volume,
  `item_id`, `item_length_ms`, `item_progress_ms`, `artwork_url`.
- `GET /api/queue?id=now_playing` → title/artist/album/length/artwork of
  the current item (null when stopped or queue empty).
- Artwork: relative URLs resolved against the web root; **404 or absent
  → placeholder** (music-note icon on a surface-container box).
- **Progress while playing:** OwnTone sends no periodic `player` events.
  The screen extrapolates locally between refetches (ticker, ~500 ms,
  clamped to track length); every WS invalidation refetches and the
  extrapolation re-bases on the fresh `item_progress_ms`. **No REST
  polling** (R-03: drift stays < 2 s over 10 min of playback).
- **Refetch policy:** WS `player` / `volume` / `options` / `queue`
  events and every reconnect → refetch player + now-playing item;
  failures surface as a sync-error strip ("Sync failed — showing last
  known state"), not a blank screen.

### Actions → endpoints

| Control | Endpoint | Notes |
|---|---|---|
| Play/pause (toggle) | `PUT /api/player/play` / `pause` | **SUPERVISED** (audio) for play |
| Next / previous | `PUT /api/player/next` / `previous` | stays paused while paused |
| Stop | `PUT /api/player/stop` | |
| Seek | `PUT /api/player/seek?position_ms=N` | committed on **release** (below) |
| Shuffle | `PUT /api/player/shuffle?state=true|false` | |
| Repeat | `PUT /api/player/repeat?state=off|all|single` | UI cycle off → all → single → off |
| Consume | `PUT /api/player/consume?state=true|false` | |
| Volume | `PUT /api/player/volume?volume=N` | committed on **release** (below) |

Every action goes through `PlayerController` so the pause-origin tracker
(D9) and the notification stay consistent.

### Interaction design (decided here)

- **Drag-state sliders (spike Finding 14).** Both the seek slider and
  the volume slider use *local drag state*:
  - finger down → the slider shows the finger's position, independent of
    the server; incoming server updates (WS refetches, rocker, web UI)
    **do not move a slider that is being dragged**;
  - seek: while dragging, the local progress ticker is frozen on the
    dragged value; on release the app sends one `seek?position_ms=` and
    re-bases from the confirming refetch;
  - volume: while dragging, the label shows the local value; on release
    the app sends one `volume?volume=N`; the server's answer (refetch)
    is what the UI converges to — a failed send rolls the value back.
  - Rationale: today a remote update yanks the slider under the finger
    and a finger in contact fires a stray absolute write.
- **Optimistic updates with rollback (unit 002).** A control press
  updates the UI immediately (e.g. the play icon → pause, the repeat
  icon advances, the volume label moves); the confirming refetch
  reconciles. A failed call (5xx / network) **rolls the UI back** and
  shows a **snackbar** with the typed error (`PlayerController`
  surfaces the message; the screen renders it). The notification mirrors
  the same reconciled state.
- **Text:** title/artist/album ellipsize; **no tap-to-fullscreen text
  view in v1** (the unit's open question — decided out: the fields are
  short for this library, and a fullscreen reader is gold-plate without
  a spec). P2 candidate if it comes up.

### States

| State | Rendering |
|---|---|
| Connecting / first fetch | spinner (connected) or "Waiting for the server…" (not connected) |
| Playing | play icon = pause; progress ticking; previous/next/stop enabled |
| Paused | play icon = play; progress frozen; all transport enabled (next/previous stay paused) |
| Stopped (queue may still hold items) | title "Stopped"; progress 00:00 / 00:00; play **enabled** (restarts the current item); previous/next/stop disabled; seek disabled |
| Offline | banner up; every control disabled (stale data stays visible); WS reconnect restores without relaunch |
| Sync error | error strip on top of the stale mirror; controls stay enabled (REST may still work — R-02) |
| Artwork 404 / absent | placeholder box, everything else as normal |
| No item (stopped, empty queue) | title "Stopped", empty progress, artwork placeholder |

---

## Persistent notification (R-07)

Always present **while the app is connected** — the remote's shadow in
the shade / on the lock screen.

- **Style:** Android media style, channel "OwnTone Remote", transport
  category; `androidStopForegroundOnPause: false` so the `mediaPlayback`
  FGS (and with it the notification + media session) survives the server
  being paused or stopped (spike criterion 7: verified alive while
  paused + backgrounded).
- **Metadata** (mirrors `PlayerState` + now-playing item, updated on
  **every** controller emission):
  - large icon = current artwork (bitmap);
  - title = track title; subtext = artist; text = album;
  - duration + progress bar (1 s extrapolation ticker while the server
    plays — OwnTone sends no periodic events).
- **Controls:** play/pause toggle · next · previous → the same
  `PlayerController` methods as the screen (single path to the server).
  **While the server is `stop`ped the tile publishes play only, and the
  metadata row is replaced with a neutral "Stopped" row** (issue #83):
  OwnTone does not honour a skip from `stop` — measured `next` → 204 with
  the queue pointer frozen, `previous` → HTTP 500 — so offering them
  advertised a transport the server silently ignores, and keeping the
  track's metadata made the stopped tile look like a loaded, resumable
  card. `play` stays live: `PUT /api/player/play` restarts the queued
  item, matching NowPlaying's own stopped-state buttons (which render
  'Stopped' too). The row is *replaced, not blanked*: audio_service
  0.18.19 discards a null `MediaItem` before any platform call, so the
  app publishes a fresh neutral item (`id: 'owntone:stopped'`) — the only
  metadata-clear path the pinned plugin has. The art-less placeholder also
  nulls the service's large-icon bitmap at the plugin level
  (`AudioService.java:795-801`); whether SystemUI re-renders it is settled
  by the host capture, not by the app.
- **No duplicates (spike risk #4):** the notification is the FGS
  notification; WS reconnects, refetches and state changes **update it
  in place** — the app must never post a second notification (verify:
  exactly one notification record for the app's package after a
  reconnect). A process kill removes it (FGS lifecycle); relaunch
  restores it with the correct state in < ~4 s (spike: verified).
- **Booted while the server is paused/stopped:** the one-shot "wake"
  (report `playing: true` for one frame, then the real state) forces
  audio_service to create the FGS + notification at all (its documented
  constraint: creation only on a playing false→true transition).
- **Known limitations (recorded, not spec violations):**
  - Android 16 may not *render* a LOW-importance transport notification
    in the shade (spike Finding 7 — record exists, never drawn).
    Lock-screen / media-session controls are the reliable surface;
    shade rendering is best-effort.
  - audio_service 0.18.19 one-shot media-button dispatch per app process
    (Finding 5) — affects repeated notification-button presses;
    resolved or accepted in unit 003.

---

## Outputs / speakers (R-09)

Specified in unit 004. Reached from the now-playing "Playing via: …" line
(tappable, cast icon — the remote's current-speaker indicator, ReTune IA
per D6); the app bar stays as specified in unit 001/002.

### Layout (top → bottom, scrolls)

1. **App bar** — "Outputs", back.
2. **Offline banner** (app-wide) / **sync-error strip** (same as now
   playing).
3. **Output rows**, one per `GET /api/outputs` entry, server order. Each
   row: checkbox (selected state) · name · type string · lock marker if
   `has_password`/`needs_auth_key` · (selected rows only) numeric volume
   label · per-output volume slider (0–100). Unselected rows render no
   volume UI at all (issue #112, superseding #19's disabled-but-visible).

- **Type rendering:** the string as-is (`Chromecast`, `AirPlay 1`,
  `ALSA`, …). No icons, no parsing — unknown types are display-only text
  (docs/API.md).
- Rows carry a compound semantics label (`<name>, <type>,
  selected|not selected`, plus `, volume N` on selected rows only — issue
  #112) so UI checks can read them deterministically.

### Data

- `/api/outputs` → the row list. WS `outputs` (and `volume`) events and
  reconnects refetch the whole list (D2). No per-output polling.

### Actions → endpoints

| Control | Endpoint | Notes |
|---|---|---|
| Checkbox (enable/disable) | `PUT /api/outputs/set` | **one** call with the **full** selected-id list — never N per-output toggles |
| Checkbox (protected output, enabling) | PIN dialog → `PUT /api/outputs/{id}` `selected: true, pin: …` | `/set` has no pin param; wrong PIN = server 4xx surfaced, output stays disabled |
| Volume slider (release) | `PUT /api/player/volume?volume=N&output_id=…` | commit on release |

### Interaction design (decided in unit 004)

- **Enabling is unguarded (issue #112, user decision 2026-12-11 —
  supersedes the 2026-10-22 playing-guard decision):** while the server
  plays, enabling an output redirects/duplicates live audio onto it and
  the change applies immediately — no confirmation dialog, in any player
  state. Protected outputs still go through the PIN dialog (authentication,
  not a guard).
- **Conditional deselect (issue #20, OwnTone web-UI parity — its webplayer
  confirms nothing on output toggles):** deselecting one of **several**
  selected outputs is **silent** even while playing (audio continues on
  the rest). Deselecting the **only** selected output shows a confirm
  ("No outputs left selected — … the server has no audio output.
  Continue?") in any player state; on confirm the output is deactivated
  and, if a **fresh** player read says `play`, playback is stopped
  server-side (`PUT /api/player/stop` — not pause: a playing server with
  zero outputs burns the queue emitting nothing). Volume changes are never
  guarded (no audio redirect).
- **Optimistic updates with rollback** (same contract as now playing):
  the checkbox flips / volume label moves immediately; the confirming
  refetch reconciles; a failed call (5xx / network / 4xx) rolls back and
  shows a **snackbar** with the typed error.
- **Drag-state volume sliders** (spike Finding 14): while a finger is
  down, the slider + label follow the finger and ignore server updates;
  one REST call per release.
- **Empty set** is a legal selection (disables all outputs); the server's
  answer to `PUT /api/outputs/set` with `{"outputs": []}` is recorded in
  the unit's Result.

### States

| State | Rendering |
|---|---|
| First fetch | spinner (connected) / "Waiting for the server…" (not connected) |
| Loaded | rows, checkboxes enabled; selected rows carry the volume slider + label |
| Empty server | "No outputs on this server." |
| Offline | banner up; checkboxes + sliders disabled; stale rows stay visible |
| Sync error | error strip over the stale list; controls stay enabled (REST may still work — R-02) |

## Library browse (R-10)

Specified in unit 005a. Reached from the now-playing body's "Library" text
button, beside the "Playing via: …" line (unit 004/005a: a *second*
app-bar icon overflows the 360-logical-px viewport by 9px, so the entry
lives in the body; the row is always present so the entry exists even
with no outputs). All rows are disabled while offline, like the rest of
the app.

### Screens

One screen per list, all sharing `BrowseScreenScaffold` + `PagedBrowseList`
(app bar title + back, offline banner, paged body):

| Screen | Row fields (secondary) |
|---|---|
| Library home | Search / Playlists / Artists / Albums / Songs / Genres (section rows, chevron) |
| Playlists | `smart playlist` / `playlist` / `folder` · `N items` |
| Artists | `N albums · M tracks` |
| Albums | `artist · year` (each omitted when absent/0) |
| Songs (R-15) | `artist - album` · `M:SS` (two-line rows; alphabetical section headers per R-25, grouped by `title_sort`) |
| Genres | `N tracks · M albums` |
| Artist → albums | album fields (as Albums) |
| Genre → albums | album fields (as Albums) |
| Album → tracks | `M:SS` length (no track number — removed 2026-10-26; list order is the server's) |
| Playlist → tracks | artist · `M:SS` |

Rows carry a compound semantics label
(`<name>, <kind>, <fields>`) for deterministic UI checks.

### Data

| List | Endpoint |
|---|---|
| Playlists | `GET /api/library/playlists` |
| Playlist tracks | `GET /api/library/playlists/{id}/tracks` |
| Artists | `GET /api/library/artists` |
| Artist albums | `GET /api/library/artists/{id}/albums` |
| Albums | `GET /api/library/albums` |
| Album tracks | `GET /api/library/albums/{id}/tracks` |
| Genres | `GET /api/library/genres` (server ignores `offset`/`limit` — none sent) |
| Genre albums | `GET /api/search?type=albums&expression=genre%20is%20%22<name>%22` |
| Songs (R-15) | `GET /api/search?type=tracks&query=` (the empty query is the server's `title LIKE '%%'` branch — every track, `title_sort` order; `GET /api/library/tracks` has **no collection route** on this server — source + live 400, 2026-11-20) |

- **Pagination:** `offset`/`limit=50`; a scroll position within
  `300px` of the end fetches the next page; items de-duplicate on stable
  keys (id, or name for id-less genres); `total` is respected (no fetch
  past it). Proven on-device: genres 79/79 and artists 217/217 unique.
- **Genre expression encoding (unit 005a finding):** the expression
  `genre is "<name>"` (inner `"` escaped to `\"`) is percent-encoded with
  `Uri.encodeComponent` and embedded **in the request path**, not in
  `queryParameters` — dio 5.11 percent-encodes string query values with
  `Uri.encodeQueryComponent`, which would (a) double-encode an
  already-encoded value and (b) emit `+` for spaces instead of the
  spec'd `%20`. On-device wire proof: `R&B / Soul & Funk` →
  `expression=genre%20is%20%22R%26B%20%2F%20Soul%20%26%20Funk%22`, which the
  server decoded and matched (1 album). A bare `/api/search`
  `queryParameters` value with an unencoded `&` would have split the
  query — the regression the encoding table guards.
- **Invalidation:** WS `database`/`update` events refetch the open list;
  a transition back to `connected` refetches too (R-02).

### States (every list)

| State | Rendering |
|---|---|
| First fetch | skeleton rows |
| Empty | icon + one-liner ("No albums in Rock.", "This playlist is empty.", …) |
| Error | retry button (retries the first page) |
| Offline | banner up; stale rows stay; rows disabled; reconnect refetches |

## Queue (R-11)

Specified in unit 005b. Reached from the now-playing body's "Queue · N"
text button (beside "Library" — same viewport constraint as R-10 rules out
a third app-bar icon). `N` is the current queue size.

### Layout (top → bottom)

| Element | Detail |
|---|---|
| App bar | "Queue" + hide toggle (tooltip `Hide items played earlier` ↔ `Show items played earlier`, issue #23) + trailing clear icon (tooltip `Clear queue`) |
| Rows | title · `artist · album` · `M:SS` — server order, no sorting; no leading numbers (removed 2026-10-26) |
| Now-playing row | `primaryContainer` background + leading play icon when `QueueItem.id == PlayerState.itemId` (the queue-entry id, **not** `track_id` — verified live) |

The clear icon opens a confirm dialog ("Clear the queue?") — clearing is
destructive on the live library's real queue.

### Data

`GET /api/queue` → `{version, count, items[]}`. WS `queue` events refetch
(R-02); a reconnect refetches too. Rows are lazy-built from the full list
(185 items render fine).

The hide toggle (issue #23, OwnTone web-UI parity) is a **pure visibility
filter**: `visibleQueue` cuts everything before the now-playing entry
(anchor: the queue-entry id again), computed fresh on every build so a WS
`queue`/`player` event re-anchors the cut. Zero API calls, zero optimistic
removal — the queue mutation it once mimicked must never come back. The
state is session-only on `QueueController` (not persisted); an
unanchorable cut (no current item) shows everything.

### Actions → endpoints

| Action | Call | Safety |
|---|---|---|
| Row tap (advance to this) | `PUT /api/player/play?item_id=<entry id>` — in-place queue-skip, queue content untouched (issue #21, the web UI's own row click; **never** the add-with-clear path) | **supervised** — audible |
| Clear | `PUT /api/queue/clear` (optimistic empty; pre-clear list restored + typed error on failure) | safe while paused/stopped |
| Hide toggle | **none — pure view filter** (issue #23) | always safe, works offline |

Play actions from the browse rows use the same single add call (unit 005b);
`library:artist:<id>` and `library:album:<id>` uris expand server-side
(verified: artist → 11 tracks, album → 3).

### States

Skeleton on first fetch; "The queue is empty." when empty; sync-error strip
keeps stale rows (`Sync failed — showing last known state.`); offline →
banner "Server unreachable — retrying. Queue disabled." with rows cleared
and actions disabled until reconnect.

## Rating (R-12)

Specified + shipped in unit 006. The one approved library mutation
(AGENTS.md §4) — every on-device rating write happens inside a supervised
window with the original value recorded and restored.

### Where stars appear

| Surface | Control |
|---|---|
| Album / playlist track rows | compact stars (trailing, before the length) — row tap stays play, stars own their taps |
| Now playing | stars on their own row, centered, below the Artist · Album line (hidden when stopped) — issue #25 |
| Queue rows | none — queue items carry no rating; the control follows the *track* |

### Mapping (lossy by design — `lib/src/library/rating.dart`)

Server stores 0–100; the UI is a 5-star control.

- **Write:** tap star *n* → `rating = n × 20` (canonical
  0/20/40/60/80/100); re-tapping the set star clears to 0 — the only UI
  path to 0, so all six values are reachable.
- **Read (display):** floor — `n = rating ~/ 20` (19 → 0, 20 → 1, 21 → 1,
  39 → 1, 40 → 2, 99 → 4, 100 → 5; null/unrated → 0; clamped to 0–100).
  Floor keeps the write steps and the display thresholds identical: a
  value the app wrote reads back the same.

### Data & actions

| | |
|---|---|
| Track rows' rating | the `rating` field on the browse endpoints' track objects |
| Now-playing rating | `GET /api/queue?id=now_playing` → `track_id` → `GET /api/library/tracks/{id}` (queue items carry no rating) |
| Set | `PUT /api/library/tracks/{id}?rating=N` → 204 — **SUPERVISED** (library mutation) |
| Refresh | WS `database` event: `BrowseScreenScaffold` reloads the visible list; `RatingController` refetches the now-playing track |

### Interaction design (decided in unit 006)

- **Optimistic:** the star widget shows the new value immediately; a
  failed PUT rolls back and shows the typed error in a snackbar
  (`Rating failed — server answered HTTP N.`). The confirmed value
  arrives via the `database`-event reload (rows) or the controller's
  confirming GET (now playing).
- Offline: stars render inert (no PUT goes out), like every other control.

---

## Search (R-13)

Specified in unit 007. Reached from the library home's **Search** section
row (top of the menu) — not from the now-playing app bar: a second
app-bar action overflows the 360-logical-px viewport (unit 004 finding).

One text field + the results as **groups, ordered Tracks → Artists →
Albums → Playlists**. The empty query never queries the server (idle
hint); groups that answer with nothing are hidden (the results stay
compact — a query with no playlists shows three groups, not an empty
fourth). Each group header carries the server total (`Tracks · 466`) for
deterministic evidence + dedupe sanity.

### Rows — reuse, never re-implement

Every group renders through the **same row widgets as the browse
screens** (`browse_rows.dart`), so visuals and semantics labels cannot
drift between the two surfaces:

| Group | Row | Row-tap action |
|---|---|---|
| Tracks | `TrackRow` (artist shown; stars per R-12) | play the track (`library:track:<id>`) |
| Artists | `ArtistRow` | **open the artist's albums** (existing screen) |
| Albums | `AlbumRow` | **open the album's tracks** (existing screen) |
| Playlists | `PlaylistRow` | **open the playlist's tracks** (existing screen) |

Collection rows keep their trailing play button (same `clear=true&
playback=start` add as the browse lists — supervised to press).
Semantics labels match the browse rows exactly:
`<title>, <artist>, M:SS, N stars` — **no leading track number, no
`track N` in any label** (unit 006 follow-up rule).

### Query & data

| | |
|---|---|
| Endpoint | `GET /api/search?type=<t>&query=<q>&offset=<o>&limit=<l>` — one request **per group type** (the server answers one `paging` object per requested type; `offset`/`limit` apply per group — verified live 2026-10-26) |
| Page size | 25 per group; a per-group **Load more** button appends the next slice and disappears when `items.length ≥ total` |
| Query encoding | `Uri.encodeComponent`, embedded in the request path — same dio trap as the genre expression (unit 005a C4): `queryParameters` would write `+` for spaces, which the server does not decode |
| Debounce | 300 ms of quiescence per burst of keystrokes |
| Dedup | per-group stable keys (track/album/artist/playlist id) via `PagedList` — a library shift mid-page never duplicates a row |
| Invalidation | WS `database`/`update` reload the current results; reconnect refetches (started lists) or starts (lists searched while offline) |

### States (the R-13 acceptance rows)

| State | Rendering | Proof of distinction |
|---|---|---|
| Empty query (never searched) | search icon + "Type to search the library." | **zero** `/api/search` requests on the wire |
| Query in flight | skeleton rows | — |
| Every group empty | icon + `No results for "<query>".` | distinct key `search-no-results`; never the idle hint, never an empty list |
| Every group's first page failed | "Could not load search results." + message + Retry | a failure never reads as "no results" |
| One group's page failed | its rows stay + `Load failed — <msg>` + per-group Retry | other groups unaffected |
| Offline | banner up; rows inert; searched-while-offline shows "Waiting for the server…" | reconnect starts/refetches |

## Settings (R-01, R-14)

Server configuration specified in unit 001; the **rocker step** row and
the **About** entry added in unit 008. Reached from the now-playing app
bar (gear, tooltip `Server settings`); the same screen *is* the launch
screen while idle (then titled `Connect`, no back/cancel).

### Layout (top → bottom, scrolls)

| Element | Detail |
|---|---|
| **Discovery (primary, #62)** | radar icon + `Find your OwnTone server` + explainer · leading `Scan for servers` button (`Scanning…` while in flight) · scan panel below it: loading `Searching the local network…` → hit rows (name + `host:port`, one tap = pre-fill + R-01 connect) / `No OwnTone server found on this network…` + `Scan again` / error + `Try again` (12 s ceiling). Auto-starts on first display with no saved config; a configured visit stays quiet until the button is tapped |
| **Advanced** (manual fallback) | `ExpansionTile` `Advanced` / `Enter the server address yourself` — collapsed by default, so `Host` / `JSON port` + `Connect` are absent until tapped (same R-01 fields, validators and connect path). Always visible in every scan state |
| **Disconnect** | `TextButton` below the Advanced tile, rendered only while connected — outside the tile, so it never hides behind the collapsed state |
| **Volume rocker step** | label + helper `Server volume change per press (1–10), while the app is open.` · `−` button (tooltip `Decrease rocker step`, disabled at 1) · value `1–10` · `+` button (tooltip `Increase rocker step`, disabled at 10) |
| **About** | list row `About` / `App and server versions`, chevron → pushes the [About](#about-r-14) screen |

### Rocker-step behaviour (R-14; invariants from R-06/D20)

- Value **1–10, default 5**, persisted (`SettingsStore`, key
  `rocker.step`); clamped on read *and* write — an out-of-range stored
  value can never reach the server as a bigger step.
- **Applies to the next keypress — no restart**: the mirror handler
  reads the store at keypress time (SharedPreferences is an in-memory
  cache). Per-press effect: `raise → +step`, `lower → −step` via
  `PUT /api/player/volume?step=`.
- **Foreground-only** (D20, mechanism reworked by #84): rocker → server
  volume happens only while the app is foregrounded, and only through the
  Activity key path (`MainActivity.onKeyDown` → `owntone_remote/volume_keys`
  → `MirrorAudioHandler.handleVolumeKey`). The session is `fixed` in **every**
  app state, so it never receives a volume key; backgrounded, the handler's
  volume paths stay inert — at any step.

### States

Scan panel: loading → hits / not-found / error (each with its own retry);
the Advanced tile stays reachable in all of them, so discovery can never
block the manual path (#62). Inside Advanced, the server fields behave as
unit 001 (validation `Required` / `1–65535`); step row
always available (offline too — it only writes local prefs); About row
always available (About handles offline itself).

## About (R-14)

Specified + shipped in unit 008. Read-only; no controls beyond the
re-fetch tap.

### Layout

| Element | Source |
|---|---|
| App icon + `OwnTone Remote` + version | **compile-time consts** (`core/app_info.dart`; `package_info_plus` deliberately not used — a test asserts the version mirrors `pubspec.yaml`) |
| `Server version` → `OwnTone <version>` | `GET /api/config` → `version`; **tapping the row re-fetches** |
| `Build options` → comma-joined list | `GET /api/config` → `buildoptions` |

### States

| State | Rendering |
|---|---|
| Loading (first fetch / re-fetch) | spinner in place of the rows |
| Loaded | the two rows above, live values |
| Unreachable (never connected, offline, or failed re-fetch) | wifi-off icon + `Could not reach the server.` + **Retry** — stale values are never presented as current |
