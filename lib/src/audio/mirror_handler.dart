import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/services.dart';
import 'package:logger/logger.dart';

import '../core/artwork_probe.dart';
import '../player/player_controller.dart';
import '../player/player_state.dart';
import '../settings/settings_store.dart';

// -- pure notification mapping (R-07) ---------------------------------------
//
// Kept as free functions so the metadata/controls mapping is unit-testable
// without an audio_service platform (test/notification_mapping_test.dart).

/// The media-item mirror of the now-playing queue item (R-07: title,
/// artist, album, artwork, duration). Null when there is no item to show.
///
/// [hideArtwork] drops `artUri` from the published item — the caller
/// (MirrorAudioHandler._sync) sets it after [ArtworkProbe] confirmed the
/// artwork URL answers 204 (R-03 unit 010: audio_service's
/// flutter_cache_manager fetch of a 204 `artUri` logs `Invalid statusCode:
/// 204` per artwork-less item; not publishing the URL removes the fetch).
/// Default `false` keeps the pure mapping (and its tests) unchanged.
MediaItem? mediaItemFor({
  required NowPlayingItem? item,
  required PlayerState? p,
  bool hideArtwork = false,
}) {
  if (item == null) return null;
  return MediaItem(
    id: item.uri ?? 'owntone:${item.id ?? 'now_playing'}',
    title: item.title ?? 'Unknown title',
    artist: item.artist ?? 'Unknown artist',
    album: item.album,
    artUri: hideArtwork ? null : item.artworkUrl,
    duration: item.lengthMs != null
        ? Duration(milliseconds: item.lengthMs!)
        : null,
  );
}

/// The row published while the server is `stop`ped (issue #83, PR #87
/// review): replaces the previous track's metadata on the tile with a
/// neutral stopped row, matching what the in-app screens render
/// (`now_playing_screen.dart` shows 'Stopped').
///
/// Publishing this instead of `null` is the only metadata-clear path the
/// pinned audio_service 0.18.19 has: `_observeMediaItem` discards a null
/// before any platform call (`lib/audio_service.dart:1029-1033`), so
/// `mediaItem.add(null)` never reaches `MediaSessionCompat` and the shade
/// would keep the last track's title/artist/album. A fresh non-null item
/// does reach `setMetadata`; the Java builder is rebuilt per notify, so the
/// null artist/album/duration blank those lines, and the art-less publish
/// also nulls the service's `artBitmap` (`AudioService.java:795-801`),
/// clearing the large icon — whether SystemUI re-renders it is the device
/// question the host row answers.
MediaItem stoppedMediaItem() =>
    const MediaItem(id: 'owntone:stopped', title: 'Stopped');

/// Same now-playing item across a refetch: `PlayerController` replaces
/// `_nowPlaying` with a fresh instance on every `GET /api/queue`
/// (id=now_playing), so [identical] cannot be used across an await —
/// compare the stable identity fields instead.
bool _sameNowPlaying(NowPlayingItem? a, NowPlayingItem? b) =>
    a != null &&
    b != null &&
    a.id == b.id &&
    a.uri == b.uri &&
    a.title == b.title &&
    a.lengthMs == b.lengthMs &&
    a.artworkUrl == b.artworkUrl;

/// Transport controls for the notification / lockscreen (SCREENS.md:
/// play/pause · next · previous — the v1 notification has no stop or mode
/// controls).
///
/// Issue #83: a **stopped** server publishes `play` only. OwnTone does not
/// honour a skip while stopped — measured on the Pixel 6 host pass, `PUT
/// /api/player/next` answered 204 with the queue pointer frozen (a silent
/// no-op) and `previous` answered HTTP 500 — so exposing them made the tile
/// advertise a transport the server cannot service: taps looked accepted and
/// did nothing visible (the 500 surfaces only as an in-app snackbar, which
/// the shade cannot show). `play` *is* honoured from `stop` — the current
/// item stays queued and `PUT /api/player/play` restarts it — which is also
/// why NowPlaying keeps its play button live while stopped
/// (`now_playing_screen.dart`) and disables previous/next there. Do not
/// "unify" the stopped branch with the paused one: the tile mirrors what the
/// server acts on, not what the queue contains.
List<MediaControl> controlsFor(PlayerState p) {
  if (p.isStopped) return const [MediaControl.play];
  return p.isPlaying
      ? [
          MediaControl.pause,
          MediaControl.skipToNext,
          MediaControl.skipToPrevious,
        ]
      : [
          MediaControl.play,
          MediaControl.skipToNext,
          MediaControl.skipToPrevious,
        ];
}

/// The rocker step for a volume direction (R-06, unit 003): `null` means no
/// volume change — `same` is Android's key-release / end-of-sequence marker,
/// not a change (spike Finding 10: mapping it to "lower" silently cancels
/// every press and makes the volume drift down).
int? rockerStepFor(AndroidVolumeDirection direction, {required int step}) {
  if (direction == AndroidVolumeDirection.raise) return step;
  if (direction == AndroidVolumeDirection.lower) return -step;
  return null;
}

/// The AOSP volume-key direction names the Kotlin hook forwards on the
/// `owntone_remote/volume_keys` channel (issue #84). `null` for anything
/// else — an unrecognised name must never reach the server.
AndroidVolumeDirection? volumeDirectionForName(String name) => switch (name) {
  'raise' => AndroidVolumeDirection.raise,
  'lower' => AndroidVolumeDirection.lower,
  'same' => AndroidVolumeDirection.same,
  _ => null,
};

// -- the session never advertises a volume control (D20/R-06; #84, then the
//    cast-UI follow-up) -----------------------------------------------
//
// The mirror publishes **no** `androidPlaybackInfo` value at all. The #84
// shape published `RemoteAndroidPlaybackInfo(volumeControlType: fixed)` in
// every app state on the belief that `fixed` hid the slider — but
// audio_service 0.18.19's Android side calls
// `MediaSessionCompat.setPlaybackToRemote(volumeProvider)` for *any* remote
// playback info, `fixed` included: the `else if (PLAYBACK_TYPE_REMOTE)`
// block of `AudioService.setPlaybackInfo` (AudioService.java:573-596)
// reaches that call for every volumeControlType. That call is
// exactly what makes SystemUI treat the session as a Cast-like remote device:
// the volume panel renders a device row with its own volume slider — which
// opens on any volume-change event, e.g. this app stepping the server volume
// from the Outputs slider — and the row stays while the app is backgrounded.
// The slider is inert (`fixed` keeps the system from moving it), which is
// precisely the reported symptom: a visible cast volume control that does
// nothing.
//
// Publishing nothing keeps the session *local* for its whole life: no device
// row, no slider, and Android never routes the hardware volume keys to the
// session in any app state. The rocker→server mapping stays app-local and
// foreground-only: the Activity's `onKeyDown` hook → the volume-key
// channel → [MirrorAudioHandler.handleVolumeKey]. The handler likewise
// does NOT override `androidSetRemoteVolume` / `androidAdjustRemoteVolume`:
// with no volume provider the platform has no path to those methods, and the
// inherited no-op defaults are the safe behaviour if a future audio_service
// version ever re-advertised a provider — a platform volume call must never
// move the server in any app state; only the in-app slider and the
// foreground key path may.

/// The #82 `click()` observability line (R-04/R-07): names the arriving
/// [MediaButton], whether the app is foregrounded, and the playing state the
/// session is currently mirroring. Kept a free function so the exact line
/// shape is unit-testable without an audio_service platform
/// (test/mirror_click_log_test.dart) — the handler just feeds it its own
/// values and passes it to the logger.
///
/// [mirroredPlaying] is deliberately named for the **mirrored** value rather
/// than "server": it is `playbackState`'s current value — the same one
/// [BaseAudioHandler.click] routes on, so the line can never disagree with
/// the routing decision — and during the one-shot `_wakeMediaSession` window
/// that value is the wake's synthetic `playing: true` for a server that is
/// actually paused. A `mirroredPlaying=true` line in a capture is therefore
/// NOT proof the server was playing; read the state from
/// `GET /api/player`, or check the line is not inside the wake window.
String clickLogMessage(
  MediaButton button, {
  required bool appForeground,
  bool? mirroredPlaying,
}) =>
    'click(${button.name}) appForeground=$appForeground '
    'mirroredPlaying=$mirroredPlaying';

/// The playback-state mirror. [positionMs] overrides the server progress
/// (the 1 s extrapolation ticker feeds it while the server plays).
PlaybackState playbackStateFor(PlayerState p, {int? positionMs}) =>
    PlaybackState(
      controls: controlsFor(p),
      processingState: AudioProcessingState.ready,
      playing: p.isPlaying,
      updatePosition: Duration(
        milliseconds: positionMs ?? p.itemProgressMs ?? 0,
      ),
      speed: 1.0,
    );

/// audio_service handler that *mirrors* the remote server instead of playing
/// local audio:
///
///  - `playbackState.playing` / `mediaItem` are pushed from
///    [PlayerController]. `androidPlaybackInfo` is deliberately never
///    published (see the note at the top of this file — any remote
///    playback info makes the platform mark the session as a remote /
///    Cast-like device and render the cast volume UI).
///  - Media-session commands (notification, lockscreen, hardware keys) are
///    forwarded to the server via [PlayerController].
///
/// Known audio_service constraint (verified in 0.18.19 source): the service
/// only starts the foreground service and creates the media notification on
/// a `playing` false→true transition (`AudioService.enterPlayingState`). A
/// remote mirror that boots while the server is paused would otherwise never
/// show a notification, so [start] performs a brief one-shot "wake": report
/// `playing: true` once (with the real metadata/controls), then the real
/// state. `androidStopForegroundOnPause: false` keeps the FGS up afterwards.
class MirrorAudioHandler extends BaseAudioHandler {
  MirrorAudioHandler(
    this._player, {
    required SettingsStore settings,
    Logger? logger,
  }) : _settings = settings,
       _logger = logger ?? Logger(printer: PrettyPrinter(methodCount: 0)),
       super();

  final PlayerController _player;
  final SettingsStore _settings;

  /// #82 observability: media-key arrivals are the one handler path with no
  /// observable trace (a genuine head-unit key otherwise disappears into
  /// [PlayerController]'s HTTP calls, and silently when the server is
  /// unreachable). Injectable so the mapping is unit-testable; same shape as
  /// [ConnectionController]'s.
  final Logger _logger;

  /// The rocker step (R-14): 1–10, default 5, from [SettingsStore], read
  /// **at keypress time** — a change in the Settings screen applies to the
  /// next press with no restart (SharedPreferences is an in-memory cache).
  int get rockerStep => _settings.rockerStep;
  Timer? _positionTicker;
  bool _started = false;
  bool _woken = false;

  /// D20: whether the app is foregrounded. Conservative default — a
  /// service-restarted process (no UI) is backgrounded until the first
  /// `AppLifecycleState.resumed`.
  ///
  /// Since issue #84 this gates the *foreground key path* only: the media
  /// session publishes no volume control in any state (no
  /// `androidPlaybackInfo` at all — see the note at the top of this file), so
  /// the session itself can never receive a volume key.
  bool _appForeground = false;

  /// Issue #108: whether the server is currently reachable. Defaults to
  /// `true` because audio init is gated on the first successful connection
  /// (`main.dart`), so a handler that exists is connected by construction;
  /// [setConnected] flips it on every later phase change.
  bool _connected = true;

  /// Pushed from main() on every app lifecycle transition.
  ///
  /// It used to re-publish the playback info so the session's volume-control
  /// type could follow the app (`absolute` ↔ `fixed`, the old D20 shape).
  /// No playback info is published at all now (see the note at the top of
  /// this file), so this gates the foreground key path: the Activity-side hook
  /// only forwards keys while the app is resumed, which is what keeps a
  /// backgrounded / screen-off / service-only app from touching the server
  /// volume at all (R-06).
  void setAppForeground(bool foreground) {
    final changed = _appForeground != foreground;
    _appForeground = foreground;
    if (changed && _volumeKeysStarted) {
      unawaited(_setPlatformForwarding(foreground));
    }
  }

  // -- issue #108: the honest-card lifecycle -------------------------------
  //
  // The tray must never hold a card whose transport taps cannot reach the
  // server. Two states violate that rule, with two different responses:
  //
  //  - **Disconnected**: the FGS, session and notification stay alive but
  //    every tap is swallowed by [PlayerController._action] — a rendered
  //    card with dead controls. Response: cancel the notification, suppress
  //    publishes (audio_service's `setState` re-posts the notification on
  //    every state message while the service thinks it is foreground, so a
  //    single publish would resurrect the card), and stop the position
  //    ticker (it would otherwise keep publishing `playing: true`).
  //  - **Idle-revoked** (Android 14+ stops the media FGS 600 s after the
  //    session leaves `play`): the card is already gone from every rendered
  //    surface, and the lingering detached record's controls still work
  //    (session alive, server reachable) — nothing to clear, and a
  //    watcher that tried was falsified on device: the platform's revoke
  //    re-enqueues the record (postTime = revoke moment, measured twice
  //    with the app silent), so no postTime-bound rule can identify one.
  //    Full record: `.ai-dlc/issue-108/plan.md`.
  //
  // Reconnection restores the card through the existing wake mechanism: a
  // `playing` false→true edge is the only thing that re-enters the
  // foreground (`AudioService.enterPlayingState`; `onStartCommand` merely
  // forwards media-button intents), and that edge also restarts Android's
  // 600 s engagement window. Because the Java-side `playing` field may still
  // be `true` when the disconnect happened (the server was playing when we
  // lost it), a true→true publish has no edge — hence the leading paused-
  // shaped reset below: reset the field, fire the edge, settle the mirror.
  // The reset and the wake are momentary mirrored-state lies (sub-frame,
  // platform-channel-internal, server untouched) — the same class of cost as
  // the boot wake's synthetic `playing: true`, documented in [_wakeMediaSession].

  /// Pushed from [ConnectionController] phase changes via `main.dart`.
  void setConnected(bool connected) {
    if (_connected == connected) return;
    // #108 observability: the honest-card lifecycle transitions are the
    // lines a device capture needs to tell "never asked to clear" apart
    // from "asked, platform did not comply" (same precedent as the #82
    // click log).
    _logger.i('honest-card: connected -> $connected');
    _connected = connected;
    if (!connected) {
      _stopPositionTicker();
      unawaited(_cancelMediaNotification());
    } else {
      unawaited(_rewakeMediaSession());
    }
  }

  /// Ask the platform to clear the media notification (issue #108). A
  /// missing Android side (unit tests, other runners) is the safe direction:
  /// the card simply stays, as before.
  Future<void> _cancelMediaNotification() async {
    try {
      await mediaNotificationChannel.invokeMethod<bool>('cancel');
    } on MissingPluginException {
      // No Android side: nothing to clear.
    } on PlatformException {
      // Same treatment; the platform decides what it can clear.
    }
  }

  /// The reconnect counterpart of the boot wake: [false, true, real]. See
  /// the lifecycle comment above for why the leading reset is load-bearing.
  Future<void> _rewakeMediaSession() async {
    final p = _player.player;
    if (p == null) return;
    final position = Duration(milliseconds: p.itemProgressMs ?? 0);
    playbackState.add(
      PlaybackState(
        controls: controlsFor(p),
        processingState: AudioProcessingState.ready,
        playing: false,
        updatePosition: position,
      ),
    );
    playbackState.add(
      PlaybackState(
        controls: controlsFor(p),
        processingState: AudioProcessingState.ready,
        playing: true,
        updatePosition: position,
      ),
    );
    await _sync();
  }

  // -- foreground volume key path (R-06/D20, issue #84) ----------------------

  /// Kotlin side: `VolumeKeys` (fed by `MainActivity.onKeyDown`/`onKeyUp`/
  /// `onKeyMultiple`). The platform forwards a key only while an Activity is
  /// attached *and* this side has reported the app resumed via
  /// `startForwarding`, so a backgrounded app never receives one. The media
  /// session never advertises a remote-volume provider (it publishes no
  /// `androidPlaybackInfo` at all — see the note at the top of this file), so
  /// Android never routes those keys to the session either.
  static const volumeKeyChannel = MethodChannel('owntone_remote/volume_keys');

  /// Issue #108 (honest-card rule): the platform side of clearing the media
  /// notification while the app is disconnected — a card whose transport taps
  /// are swallowed by [PlayerController._action] must not stay in the tray.
  /// Implemented by `MediaNotificationGuard.kt` (cancel: `stopForeground`
  /// REMOVE via the audio_service bridge, plus the detached-record
  /// direct-cancel fallback), attached from
  /// `OwntoneRemotePlugin.onAttachedToEngine`.
  static const mediaNotificationChannel = MethodChannel(
    'owntone_remote/media_notification',
  );

  bool _volumeKeysStarted = false;

  /// Whether the foreground key path is installed. Exposed for tests and for
  /// main()'s degraded-audio path (an app without a handler must leave the
  /// phone's volume keys entirely to the system).
  bool get volumeKeysStarted => _volumeKeysStarted;

  /// Install the foreground key path: listen on [volumeKeyChannel] and ask
  /// the platform to forward volume keys while the app is resumed.
  /// Idempotent. The platform is only told to forward once Dart is actually
  /// listening, so a failed `AudioService.init` (or a handler that was never
  /// created) can never leave the phone's volume keys swallowed.
  Future<void> startVolumeKeys() async {
    if (_volumeKeysStarted) return;
    _volumeKeysStarted = true;
    volumeKeyChannel.setMethodCallHandler(_onVolumeKeyCall);
    await _setPlatformForwarding(_appForeground);
  }

  /// Tear the foreground key path down — the counterpart of
  /// [startVolumeKeys], mirroring the Kotlin plugin's detach cleanup. A key
  /// delivered afterwards is a no-op that the system keeps handling.
  Future<void> stopVolumeKeys() async {
    if (!_volumeKeysStarted) return;
    _volumeKeysStarted = false;
    await _setPlatformForwarding(false);
    volumeKeyChannel.setMethodCallHandler(null);
  }

  Future<void> _setPlatformForwarding(bool forwarding) async {
    try {
      await volumeKeyChannel.invokeMethod<void>(
        forwarding ? 'startForwarding' : 'stopForwarding',
      );
    } on MissingPluginException {
      // No Android side (unit tests, another runner): the path stays a
      // Dart-side no-op, which is the safe direction.
    } on PlatformException {
      // Same treatment; the keys stay with the phone.
    }
  }

  Future<bool> _onVolumeKeyCall(MethodCall call) async {
    if (call.method != 'volumeKey') return false;
    final name = call.arguments;
    if (name is! String) return false;
    final direction = volumeDirectionForName(name);
    if (direction == null) return false;
    return handleVolumeKey(direction);
  }

  /// A forwarded volume key (R-06/D20). Returns whether *this app took the
  /// key* — `true` only when it moved the server. The key-release marker and
  /// anything delivered while the app is not resumed answer `false`.
  ///
  /// The Kotlin side cannot wait for this answer (`invokeMethod` is async
  /// while Android key consumption is synchronous), so it decides from its own
  /// gates; this return value is the Dart-side statement of the same rule and
  /// is what the tests pin.
  ///
  /// The foreground check is the second layer: with no resumed Activity the
  /// hook is not forwarding at all, but a key can still arrive for the
  /// window Android is in the middle of deselecting, and that must never move
  /// the server's volume.
  Future<bool> handleVolumeKey(AndroidVolumeDirection direction) async {
    if (!_appForeground || !_volumeKeysStarted) return false;
    final step = rockerStepFor(direction, step: rockerStep);
    if (step == null) return false;
    await _player.stepVolume(step);
    return true;
  }

  Future<void> start() async {
    if (_started) return;
    _started = true;
    _player.addListener(_onPlayerChanged);
    // The one-shot wake must carry real metadata: wait briefly for the
    // first server state (the controller may still be fetching its first
    // slice when the audio service starts).
    var waited = 0;
    while (_player.player == null && waited < 100) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      waited++;
    }
    await _sync();
    await _wakeMediaSession();
  }

  void _onPlayerChanged() {
    // #81: while the boot wake is pending (no server state when `start()`
    // gave up waiting), the first state to land IS the wake moment — the
    // wake path publishes the real state too, so it replaces the plain
    // sync rather than racing it. No-op once the one-shot has fired, so
    // the already-working launch path is untouched.
    if (_started && !_woken) {
      unawaited(_wakeMediaSession());
      return;
    }
    unawaited(_sync());
  }

  /// Push the controller's state into the media session, then keep the
  /// notification progress bar fresh with 1 s ticker while the server
  /// plays (OwnTone sends no periodic `player` events).
  Future<void> _sync() async {
    // Issue #108: while disconnected the mirror publishes nothing — the
    // card was just cleared, and audio_service's `setState` re-posts the
    // notification on every state message while the service believes it is
    // foreground, so one publish would resurrect a card with dead controls.
    if (!_connected) return;
    final p = _player.player;
    final item = _player.nowPlaying;
    // Issue #83: `stop` is authoritative over the item. OwnTone keeps
    // `item_id` set and `GET /api/queue?id=now_playing` keeps answering the
    // track after a stop, so testing `item != null` first made the stopped
    // branch unreachable — the tile kept the previous track's metadata and
    // looked like a loaded, resumable card while the server was stopped.
    final stopped = p != null && p.isStopped;

    if (item != null && !stopped) {
      // R-03 unit 010 (device-side half): never publish an `artUri` the
      // server answers with 204 — audio_service's flutter_cache_manager
      // would fetch it and log `Invalid statusCode: 204` as an exception
      // on the happy path. The probe resolves once per URL (cached;
      // failures/timeouts answer false so a reachable-but-flaky artwork
      // endpoint degrades to today's behaviour, not missing art).
      final artwork = item.artworkUrl;
      final hideArtwork =
          artwork != null && await ArtworkProbe.isNoArtwork(artwork);
      // Issue #108: a disconnect can land during the probe's await — a
      // publish resuming after it would resurrect the card just cleared.
      if (!_connected) return;
      // The await let another (newer) sync start if the item changed —
      // every _nowPlaying replacement is followed by a notifyListeners →
      // _sync, so skipping here never drops metadata.
      if (!_sameNowPlaying(_player.nowPlaying, item)) return;
      // Re-read: the await also let the server reach `stop`, and a stopped
      // publish must not land a fresh item after the placeholder below.
      // (The stop itself re-notifies the controller → _sync, so the
      // placeholder always arrives; this guard only orders the two.)
      if (_player.player?.isStopped ?? false) return;
      mediaItem.add(
        mediaItemFor(item: item, p: _player.player, hideArtwork: hideArtwork),
      );
    } else if (stopped) {
      // PR #87 review (blocking): a `null` publish is discarded by
      // audio_service 0.18.19 before any platform call — `_observeMediaItem`
      // early-returns on null (`lib/audio_service.dart:1029-1033`) — so
      // `mediaItem.add(null)` left the previous track's title/artist/album
      // on the tile (the Java `mediaMetadata` field is reset only in
      // `onDestroy()`). Publishing the neutral stopped row is the only
      // metadata-clear path the pinned plugin has: a fresh non-null id
      // reaches `setMetadata` and `buildNotification()` re-raises it.
      mediaItem.add(stoppedMediaItem());
    }

    if (p == null) return;

    // The library extrapolates `position` from updatePosition+updateTime
    // while playing, so a fresh updatePosition per event (and per ticker
    // tick) is what keeps the notification progress honest.
    playbackState.add(playbackStateFor(p));

    if (p.isPlaying) {
      _startPositionTicker(p);
    } else {
      _stopPositionTicker();
    }
  }

  void _startPositionTicker(PlayerState p) {
    if (_positionTicker != null) return;
    var baseMs = p.itemProgressMs ?? 0;
    var baseTime = DateTime.now();
    final totalMs = p.itemLengthMs;
    _positionTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      final current = _player.player;
      if (current == null || !current.isPlaying) return;
      if (current.itemProgressMs != baseMs) {
        // Server refetched with fresh progress — resync the extrapolation.
        baseMs = current.itemProgressMs ?? baseMs;
        baseTime = DateTime.now();
      }
      var ms = baseMs + DateTime.now().difference(baseTime).inMilliseconds;
      if (totalMs != null && ms > totalMs) ms = totalMs;
      playbackState.add(playbackStateFor(current, positionMs: ms));
    });
  }

  void _stopPositionTicker() {
    _positionTicker?.cancel();
    _positionTicker = null;
  }

  /// The one-shot wake described in the class docs. Skipped entirely when
  /// no server state exists yet — a disconnected app must not post a bogus
  /// "playing" notification — and the one-shot is NOT consumed by such a
  /// skip (#81): if `start()`'s bounded boot wait expired while the server
  /// was still unreachable, the wake stays pending and [_onPlayerChanged]
  /// re-attempts it when the first state lands. Consuming the flag before
  /// the null check forfeited the wake for the life of the process, so a
  /// slow server at launch left the session `active=false` with no
  /// notification until a full restart. The prologue up to `_woken = true`
  /// is synchronous, so a wake raced from `start()` and a player event can
  /// still publish `playing: true` at most once.
  Future<void> _wakeMediaSession() async {
    final p = _player.player;
    if (p == null) return;
    if (_woken) return;
    _woken = true;
    if (!p.isPlaying) {
      playbackState.add(
        PlaybackState(
          controls: controlsFor(p),
          processingState: AudioProcessingState.ready,
          playing: true,
        ),
      );
      // Platform channel messages are FIFO: the next _sync() (real state)
      // is only processed after this one, so the FGS has been entered by
      // then and the notification already exists.
    }
    await _sync();
  }

  // -- media-session commands → server --------------------------------------

  /// #82 observability (R-04/R-07): every media-key arrival — head-unit or
  /// headset key, notification/lockscreen button, `cmd media_session
  /// dispatch` — lands here (audio_service 0.18.19: `onMediaButtonEvent →
  /// onClick → click`) before being forwarded to the server. The line is
  /// emitted **before** dispatch on purpose: a key whose server call fails
  /// or is skipped (phone left the home Wi-Fi, server unreachable)
  /// otherwise vanished with no trace anywhere, which is what the
  /// owntone-sync#11 media-button-session investigation needed to see.
  ///
  /// Delegation is untouched — [BaseAudioHandler.click] still routes
  /// `media` → play/pause by the mirrored playing state, `next` →
  /// [skipToNext], `previous` → [skipToPrevious], and each still awaits the
  /// [PlayerController] call (which swallows its own errors, so a dead
  /// server logs the arrival and completes normally: nothing here adds an
  /// unawaited or rethrowing path).
  ///
  /// DEBUG-BUILD-ONLY WITNESS: the injected app logger
  /// (`lib/main.dart`'s `_logger`) uses `logger`'s default
  /// `DevelopmentFilter`, whose `shouldLog` only fires inside an `assert`, so
  /// with asserts off (`flutter build apk --release` — what `release.sh`
  /// publishes and Obtainium installs) this line does not exist. Any capture
  /// for owntone-sync#11 must therefore run on a **debug** build; the absence
  /// of a line in a release build says nothing about key delivery. Kept at
  /// `Level.info` on the maintainer's accepted `ConnectionController` logger
  /// shape rather than promoted to `ProductionFilter`/`Level.warning`: the
  /// diagnostic is for harness sessions on debug builds, and release log
  /// volume stays as it was.
  @override
  Future<void> click([MediaButton button = MediaButton.media]) {
    _logger.i(
      clickLogMessage(
        button,
        appForeground: _appForeground,
        mirroredPlaying: playbackState.hasValue
            ? playbackState.value.playing
            : null,
      ),
    );
    return super.click(button);
  }

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> stop() => _player.stop();

  @override
  Future<void> skipToNext() => _player.next();

  @override
  Future<void> skipToPrevious() => _player.previous();

  @override
  Future<void> seek(Duration position) =>
      _player.seekMs(position.inMilliseconds);

  @override
  Future<void> setShuffleMode(AudioServiceShuffleMode shuffleMode) =>
      _player.setShuffle(shuffleMode == AudioServiceShuffleMode.all);

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) =>
      _player.setRepeat(switch (repeatMode) {
        AudioServiceRepeatMode.none => Repeat.off,
        AudioServiceRepeatMode.all ||
        AudioServiceRepeatMode.group => Repeat.all,
        AudioServiceRepeatMode.one => Repeat.single,
      });

  // Remote-volume entry points (D20, R-06): deliberately NOT overridden.
  // The session publishes no `androidPlaybackInfo`, so the platform never
  // creates a volume provider and has no path to these methods — the
  // inherited no-op defaults stand. If a future audio_service version ever
  // re-advertised a remote volume provider, the rule to restore is the
  // stricter one: a platform volume call must never move the server in any
  // app state — only the in-app slider and the foreground key path
  // ([handleVolumeKey]) may. (The #84-era `androidAdjustRemoteVolume`
  // override moved the server while foregrounded; it went with the
  // provider.)
}
