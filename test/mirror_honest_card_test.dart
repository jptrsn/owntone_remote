import 'package:audio_service/audio_service.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owntone_remote/src/api/backoff.dart';
import 'package:owntone_remote/src/api/ws_client.dart';
import 'package:owntone_remote/src/audio/mirror_handler.dart';
import 'package:owntone_remote/src/connection/connection_controller.dart';
import 'package:owntone_remote/src/core/server_config.dart';
import 'package:owntone_remote/src/player/player_controller.dart';
import 'package:owntone_remote/src/settings/settings_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fakes/fake_owntone_server.dart';
import 'fakes/fake_ws_channel.dart';

/// Issue #108 (honest-card rule): the tray must never hold a card whose
/// transport taps cannot reach the server. Two states violate that:
///
///  1. **Disconnected** — the FGS, session and notification stay alive, but
///     every tap is swallowed by `PlayerController._action`: a rendered card
///     with dead controls. The handler's answer: ask the platform to cancel
///     the notification (`owntone_remote/media_notification` →
///     `MediaNotificationGuard.kt`), suppress every further publish
///     (audio_service's `setState` re-posts the notification on each state
///     message while the service believes it is foreground — one publish
///     would resurrect the card), and stop the position ticker (it publishes
///     `playing: true` every second on its own).
///
///  2. **Idle-revoked** (Android 14+ stops the media FGS ~600 s after the
///     session leaves `play`; androidx/media#672, "working as intended") —
///     no card renders after the revoke and the lingering detached record's
///     controls still work, so there is nothing to clear; a watcher that
///     tried was falsified on device (the platform's revoke re-enqueues the
///     record, postTime = revoke moment) and dropped — see
///     `.ai-dlc/issue-108/plan.md`.
///
/// The suite drives `handler.setConnected(...)` — the same call `main.dart`
/// pushes from every [ConnectionController] phase change — over a real
/// [PlayerController] + [FakeWsChannel] (the harness shape of
/// `mirror_wake_test.dart`) and pins the disconnected-side contract:
///  1. disconnect → the platform is asked to cancel, once (idempotent), and
///     later player events publish nothing;
///  2. the position ticker dies with the disconnect (it would otherwise keep
///     publishing `playing: true` and resurrect the card);
///  3. reconnect → the wake sequence `playing: [false, true]` (the only
///     edge `AudioService.enterPlayingState` acts on — a true→true publish
///     has no edge when the server was playing at disconnect) followed by
///     the real mirrored state;
///  4. no platform side (unit tests, other runners) → the cancel is a safe
///     no-op; `MissingPluginException` must not escape the unawaited path;
///  5. the stopped-branch publishes (`mediaItem.add(stoppedMediaItem())` +
///     the `playbackState` tail — both OUTSIDE the post-probe guard) are
///     suppressed too: only the entry guard covers them (PR #109 r1
///     finding 1).
///
/// Known residual (documented, not covered): the post-probe guard's unique
/// coverage — a disconnect landing inside the `ArtworkProbe` await — has no
/// test; a probe-race test needs a delay-capable artwork fake (the shared
/// `FakeArtworkHttp` answers synchronously) and the reviewer scoped it
/// optional (PR #109 r1 finding 1).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  /// Every `cancel` the Dart side asked the platform for, in order.
  final guardCalls = <String>[];

  const cfg = ServerConfig(host: '10.0.0.5', port: 3689);

  late CardServer server;
  late ScriptedAdapter adapter;
  late List<FakeWsChannel> channels;
  late ConnectionController conn;
  late PlayerController player;

  Future<void> pump([int ms = 60]) =>
      Future<void>.delayed(Duration(milliseconds: ms));

  setUp(() async {
    guardCalls.clear();
    messenger.setMockMethodCallHandler(
      MirrorAudioHandler.mediaNotificationChannel,
      (call) async {
        guardCalls.add(call.method);
        return true;
      },
    );
    server = CardServer();
    adapter = ScriptedAdapter(responder: server.handle);
    channels = [];
    conn = ConnectionController(
      dioFactory: (options) => Dio(options)..httpClientAdapter = adapter,
      wsFactory: (uri, subscriptions, backoff) => WsClient(
        uri: uri,
        subscriptions: subscriptions,
        backoff: Backoff(
          initial: const Duration(milliseconds: 5),
          maximum: const Duration(milliseconds: 20),
        ),
        channelFactory: (u) {
          final c = FakeWsChannel();
          channels.add(c);
          return c;
        },
      ),
    );
    player = PlayerController(connection: conn);
    await player.init();
    await conn.connectTo(cfg);
    await pump();
    // Fill the player slice through the normal event path so `start()` does
    // not live out its 10 s boot wait in every test.
    channels.single.serverSend('{"notify":["player"]}');
    await pump(200);
    expect(player.player, isNotNull, reason: 'harness precondition');
  });

  tearDown(() {
    player.dispose();
    conn.dispose();
    messenger.setMockMethodCallHandler(
      MirrorAudioHandler.mediaNotificationChannel,
      null,
    );
  });

  Future<MirrorAudioHandler> buildHandler() async {
    SharedPreferences.setMockInitialValues({});
    final store = await SettingsStore.create();
    return MirrorAudioHandler(player, settings: store);
  }

  group('honest-card lifecycle (issue #108)', () {
    test('disconnect: the platform is asked to cancel the card exactly once, '
        'and later player events publish nothing (a publish would resurrect '
        'a card with dead controls)', () async {
      final handler = await buildHandler();
      final published = <PlaybackState>[];
      final sub = handler.playbackState.listen(published.add);
      addTearDown(sub.cancel);

      await handler.start();
      await pump(200);
      expect(
        guardCalls,
        isEmpty,
        reason: 'a connected app keeps its card — no cancel while connected',
      );

      handler.setConnected(false);
      handler.setConnected(false); // idempotent: no second cancel
      await pump();
      expect(guardCalls, ['cancel']);

      final countAfterDisconnect = published.length;
      channels.single.serverSend('{"notify":["player"]}');
      await pump(300);
      expect(
        published.length,
        countAfterDisconnect,
        reason:
            'publishes are suppressed while disconnected — '
            'audio_service re-posts the notification on every state '
            'message while the service believes it is foreground',
      );
    });

    test(
      'disconnect with the server stopped: the stopped branch publishes '
      'nothing either — its mediaItem.add(stoppedMediaItem()) and the '
      'playbackState tail sit OUTSIDE the post-probe guard, so only the '
      'entry guard suppresses them (PR #109 r1 finding 1: removing only '
      'the entry guard left the suite green; this is the mutation killer)',
      () async {
        server.wireState = 'stop';
        channels.single.serverSend('{"notify":["player"]}');
        await pump(200);
        expect(
          player.player?.isStopped,
          isTrue,
          reason: 'harness precondition: the mirror is stopped',
        );

        final handler = await buildHandler();
        final publishedStates = <PlaybackState>[];
        final publishedItems = <MediaItem?>[];
        final subStates = handler.playbackState.listen(publishedStates.add);
        final subItems = handler.mediaItem.listen(publishedItems.add);
        addTearDown(subStates.cancel);
        addTearDown(subItems.cancel);

        await handler.start();
        await pump(100);

        // Liveness: the stopped branch must actually publish while connected
        // (the entry-guard removal is only detectable on a path that really
        // publishes) — otherwise the suppression assertion below is vacuous.
        final before = publishedStates.length + publishedItems.length;
        channels.single.serverSend('{"notify":["player"]}');
        await pump(300);
        expect(
          publishedStates.length + publishedItems.length,
          greaterThan(before),
          reason:
              'harness precondition: the stopped branch publishes while '
              'connected',
        );

        handler.setConnected(false);
        await pump();
        final statesAfterDisconnect = publishedStates.length;
        final itemsAfterDisconnect = publishedItems.length;

        channels.single.serverSend('{"notify":["player"]}');
        await pump(300);
        expect(
          publishedStates.length,
          statesAfterDisconnect,
          reason:
              'no playbackState publish while disconnected — the stopped '
              'branch tail would resurrect the card (audio_service re-posts '
              'on every setState while it believes it is foreground)',
        );
        expect(
          publishedItems.length,
          itemsAfterDisconnect,
          reason:
              'no mediaItem publish while disconnected — same resurrection '
              'path via audio_service setMetadata (both streams are the '
              'card; both must stay silent)',
        );
      },
    );

    test('disconnect stops the position ticker — it publishes playing:true '
        'every second on its own and would resurrect the card', () async {
      server.wireState = 'play';
      channels.single.serverSend('{"notify":["player"]}');
      await pump(200);
      expect(
        player.player?.isPlaying,
        isTrue,
        reason: 'harness precondition: the mirror is playing',
      );

      final handler = await buildHandler();
      final published = <PlaybackState>[];
      final sub = handler.playbackState.listen(published.add);
      addTearDown(sub.cancel);

      await handler.start();
      await pump(100);
      // Liveness: the ticker must actually be publishing before the
      // disconnect, or the suppression assertion below would be vacuous.
      final liveCount = published.length;
      await pump(2200);
      expect(
        published.length,
        greaterThan(liveCount),
        reason: 'harness precondition: the 1 s ticker is running',
      );

      handler.setConnected(false);
      await pump();
      final countAfterDisconnect = published.length;
      await pump(2200);
      expect(
        published.length,
        countAfterDisconnect,
        reason:
            'the ticker is stopped with the disconnect — two more '
            'seconds of ticks would have published playing:true',
      );
      expect(guardCalls, ['cancel']);
    });

    test('reconnect: the wake sequence playing [false, true] (the only edge '
        'AudioService.enterPlayingState acts on) lands, then the mirror '
        'settles on the real server state', () async {
      final handler = await buildHandler();
      final published = <PlaybackState>[];
      final sub = handler.playbackState.listen(published.add);
      addTearDown(sub.cancel);

      await handler.start();
      await pump(200);

      handler.setConnected(false);
      await pump();
      final mark = published.length;

      handler.setConnected(true);
      await pump(300);

      final tail = published.sublist(mark);
      expect(
        tail.map((s) => s.playing).toList(),
        [false, true, false],
        reason:
            'the leading reset flips the Java-side playing field (it may '
            'still be true when the disconnect happened), the true publish '
            'is the false->true edge that re-enters the foreground and '
            'restarts the 600 s engagement window, and the real (paused) '
            'state settles the mirror afterwards',
      );
      expect(
        tail.last.updatePosition,
        const Duration(milliseconds: 10),
        reason:
            'the mirror settles on the real server slice, not a '
            'synthetic position',
      );
      expect(tail.last.controls, [
        MediaControl.play,
        MediaControl.skipToNext,
        MediaControl.skipToPrevious,
      ], reason: 'paused controls on the settled state');
      // The re-wake must not have asked the platform for anything — the
      // card was cleared at disconnect and the wake re-raises it natively.
      expect(guardCalls, ['cancel'], reason: 'cancel stays the only call');
    });

    test('no platform side (unit tests, other runners): the cancel is a '
        'safe no-op — MissingPluginException must not escape the unawaited '
        'path', () async {
      // Remove the mock: invokeMethod now reaches the default binary
      // messenger, which answers MissingPluginException — exactly the
      // shape a runner without MediaNotificationGuard.kt produces. If the
      // handler did not catch it, the unawaited future's error would
      // surface as an uncaught zone error and fail this test.
      messenger.setMockMethodCallHandler(
        MirrorAudioHandler.mediaNotificationChannel,
        null,
      );

      final handler = await buildHandler();
      await handler.start();
      await pump(100);

      handler.setConnected(false);
      await pump();

      // Reaching here without an uncaught exception is the assertion; the
      // mock was removed, so a recorded call could only be a bug.
      expect(guardCalls, isEmpty);
    });
  });
}

/// OwnTone for the honest-card path: every endpoint answers; the wire state
/// is switchable per test (the ticker test needs `play`).
class CardServer {
  String wireState = 'pause';

  Response<dynamic> handle(RequestOptions o) {
    if (o.method == 'GET') {
      switch (o.path) {
        case '/api/config':
          return jsonResponse(o, {'websocket_port': 3688, 'version': '29.3'});
        case '/api/player':
          return jsonResponse(o, {
            'state': wireState,
            'repeat': 'off',
            'consume': false,
            'shuffle': false,
            'volume': 42,
            'item_id': 197002,
            'item_progress_ms': 10,
            'item_length_ms': 1000,
          });
        case '/api/queue':
          return jsonResponse(o, {
            'items': [
              {
                'id': '1',
                'track_id': 197002,
                'title': 'Honest',
                'artist': 'Card',
                'album': 'R-108',
                'length_ms': 1000,
                'uri': 'library:track:197002',
              },
            ],
          });
      }
    }
    return jsonResponse(o, <String, dynamic>{});
  }
}
