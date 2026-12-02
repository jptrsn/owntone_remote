import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:logger/logger.dart';

import '../api/owntone_api.dart';
import '../connection/connection_controller.dart';
import '../library/paged_list.dart' show describePagedFetchError;
import 'queue_item.dart';

/// The queue slice (R-11, unit 005b): the full `GET /api/queue` list, kept
/// current by WS `queue` events and reconnects (R-02), with the two user
/// actions — clear and play.
///
/// Same slice contract as OutputsController (unit 004): refetch on the
/// relevant WS event, refetch on reconnect, typed action errors for the
/// snackbar — PLUS (PR #67) an awaiter hand-off layer here that
/// Player/Outputs intentionally do not have: [_refresh] coalesces onto the
/// actual in-flight fetch so `await _refresh()` guarantees a settled
/// slice (addUris' cold-start guard depends on it). Do not "tidy" the
/// three controllers back to one shared shape.
class QueueController extends ChangeNotifier {
  QueueController({required ConnectionController connection})
    : _conn = connection,
      _logger = Logger(printer: PrettyPrinter(methodCount: 0));

  final ConnectionController _conn;
  final Logger _logger;

  StreamSubscription<List<String>>? _eventsSub;
  StreamSubscription<void>? _refetchSub;
  ConnectionPhase? _lastPhase;
  bool _initialized = false;
  bool _disposed = false;

  List<QueueItem> _queue = const [];
  bool _hasLoaded = false;
  String? _syncError;
  String? _actionError;
  int _actionErrorSeq = 0;

  List<QueueItem> get queue => _queue;

  /// Issue #23 (OwnTone web-UI parity): "hide items played earlier" is a
  /// PURE visibility toggle — flipping it must never touch the server
  /// (no API call, no optimistic removal; the screen filters the list it
  /// already has via [visibleQueue]). Session state on purpose: the cut is
  /// a viewing preference, not a server fact, and losing it on app restart
  /// is acceptable (the minimal choice — no persistence layer involved).
  bool _hidePlayedItems = false;

  bool get hidePlayedItems => _hidePlayedItems;

  set hidePlayedItems(bool value) {
    if (_hidePlayedItems == value) return;
    _hidePlayedItems = value;
    if (!_disposed) notifyListeners();
  }

  /// True once the first fetch succeeded (distinguishes "loading" from an
  /// empty queue).
  bool get hasLoaded => _hasLoaded;

  /// Last refetch failure (transient; cleared by the next success).
  String? get syncError => _syncError;

  /// Last failed user action (optimistic rollback + snackbar).
  String? get actionError => _actionError;
  int get actionErrorSeq => _actionErrorSeq;

  /// Wires the controller to the connection and fetches the first slice if
  /// the connection is already up. Idempotent.
  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    _lastPhase = _conn.phase;
    _conn.addListener(_onConnectionChanged);
    _eventsSub = _conn.events.listen(_onWsEvents);
    _refetchSub = _conn.refetchAll.listen((_) => unawaited(_refresh()));
    if (_conn.isConnected) unawaited(_refresh());
  }

  void _onConnectionChanged() {
    final phase = _conn.phase;
    final prev = _lastPhase;
    _lastPhase = phase;
    if (phase == ConnectionPhase.connected &&
        prev != ConnectionPhase.connected) {
      unawaited(_refresh());
    }
  }

  /// R-02: a `queue` event is a queue mutation (add/remove/clear/move —
  /// from any client, web UI included) → full refetch. Player-only events
  /// (next/previous) leave the list unchanged; the highlight follows the
  /// player state via PlayerController.
  void _onWsEvents(List<String> events) {
    if (!events.contains('queue')) return;
    if (!_conn.isConnected) return;
    unawaited(_refresh());
  }

  /// Manual refetch (the error-state retry button).
  Future<void> refresh() => _refresh();

  /// Single-flight: at most one `GET /api/queue` per controller at a time
  /// (unit 011). Events arriving during a fetch set [_pendingRefresh] and
  /// are answered by a trailing fetch after it — NOT skipped (R-11 says
  /// the list must match the server as of the *last* event) and NOT
  /// fetched concurrently (overlapping responses land out of order and an
  /// older one clobbers the newer list — the stale queue chip unit 009
  /// observed under server churn). Do not collapse this into a bare
  /// `await api.getQueue()`.
  bool _refreshing = false;
  bool _pendingRefresh = false;
  Future<void>? _inFlight;

  Future<void> _refresh() {
    final running = _inFlight;
    if (_refreshing && running != null) {
      // Coalesce onto the ACTUAL fetch (awaiting this must wait for the
      // list, not return while the in-flight GET lands — addUris' cold-
      // start guard depends on it), while still booking the trailing
      // re-read (unit-011).
      _pendingRefresh = true;
      return running;
    }
    final f = _doRefresh();
    _inFlight = f;
    unawaited(
      f.whenComplete(() {
        // Round-2 review minor: never null a SUCCESSOR's slot (a
        // coalescer can register between body-completion and this queued
        // callback).
        if (identical(_inFlight, f)) _inFlight = null;
      }),
    );
    return f;
  }

  Future<void> _doRefresh() async {
    if (_refreshing) {
      _pendingRefresh = true;
      return;
    }
    _refreshing = true;
    try {
      do {
        _pendingRefresh = false;
        final api = _conn.api;
        if (api == null) break;
        try {
          _queue = await api.getQueue();
          _hasLoaded = true;
          _syncError = null;
        } catch (e) {
          _logger.e('queue refetch failed', error: e);
          // First fetch failed: a typed message for the error state;
          // later failures keep the stale list and show a strip instead.
          _syncError = !_hasLoaded
              ? describePagedFetchError(e)
              : 'Sync failed — showing last known state.';
        }
        if (_disposed) break;
        notifyListeners();
      } while (_pendingRefresh);
    } finally {
      _refreshing = false;
    }
  }

  // -- user actions (R-11, unit 005b) ---------------------------------------

  /// `PUT /api/queue/clear` with an optimistic empty list: the rows vanish
  /// immediately; on failure the pre-clear list is restored and the typed
  /// error is surfaced for a snackbar.
  Future<bool> clear() => _action(
    'Clear queue',
    (api) => api.clearQueue(),
    optimistic: (_) => const [],
  );

  /// Queue play (docs/API.md): one `POST /api/queue/items/add` with
  /// `clear=true&playback=start` — the single call that both replaces the
  /// queue and makes the server play. **Supervised**: only reachable from a
  /// user tap on this server (real speakers). Browse/search "play this"
  /// taps use this (replace is correct there); an already-queued row must
  /// use [skipToQueueItem] instead — issue #21.
  Future<bool> playUris(List<String> uris) => _action(
    'Play',
    (api) => api.playUris(uris, clear: true, startPlayback: true),
  );

  /// R-19 (issue #41) — Play Next / Add to Up Next: `POST
  /// /api/queue/items/add` **without `clear`**, `playback=add` — the queue
  /// is edited, playback is NOT touched (safe while paused; the
  /// clear+start [playUris] above is the replace-and-play sibling, keep
  /// the two distinct). [ahead] inserts at `position=0` (Play Next, the
  /// orchestrator-frozen contract); the tail case (Add to Up Next) pins
  /// `position` to the current queue length — an omitted position would
  /// land at a RANDOM slot while the server's shuffle mode is on
  /// (live-verified 2026-11-20, see OwntoneApi.addUris). No optimistic
  /// edit: the server's `queue` WS event + the [_action] trailing refresh
  /// land the post-commit list (unit-011 single-flight).
  Future<bool> addUris(List<String> uris, {bool ahead = false}) async {
    if (!ahead && !_hasLoaded) {
      // PR #58 retroactive review minor: the tail pins _queue.length —
      // cold-start/reconnect before the first GET /api/queue lands would
      // pin position=0 and silently place "Add to Up Next" at the HEAD of
      // a non-empty server queue. Omitting position is no fallback either
      // (server-random slot while shuffle is on — live-verified).
      await _refresh();
      if (!_hasLoaded) {
        // Round-2 review minor: a FAILED cold refresh must not degrade to
        // the head-insert the veto exists to prevent — refuse the action
        // (same error-surfacing convention as _action's catch).
        _logger.w('addUris aborted: queue never loaded (cold refresh failed)');
        _actionError = 'Add to Up Next failed — queue not loaded.';
        _actionErrorSeq++;
        if (!_disposed) notifyListeners();
        return false;
      }
    }
    return _action(
      ahead ? 'Play next' : 'Add to Up Next',
      (api) => api.addUris(uris, position: ahead ? 0 : _queue.length),
    );
  }

  /// R-19 (issue #41, amended by issue #103 2026-12-01) — Shuffle: enqueue
  /// the WHOLE set with ONE server-side call —
  /// `POST /api/queue/items/add?uris=<container>&clear=true&shuffle=true&playback=start`
  /// — the server expands the container (playlist/album/artist uri, official
  /// json-api docs) and activates its shuffle mode in the same request. The
  /// retired client-side path (`playUrisShuffled`: unbounded `limit=-1`
  /// track fetch + in-app shuffle + one giant comma-joined add) trickled the
  /// queue in per item and baked a random order into the queue the user
  /// could not undo; with the server expanding, the queue keeps playlist
  /// order and the Now Playing shuffle toggle behaves like the web UI's
  /// (toggle off → ordered replay). Documented consequence of the amendment:
  /// the add-time `shuffle` is the GLOBAL mode setter, so after Shuffle the
  /// server's shuffle mode stays ON (visible on the Now Playing toggle)
  /// until the user turns it off. Verbatim [_action] participation
  /// (unit-011 single-flight + trailing refresh — no second refresh path).
  /// **Supervised** (play-class — starts audio on real speakers), reachable
  /// only from a user tap.
  Future<bool> shufflePlay(String containerUri) => _action(
    'Shuffle play',
    (api) => api.playUris(
      [containerUri],
      clear: true,
      startPlayback: true,
      shuffle: true,
    ),
  );

  /// Tapping a queued row advances the queue IN PLACE (issue #21, R-11,
  /// OwnTone web-UI parity): the queue content is unchanged and the tapped
  /// entry simply becomes the current track — `PUT
  /// /api/player/play?item_id=…` (keyed on the queue-entry id), the web
  /// UI's own row click read from the served webplayer JS on 2026-11-19.
  /// **Must never route through
  /// [playUris]**: that add call carries `clear=true` and REPLACES the
  /// queue — the exact defect this replaced. No optimistic edit: the entry
  /// becoming current fires `player` + `queue` WS events (PlayerController
  /// moves the highlight, [_onWsEvents] refetches); the [_action] trailing
  /// refresh covers the no-event case. **Supervised** (starts audio — real
  /// speakers), reachable only from a user row tap.
  Future<bool> skipToQueueItem(QueueItem item) =>
      _action('Skip to track', (api) => api.skipToQueueItem(item.id));

  /// R-23 (issue #46) — drag reorder: `PUT /api/queue/items/{id}
  /// ?new_position=N` (docs/API.md:94) with an optimistic reorder.
  /// [newIndex] is the **absolute** destination in the FULL queue — the
  /// screen maps drop indices through the hide-cut with
  /// [queueMoveNewPosition]. The server MOVE is remove + insert-at-N (the
  /// entry ends up AT N) — the optimistic move below mirrors that exactly;
  /// a swap would diverge from the server the moment the trailing refresh
  /// lands. Verbatim [_action] participation (rollback + typed snackbar +
  /// trailing post-commit refresh) — do NOT add a second refresh path
  /// (unit-011 stale-clobber warnings above). Queue edit without
  /// `playback=start`: safe unattended while paused.
  Future<bool> moveItem(QueueItem item, int newIndex) => _action(
    'Move',
    (api) => api.moveQueueItem(item.id, newIndex),
    optimistic: (before) {
      final from = before.indexWhere((e) => e.id == item.id);
      if (from == -1) return before;
      final to = newIndex.clamp(0, before.length - 1);
      if (to == from) return before;
      final list = List<QueueItem>.of(before)..removeAt(from);
      list.insert(to, item);
      return list;
    },
  );

  /// R-24 (issue #47) — per-row Remove: `DELETE /api/queue/items/{id}`
  /// (docs/API.md:95, 204) with an optimistic splice, verbatim [_action]
  /// participation (rollback + typed snackbar + trailing post-commit
  /// refresh) — do NOT add a second refresh path (unit-011 stale-clobber
  /// warnings above; same contract as [moveItem]). Keyed on the entry
  /// **id**, never an index: the hide-cut can shift indices between the
  /// row build and the tap, it cannot shift ids. Queue edit WITHOUT
  /// `playback=start`: safe unattended while paused. The now-playing entry
  /// is excluded client-side (the row exposes no menu — R-24; the server
  /// would accept the DELETE, deliberately unprobed on the shared
  /// fixture).
  Future<bool> removeItem(QueueItem item) => _action(
    'Remove',
    (api) => api.deleteQueueItem(item.id),
    optimistic: (before) => [
      for (final e in before)
        if (e.id != item.id) e,
    ],
  );

  /// R-24 (issue #47) — per-row Play Next: insert a COPY of [item] just
  /// after the current entry — `POST /api/queue/items/add` with `uris` =
  /// the row's uri and `position` = current + 1 — via the #41 [addUris]
  /// position variant (one add method, no duplication; **no `clear`**,
  /// `playback=add` — playback untouched, safe while paused).
  /// [position] comes from the
  /// screen's [queuePlayNextPosition] at tap time (the screen owns
  /// `PlayerState.itemId`, same split as [moveItem]'s absolute index).
  /// **Insert-COPY is the CHOSEN semantics** (orchestrator-frozen): the
  /// original row stays put and the track plays twice — ReTune's safe
  /// default. Move-semantics (remove+insert) was NOT chosen: a queued row
  /// is a library reference the user may have re-ordered deliberately,
  /// and a compound remove+insert can half-fail (item gone, copy not in).
  /// No optimistic edit (mirrors [addUris]): the server's `queue` WS
  /// event + the [_action] trailing refresh land the post-commit list
  /// (unit-011 single-flight — no hand-rolled refresh).
  Future<bool> playNext(QueueItem item, {required int position}) => _action(
    'Play next',
    (api) => api.addUris([item.uri], position: position),
  );

  Future<bool> _action(
    String label,
    Future<void> Function(OwntoneApi) fn, {
    List<QueueItem> Function(List<QueueItem>)? optimistic,
  }) async {
    final api = _conn.api;
    if (api == null || !_conn.isConnected) return false;
    final before = _queue;
    if (optimistic != null) {
      _queue = optimistic(before);
      if (!_disposed) notifyListeners();
    }
    try {
      await fn(api);
      _actionError = null;
    } catch (e) {
      _logger.e('$label failed', error: e);
      _queue = before;
      _actionError = _describeActionError(label, e);
      _actionErrorSeq++;
      if (!_disposed) notifyListeners();
      return false;
    }
    // The action's own WS `queue` event usually starts a refresh before we
    // get here, and the guard would coalesce this await onto that
    // pre-commit fetch. Demand the trailing fetch instead: a resolved
    // _action always re-reads post-commit state (PR #4 review).
    _pendingRefresh = true;
    await _refresh();
    return true;
  }

  /// A readable, typed message for a failed action (the snackbar text).
  String _describeActionError(String label, Object e) {
    if (e is DioException) {
      final status = e.response?.statusCode;
      if (status != null) {
        return '$label failed — server answered HTTP $status.';
      }
      return '$label failed — could not reach the server.';
    }
    return '$label failed: $e';
  }

  @override
  void dispose() {
    _disposed = true;
    _conn.removeListener(_onConnectionChanged);
    _eventsSub?.cancel();
    _refetchSub?.cancel();
    super.dispose();
  }
}

/// The R-11 highlight, pure: the queue row that is currently playing.
/// `PlayerState.itemId` is the queue-entry `id` (verified live 2026-10-23:
/// item_id 196174 = entry id, whose track_id is 1195), so the comparison is
/// against [QueueItem.id] — not `trackId`.
QueueItem? findNowPlaying(List<QueueItem> queue, int? itemId) {
  final i = indexOfNowPlaying(queue, itemId);
  return i == null ? null : queue[i];
}

/// Index of the now-playing entry (same entry-id match as [findNowPlaying]),
/// or null when there is no current item or it is not in [queue]. The anchor
/// of the issue #23 hide-cut, pure.
int? indexOfNowPlaying(List<QueueItem> queue, int? itemId) {
  if (itemId == null) return null;
  final id = itemId.toString();
  for (var i = 0; i < queue.length; i++) {
    if (queue[i].id == id) return i;
  }
  return null;
}

/// The hide-cut start (issue #23 + R-23, pure): 0 = no cut. [visibleQueue]
/// and [queueMoveNewPosition] share this ONE definition — a drop mapping
/// that disagreed with the rendered cut would move the WRONG entry.
int _hideCutStart(
  List<QueueItem> queue,
  int? itemId, {
  required bool hidePlayed,
}) {
  if (!hidePlayed) return 0;
  final index = indexOfNowPlaying(queue, itemId);
  if (index == null || index == 0) return 0;
  return index;
}

/// The queue as displayed (issue #23, pure view-model filter — the ONLY
/// thing the hide toggle does): with [hidePlayed] on, everything before the
/// now-playing entry is cut; the list is NOT mutated in any way. Unanchorable
/// cuts (no current item, or the current item not in the list) show
/// everything — hiding without an anchor would hide arbitrary rows. The cut
/// is computed from the CURRENT list + itemId on every build, so a WS
/// `queue`/`player` event that moves the current track re-anchors it.
List<QueueItem> visibleQueue(
  List<QueueItem> queue,
  int? itemId, {
  required bool hidePlayed,
}) {
  final cut = _hideCutStart(queue, itemId, hidePlayed: hidePlayed);
  if (cut == 0) return queue;
  return queue.sublist(cut);
}

/// R-24 (issue #47), pure: the `position` for a queue-row Play Next —
/// `POST /api/queue/items/add?uris=…&position=<current+1>`: the copy
/// becomes the next item to play, whatever the server's shuffle mode does
/// with the rest (position in range IS honoured with shuffle on —
/// live-verified 2026-11-20, unlike an omitted/out-of-range position).
/// No current entry (stopped, or an itemId the list does not hold — e.g.
/// a mid-refetch stale highlight) → 0: with nothing playing, "play next"
/// means the head of the queue (minimal interpretation, ASSUMPTIONS).
/// Shares [indexOfNowPlaying] with the highlight and the hide-cut — one
/// definition of "current" for all three.
int queuePlayNextPosition(List<QueueItem> queue, int? itemId) =>
    (indexOfNowPlaying(queue, itemId) ?? -1) + 1;

/// R-23 (issue #46), pure: maps a drop on the [visibleQueue] window to the
/// absolute `new_position` for `PUT /api/queue/items/{id}` (docs/API.md:94 —
/// the entry ENDS UP at that index). `ReorderableListView`'s `onReorderItem`
/// delivers `(oldIndex, newIndex)` already adjusted for the removed item
/// (Flutter 3.41+ convention — `newIndex` IS the post-removal insert index;
/// do NOT re-decrement it for `oldIndex < newIndex`, that was the OLD
/// `onReorder` contract and double-shifting would land every downward drag
/// one slot short of what the user dropped). The indices are DISPLAY
/// coordinates: under the hide-cut the window starts at the now-playing
/// anchor, so each needs the cut offset added to become a server position.
/// Returns null for indices that cannot address the visible window (a
/// stale-callback defence — the drop then no-ops and the post-commit
/// refresh reconciles).
int? queueMoveNewPosition(
  List<QueueItem> queue,
  int? itemId, {
  required bool hidePlayed,
  required int displayFromIndex,
  required int displayToIndex,
}) {
  final cut = _hideCutStart(queue, itemId, hidePlayed: hidePlayed);
  final visibleLength = queue.length - cut;
  if (displayFromIndex < 0 || displayFromIndex >= visibleLength) return null;
  if (displayToIndex < 0 || displayToIndex >= visibleLength) return null;
  return cut + displayToIndex;
}
