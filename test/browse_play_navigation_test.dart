import 'dart:math' show min;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:owntone_remote/src/api/backoff.dart';
import 'package:owntone_remote/src/api/ws_client.dart';
import 'package:owntone_remote/src/connection/connection_controller.dart';
import 'package:owntone_remote/src/core/server_config.dart';
import 'package:owntone_remote/src/library/library_models.dart';
import 'package:owntone_remote/src/queue/queue_controller.dart';
import 'package:owntone_remote/src/ui/browse_rows.dart';
import 'package:owntone_remote/src/ui/browse_screens.dart';
import 'package:provider/provider.dart';
import 'fakes/fake_owntone_server.dart';
import 'fakes/fake_ws_channel.dart';

/// Issue #103 prop 5 (extends the R-13 / issue #24 Now-Playing contract from
/// search to EVERY browse affordance, R-10 rows · R-19 overflow entries):
/// each playback-initiating tap (row play, Play All, Shuffle) rides the one
/// shared `playAndShowNowPlaying` helper — on SUCCESS the route stack
/// collapses to the root (NowPlayingScreen), on FAILURE (controller returns
/// false) there is NO navigation and the typed error surfaces as a snackbar.
/// Play Next / Add to Up Next (no playback) and row `onOpen` (detail
/// navigation) must NOT land on Now Playing.
///
/// Fake API only — Play All / Shuffle / row play are the supervised
/// play-class paths (AGENTS §1), never exercised against the real server.
/// The navigation harness is the app_drawer_test shape (real controllers on
/// a ScriptedAdapter) with the search_screen_test.dart R-13 push-a-screen-
/// over-a-root-stub pattern: "plays AND leaves the list" is the contract's
/// exact shape, asserted from the same tap.
const _cfg = ServerConfig(host: '10.0.0.5', port: 3689);

const _stub = 'NOW_PLAYING_STUB';

class _BrowseFixture {
  _BrowseFixture();

  bool failAdds = false;

  static const pl10Tracks = [
    {
      'id': 1196,
      'title': 'Good People',
      'artist': 'Artist 2',
      'album': 'Brass',
      'album_id': 'alB',
      'length_ms': 178776,
      'rating': 0,
      'uri': 'library:track:1196',
    },
  ];

  static const alATracks = [
    {
      'id': 2428,
      'title': 'Hysteria',
      'artist': 'Artist 1',
      'album': 'Absolution',
      'album_id': 'alA',
      'track_number': 1,
      'length_ms': 252917,
      'rating': 0,
      'uri': 'library:track:2428',
    },
  ];

  static const songs = [
    {
      'id': 501,
      'title': 'Song 501',
      'artist': 'Artist 9',
      'album': 'Album 9',
      'album_id': 'al9',
      'title_sort': 'Song 501',
      'length_ms': 200000,
      'rating': 0,
      'uri': 'library:track:501',
    },
  ];

  static const playlists = [
    {
      'id': 10,
      'name': 'All Music',
      'type': 'plain',
      'smart_playlist': false,
      'folder': false,
      'item_count': 1,
      'uri': 'library:playlist:10',
    },
  ];

  static const artists = [
    {
      'id': 'a1',
      'name': 'Artist 1',
      'name_sort': 'Artist 1',
      'album_count': 1,
      'track_count': 1,
      'length_ms': 252917,
    },
  ];

  static const albums = [
    {
      'id': 'alA',
      'name': 'Absolution',
      'artist': 'Artist 1',
      'artist_id': 'a1',
      'track_count': 1,
      'length_ms': 252917,
      'year': 2009,
      'uri': 'library:album:alA',
    },
  ];

  Map<String, dynamic> _page(
    List<Map<String, dynamic>> all,
    int off,
    int lim,
  ) => {
    'items': off < all.length
        ? all.sublist(off, lim < 0 ? all.length : min(off + lim, all.length))
        : <Map<String, dynamic>>[],
    'total': all.length,
    'offset': off,
    'limit': lim,
  };

  Response<dynamic> handle(RequestOptions o) {
    final p = o.uri.path;
    final q = o.uri.queryParameters;
    final off = int.tryParse(q['offset']?.toString() ?? '') ?? 0;
    final lim = int.tryParse(q['limit']?.toString() ?? '') ?? 50;
    switch (p) {
      case '/api/config':
        return jsonResponse(o, {'websocket_port': 3688, 'version': '29.3'});
      case '/api/player':
        return jsonResponse(o, {'state': 'pause', 'volume': 40});
      case '/api/queue':
        return jsonResponse(o, {
          'version': 1,
          'count': 0,
          'items': <Map<String, dynamic>>[],
        });
      case '/api/queue/items/add':
        if (failAdds) {
          throw DioException(
            requestOptions: o,
            type: DioExceptionType.badResponse,
            response: Response(requestOptions: o, statusCode: 500),
          );
        }
        return jsonResponse(o, {
          'version': 2,
          'count': 0,
          'items': <Map<String, dynamic>>[],
        });
      case '/api/library/playlists':
        return jsonResponse(o, _page(playlists, off, lim));
      case '/api/library/playlists/10/tracks':
        return jsonResponse(o, _page(pl10Tracks, off, lim));
      case '/api/library/artists':
        return jsonResponse(o, _page(artists, off, lim));
      case '/api/library/artists/a1/albums':
        return jsonResponse(o, _page(albums, off, lim));
      case '/api/library/albums':
        return jsonResponse(o, _page(albums, off, lim));
      case '/api/library/albums/alA/tracks':
        return jsonResponse(o, _page(alATracks, off, lim));
      case '/api/search':
        // Songs (R-15) rides type=tracks with an empty query; GenreAlbums
        // (R-16) rides type=albums with an expression — one group each.
        final type = q['type']?.toString() ?? '';
        final page = type == 'albums'
            ? _page(albums, off, lim)
            : _page(songs, off, lim);
        return jsonResponse(o, {type: page});
      default:
        return Response(requestOptions: o, statusCode: 404);
    }
  }
}

/// One playback-initiating affordance under test: the screen to push, the
/// tap that fires it, and the single add request it must produce.
class _PlayCase {
  const _PlayCase({
    required this.name,
    required this.screen,
    required this.tap,
    required this.uris,
    required this.shuffle,
  });

  final String name;
  final Widget Function() screen;
  final Future<void> Function(WidgetTester) tap;

  /// The (percent-encoded) `uris` value the ONE add must carry.
  final String uris;

  /// Shuffle sends `shuffle=true`; every other playback entry must omit
  /// the param entirely (R-19 as amended by #103).
  final bool shuffle;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _BrowseFixture fx;
  late ScriptedAdapter adapter;
  late List<FakeWsChannel> channels;
  late ConnectionController conn;
  late QueueController queue;
  late GlobalKey<NavigatorState> navKey;

  Future<void> wireUp() async {
    fx = _BrowseFixture();
    adapter = ScriptedAdapter(responder: fx.handle);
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
    queue = QueueController(connection: conn);
    await queue.init();
    await conn.connectTo(_cfg);
    await Future<void>.delayed(const Duration(milliseconds: 60));
  }

  /// The app's real shape (search_screen_test.dart:526 pattern): the listen
  /// screens are pushed on top of the now-playing root, so "landed on Now
  /// Playing" = "the stack collapsed and the root stub shows".
  Future<void> pumpWithRoot(WidgetTester tester, Widget screen) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    navKey = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ConnectionController>.value(value: conn),
          ChangeNotifierProvider<QueueController>.value(value: queue),
        ],
        child: MaterialApp(
          navigatorKey: navKey,
          home: Scaffold(body: Center(child: const Text(_stub))),
        ),
      ),
    );
    navKey.currentState!.push(MaterialPageRoute<void>(builder: (_) => screen));
    await tester.pumpAndSettle();
  }

  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 80)),
    );
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 60));
    }
  }

  Future<void> openOverflow(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('detail-overflow')));
    await settle(tester);
  }

  Future<void> tapEntry(WidgetTester tester, String label) async {
    await settle(tester);
    await tester.tap(find.text(label));
    await settle(tester);
  }

  /// The row play button of the [BrowseRow] whose primary line is [text]
  /// (collection rows); track rows play on the row tap itself.
  Finder rowPlay(String text) => find.descendant(
    of: find.ancestor(of: find.text(text), matching: find.byType(BrowseRow)),
    matching: find.byTooltip('Play'),
  );

  List<String> addRequests() => adapter.requests
      .where((r) => r.startsWith('POST /api/queue/items/add'))
      .toList();

  tearDown(() {
    queue.dispose();
    conn.dispose();
  });

  String enc(String uri) => Uri.encodeComponent(uri);

  final cases = <_PlayCase>[
    _PlayCase(
      name: 'PlaylistsScreen row play',
      screen: () => const PlaylistsScreen(),
      tap: (t) => t.tap(rowPlay('All Music')),
      uris: enc('library:playlist:10'),
      shuffle: false,
    ),
    _PlayCase(
      name: 'PlaylistTracksScreen Play All',
      screen: () => PlaylistTracksScreen(playlist: _playlist()),
      tap: (t) async {
        await openOverflow(t);
        await tapEntry(t, 'Play All');
      },
      uris: enc('library:playlist:10'),
      shuffle: false,
    ),
    _PlayCase(
      name: 'PlaylistTracksScreen Shuffle',
      screen: () => PlaylistTracksScreen(playlist: _playlist()),
      tap: (t) async {
        await openOverflow(t);
        await tapEntry(t, 'Shuffle');
      },
      uris: enc('library:playlist:10'),
      shuffle: true,
    ),
    _PlayCase(
      name: 'PlaylistTracksScreen row play',
      screen: () => PlaylistTracksScreen(playlist: _playlist()),
      tap: (t) => t.tap(find.text('Good People')),
      uris: enc('library:track:1196'),
      shuffle: false,
    ),
    _PlayCase(
      name: 'ArtistsScreen row play',
      screen: () => const ArtistsScreen(),
      tap: (t) => t.tap(rowPlay('Artist 1')),
      uris: enc('library:artist:a1'),
      shuffle: false,
    ),
    _PlayCase(
      name: 'ArtistAlbumsScreen Play All',
      screen: () => ArtistAlbumsScreen(artist: _artist()),
      tap: (t) async {
        await openOverflow(t);
        await tapEntry(t, 'Play All');
      },
      uris: enc('library:artist:a1'),
      shuffle: false,
    ),
    _PlayCase(
      name: 'ArtistAlbumsScreen Shuffle',
      screen: () => ArtistAlbumsScreen(artist: _artist()),
      tap: (t) async {
        await openOverflow(t);
        await tapEntry(t, 'Shuffle');
      },
      uris: enc('library:artist:a1'),
      shuffle: true,
    ),
    _PlayCase(
      name: 'ArtistAlbumsScreen row play',
      screen: () => ArtistAlbumsScreen(artist: _artist()),
      tap: (t) => t.tap(rowPlay('Absolution')),
      uris: enc('library:album:alA'),
      shuffle: false,
    ),
    _PlayCase(
      name: 'AlbumsScreen row play',
      screen: () => const AlbumsScreen(),
      tap: (t) => t.tap(rowPlay('Absolution')),
      uris: enc('library:album:alA'),
      shuffle: false,
    ),
    _PlayCase(
      name: 'AlbumTracksScreen Play All',
      screen: () => AlbumTracksScreen(album: _album()),
      tap: (t) async {
        await openOverflow(t);
        await tapEntry(t, 'Play All');
      },
      uris: enc('library:album:alA'),
      shuffle: false,
    ),
    _PlayCase(
      name: 'AlbumTracksScreen Shuffle',
      screen: () => AlbumTracksScreen(album: _album()),
      tap: (t) async {
        await openOverflow(t);
        await tapEntry(t, 'Shuffle');
      },
      uris: enc('library:album:alA'),
      shuffle: true,
    ),
    _PlayCase(
      name: 'AlbumTracksScreen row play',
      screen: () => AlbumTracksScreen(album: _album()),
      tap: (t) => t.tap(find.text('Hysteria')),
      uris: enc('library:track:2428'),
      shuffle: false,
    ),
    _PlayCase(
      name: 'TracksScreen row play',
      screen: () => const TracksScreen(),
      tap: (t) => t.tap(find.text('Song 501')),
      uris: enc('library:track:501'),
      shuffle: false,
    ),
    _PlayCase(
      name: 'GenreAlbumsScreen row play',
      screen: () => GenreAlbumsScreen(genre: _genre()),
      tap: (t) => t.tap(rowPlay('Absolution')),
      uris: enc('library:album:alA'),
      shuffle: false,
    ),
  ];

  group('R-13/#24 x #103: successful browse play lands on Now Playing', () {
    for (final c in cases) {
      testWidgets('${c.name} → ONE add + route stack collapses to root', (
        tester,
      ) async {
        await tester.runAsync(wireUp);
        await pumpWithRoot(tester, c.screen());
        expect(find.text(_stub), findsNothing, reason: 'screen is pushed');
        await c.tap(tester);
        await settle(tester);
        await tester.pumpAndSettle();
        // The playback really went out: exactly ONE add for this action…
        final add = addRequests();
        expect(add, hasLength(1));
        expect(add.single, contains('uris=${c.uris}'));
        expect(add.single, contains('clear=true'));
        expect(add.single, contains('playback=start'));
        if (c.shuffle) {
          expect(add.single, contains('shuffle=true'));
        } else {
          expect(
            add.single,
            isNot(contains('shuffle')),
            reason: 'ordered plays must never send the mode param',
          );
        }
        // …and the user landed on the player, not the list they played from.
        expect(
          find.text(_stub),
          findsOneWidget,
          reason: '#103: every playback-initiating tap shows Now Playing',
        );
        expect(tester.takeException(), isNull);
      });
    }
  });

  group('R-13/#24 x #103: failed browse play stays on the list', () {
    for (final c in cases) {
      testWidgets('${c.name} (add fails) → NO navigation + error surfaced', (
        tester,
      ) async {
        await tester.runAsync(wireUp);
        await pumpWithRoot(tester, c.screen());
        await tester.runAsync(() async {
          fx.failAdds = true;
        });
        await c.tap(tester);
        await settle(tester);
        // The add still fired (the user really tapped)…
        expect(addRequests(), hasLength(1));
        // …but a failed action must NOT dump the user onto Now Playing…
        expect(
          find.text(_stub),
          findsNothing,
          reason: '#103: navigation is success-gated',
        );
        // …and the typed controller error must surface (a browse screen has
        // no actionErrorSeq listener — this snackbar is that half).
        expect(
          find.textContaining('server answered HTTP 500'),
          findsWidgets,
          reason: 'the failure must not be a silent no-op',
        );
        expect(tester.takeException(), isNull);
      });
    }
  });

  group('R-13/#24 x #103: non-playback actions do NOT navigate', () {
    testWidgets('Play Next (no playback) → stays on the detail screen', (
      tester,
    ) async {
      await tester.runAsync(wireUp);
      await pumpWithRoot(tester, AlbumTracksScreen(album: _album()));
      await openOverflow(tester);
      await tapEntry(tester, 'Play Next');
      expect(addRequests().single, contains('playback=add'));
      expect(
        find.text(_stub),
        findsNothing,
        reason: 'Play Next does not initiate playback — no navigation',
      );
      expect(find.byType(AlbumTracksScreen), findsOneWidget);
    });

    testWidgets('Add to Up Next (no playback) → stays on the detail screen', (
      tester,
    ) async {
      await tester.runAsync(wireUp);
      await pumpWithRoot(tester, AlbumTracksScreen(album: _album()));
      await openOverflow(tester);
      await tapEntry(tester, 'Add to Up Next');
      expect(addRequests().single, contains('playback=add'));
      // #103 review round 1: the ordered trio's shuffle-omission guard
      // covers all three actions (an add-time shuffle=false would
      // deactivate the global mode).
      expect(addRequests().single, isNot(contains('shuffle')));
      expect(
        find.text(_stub),
        findsNothing,
        reason: 'Add to Up Next does not initiate playback — no navigation',
      );
      expect(find.byType(AlbumTracksScreen), findsOneWidget);
    });

    testWidgets('row onOpen (detail navigation) → pushes the detail, never '
        'the root', (tester) async {
      await tester.runAsync(wireUp);
      await pumpWithRoot(tester, const PlaylistsScreen());
      await tester.tap(find.widgetWithText(BrowseRow, 'All Music'));
      await tester.pumpAndSettle();
      await settle(tester);
      expect(find.byType(PlaylistTracksScreen), findsOneWidget);
      expect(
        find.text(_stub),
        findsNothing,
        reason: 'opening a detail screen is not a play action (R-13/#24)',
      );
      expect(addRequests(), isEmpty);
    });
  });
}

Playlist _playlist() => const Playlist(
  id: '10',
  name: 'All Music',
  type: 'plain',
  smartPlaylist: false,
  folder: false,
  uri: 'library:playlist:10',
);

Album _album() => const Album(
  id: 'alA',
  name: 'Absolution',
  artist: 'Artist 1',
  artistId: 'a1',
  trackCount: 1,
  lengthMs: 252917,
  uri: 'library:album:alA',
);

Artist _artist() => const Artist(
  id: 'a1',
  name: 'Artist 1',
  albumCount: 1,
  trackCount: 1,
  lengthMs: 252917,
);

Genre _genre() =>
    const Genre(name: 'Rock', trackCount: 1, albumCount: 1, artistCount: 1);
