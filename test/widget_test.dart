// Smoke tests for the movie player app.

import 'dart:convert';
import 'dart:io';

import 'package:dir_picker/dir_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
// In riverpod v3 the [Override] type lives in misc.dart, not the main
// library — needed for pumpApp's overrides parameter.
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:movie_player/download_manager.dart';
import 'package:movie_player/main.dart';
import 'package:movie_player/folder_repo.dart';
import 'package:movie_player/pages/player/player_page.dart';
import 'package:movie_player/pages/folder_videos/folder_videos_page.dart';
import 'package:movie_player/pages/home/home_page.dart';
import 'package:movie_player/pages/home/tabs/folder_tab.dart';
import 'package:movie_player/pages/home/tabs/history_tab.dart';
import 'package:movie_player/pages/home/tabs/web_page_tab.dart';
import 'package:movie_player/link_parser.dart';
import 'package:movie_player/state/saved_folders_provider.dart';
import 'package:movie_player/state/watch_history_provider.dart';
import 'package:movie_player/watch_history.dart';
import 'package:movie_player/video_requests.dart';

void main() {
  /// A single playable entry of a picked folder.
  FileSystemEntry makeEntry(String name) => FileSystemEntry(
        name: name,
        relativePath: name,
        isDirectory: false,
        uri: Uri.parse('file:///videos/$name'),
        size: 1024 * 1024,
      );

  /// One watch history entry, with a duration of one minute.
  WatchHistoryEntry makeHistoryEntry(String uri, {int positionMs = 1000}) =>
      WatchHistoryEntry(
        uri: uri,
        title: uri.split('/').last,
        durationMs: 60000,
        positionMs: positionMs,
        watchedAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
      );

  // Keep the saved preferences of one test out of the next one.
  tearDown(() => SharedPreferences.setMockInitialValues({}));

  // The downloader gets a folder of its own per test, and a runner
  // that never opens a socket: widget tests must not touch a network.
  final downloadDirs = <Directory>[];
  setUp(() async {
    downloadDirs.add(await Directory.systemTemp.createTemp('mplayer_ui'));
    DownloadManager.install(
      DownloadManager(
        directory: downloadDirs.last,
        runner: (entry) async {},
      ),
    );
  });
  tearDown(() {
    for (final dir in downloadDirs) {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    }
    downloadDirs.clear();
  });

  /// Pumps the whole app under a fresh [ProviderScope], so every test
  /// gets its own riverpod container (and [overrides] can swap any
  /// provider out).
  Future<void> pumpApp(
    WidgetTester tester, {
    List<Override> overrides = const [],
  }) {
    return tester.pumpWidget(
      ProviderScope(
        overrides: overrides,
        child: const MoviePlayer(),
      ),
    );
  }

  /// Pumps a single page under the [ProviderScope] the whole app
  /// runs in, for the tests that only need that one page: anything
  /// the page pushes (the player) is a riverpod consumer too.
  Future<void> pumpPage(WidgetTester tester, Widget page) {
    return tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(home: page),
      ),
    );
  }

  testWidgets('landing page shows the tabs and the folder button',
      (WidgetTester tester) async {
    await pumpApp(tester);

    expect(find.text('MPlayer'), findsOneWidget);
    expect(find.byType(NavigationBar), findsOneWidget);
    expect(find.text('Folder'), findsOneWidget);
    expect(find.text('Network'), findsOneWidget);
    expect(find.text('Web page'), findsOneWidget);
    expect(find.text('Downloads'), findsOneWidget);
    expect(find.text('History'), findsOneWidget);
    expect(find.byTooltip('Toggle theme'), findsOneWidget);
    // The first tab is the folder one.
    expect(find.text('Play videos from folder'), findsOneWidget);
    expect(find.text('Select a Folder'), findsOneWidget);
    // Only the tab in front is built: none of the other four is
    // stacked behind the folder one.
    expect(find.byType(TextField), findsNothing);
    expect(find.text('Play Network Video'), findsNothing);
    expect(find.byTooltip('New tab'), findsNothing);
    expect(find.byTooltip('Back'), findsNothing);
    // Nothing was saved yet, so the section stays hidden.
    expect(find.text('Picked folders'), findsNothing);
    // History lives in its own tab now, not in the app bar.
    expect(find.byTooltip('Watch history'), findsNothing);
  });

  /// Switches to the landing page tab with the [label] of its bottom bar.
  Future<void> openTab(WidgetTester tester, String label) async {
    await tester.tap(find.text(label));
    await tester.pump();
  }

  /// The inputs of the tab in front: the Network tab's title and
  /// url, or the Web page tab's address field. Only the tab showing
  /// is built, so each finder speaks for its own tab.
  Finder videoUrlField() => find.byType(TextField).at(1);
  Finder pageUrlField() => find.byType(TextField).at(0);

  testWidgets('empty url shows an error instead of opening the player',
      (WidgetTester tester) async {
    await pumpApp(tester);
    await openTab(tester, 'Network');

    // The field starts with an address of its own; an empty one
    // must still be refused.
    await tester.enterText(videoUrlField(), '');
    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    await tester.pump();

    expect(find.text('Enter a valid video url'), findsOneWidget);
    expect(find.byType(PlayerPage), findsNothing);
  });

  testWidgets('malformed url shows an error instead of opening the player',
      (WidgetTester tester) async {
    await pumpApp(tester);
    await openTab(tester, 'Network');

    await tester.enterText(videoUrlField(), 'not a url');
    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    await tester.pump();

    expect(find.text('Enter a valid video url'), findsOneWidget);
    expect(find.byType(PlayerPage), findsNothing);
  });

  testWidgets('the error clears while typing a new url',
      (WidgetTester tester) async {
    await pumpApp(tester);
    await openTab(tester, 'Network');

    await tester.enterText(videoUrlField(), '');
    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    await tester.pump();
    expect(find.text('Enter a valid video url'), findsOneWidget);

    await tester.enterText(videoUrlField(), 'https://example.com/a.mp4');
    await tester.pump();
    expect(find.text('Enter a valid video url'), findsNothing);
  });

  testWidgets('a valid url opens the player page', (WidgetTester tester) async {
    await pumpApp(tester);
    await openTab(tester, 'Network');

    // A missing scheme is completed with https://
    await tester.enterText(videoUrlField(), 'example.com/video.mp4');
    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    // Let the page transition finish.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(PlayerPage), findsOneWidget);
    expect(find.text('Enter a valid video url'), findsNothing);
  });

  testWidgets('folder page lists the entries it was given',
      (WidgetTester tester) async {
    await pumpPage(
      tester,
      SelectedFolderVideosPage(
        entries: [makeEntry('first.mp4'), makeEntry('second.mkv')],
      ),
    );

    expect(find.byType(ListTile), findsNWidgets(2));
    expect(find.text('first.mp4'), findsOneWidget);
    expect(find.text('second.mkv'), findsOneWidget);
  });

  testWidgets('tapping an entry opens the player for it',
      (WidgetTester tester) async {
    await pumpPage(
      tester,
      SelectedFolderVideosPage(entries: [makeEntry('movie.mp4')]),
    );

    await tester.tap(find.text('movie.mp4'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(PlayerPage), findsOneWidget);
  });

  testWidgets('folder page shows an empty state when there are no videos',
      (WidgetTester tester) async {
    await pumpPage(tester, const SelectedFolderVideosPage(entries: []));

    expect(find.byType(ListTile), findsNothing);
    expect(find.text('No videos found in this folder'), findsOneWidget);
  });

  test('folder name is derived from the picked location', () {
    expect(folderNameFromUri(Uri.parse('file:///C:/Users/Videos')), 'Videos');
    expect(folderNameFromUri(Uri.parse('file:///home/me/movies')), 'movies');
    expect(
      folderNameFromUri(Uri.parse(
        'content://com.example.provider/tree/primary%3ADCIM',
      )),
      'DCIM',
    );
    expect(
      folderNameFromUri(Uri.parse(
        'content://com.example.provider/tree/primary%3ADCIM%2FCamera',
      )),
      'Camera',
    );
    expect(folderNameFromUri(null), 'Folder');
  });

  test('saved folders are remembered without duplicates', () async {
    SharedPreferences.setMockInitialValues({});

    await rememberFolder(const SavedFolder(token: 'file:///a', name: 'A'));
    await rememberFolder(const SavedFolder(token: 'file:///b', name: 'B'));
    await rememberFolder(const SavedFolder(token: 'file:///a', name: 'A new'));

    final folders = await loadSavedFolders();
    expect(folders.map((folder) => folder.name), ['B', 'A new']);

    await forgetFolder('file:///b');
    expect(
      (await loadSavedFolders()).map((folder) => folder.name),
      ['A new'],
    );
  });

  test('watch history keeps one entry per video, newest first', () async {
    SharedPreferences.setMockInitialValues({});

    await WatchHistory.record(makeHistoryEntry('file:///v/one.mp4'));
    await WatchHistory.record(
      makeHistoryEntry('file:///v/two.mp4', positionMs: 2000),
    );
    await WatchHistory.record(
      makeHistoryEntry('file:///v/one.mp4', positionMs: 5000),
    );

    final history = await WatchHistory.load();
    expect(
      history.map((entry) => entry.uri),
      ['file:///v/one.mp4', 'file:///v/two.mp4'],
    );
    expect(history.first.positionMs, 5000);

    await WatchHistory.record(makeHistoryEntry('file:///v/one.mp4'));
    expect(await WatchHistory.load(), hasLength(2));
  });

  test('watch history keeps the page and the player settings', () async {
    SharedPreferences.setMockInitialValues({});

    await WatchHistory.record(
      WatchHistoryEntry(
        uri: 'https://cdn.example.com/trip/vacation.mp4',
        title: 'vacation.mp4',
        durationMs: 60000,
        positionMs: 12000,
        watchedAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        webPageUrl: 'https://example.com/watch',
        webPageTitle: 'Summer trip',
        settings: PlayerSettings(
          speed: 1.5,
          movieMode: false,
          zoom: 2,
          panX: 10,
          panY: -4,
        ),
      ),
    );

    final entry = (await WatchHistory.load()).single;
    expect(entry.webPageUrl, 'https://example.com/watch');
    expect(entry.webPageTitle, 'Summer trip');
    expect(entry.settings.speed, 1.5);
    expect(entry.settings.movieMode, false);
    expect(entry.settings.zoom, 2);
    expect(entry.settings.panX, 10);
    expect(entry.settings.panY, -4);
  });

  test('watch history reads entries saved without the newer keys', () async {
    // Written by an older version: no page, no settings in the row.
    SharedPreferences.setMockInitialValues({
      'watch_history': jsonEncode([
        {
          'uri': 'file:///v/old.mp4',
          'title': 'old.mp4',
          'durationMs': 60000,
          'positionMs': 5000,
          'watchedAt': 1700000000000,
        },
      ]),
    });

    final entry = (await WatchHistory.load()).single;
    expect(entry.webPageUrl, isNull);
    expect(entry.webPageTitle, isNull);
    expect(entry.settings.speed, 1);
    expect(entry.settings.movieMode, true);
    expect(entry.settings.zoom, 1);
    expect(entry.settings.panX, 0);
    expect(entry.settings.panY, 0);
  });

  test('watch progress resumes from the history except near the end', () {
    final watched = makeHistoryEntry('file:///v/one.mp4', positionMs: 120000);

    // The saved watch position is where playback continues.
    expect(watched.resumePositionMs(600000), 120000);
    // An unknown duration or nothing watched: start over.
    expect(watched.resumePositionMs(0), isNull);
    expect(
      makeHistoryEntry('file:///v/zero.mp4', positionMs: 0)
          .resumePositionMs(600000),
      isNull,
    );
    // Only the last ten seconds left: start over; a little further
    // back and the watch continues.
    expect(watched.resumePositionMs(125000), isNull);
    expect(watched.resumePositionMs(135000), 120000);
  });

  testWidgets('saved folders show as buttons under "Picked folders"',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({
      'picked_folders': jsonEncode([
        {'token': 'content://gone/a', 'name': 'Videos'},
        {'token': 'content://gone/b', 'name': 'Movies'},
      ]),
    });

    await pumpApp(tester);
    await tester.pumpAndSettle();

    expect(find.text('Picked folders'), findsOneWidget);
    expect(find.byType(OutlinedButton), findsNWidgets(2));
    expect(find.widgetWithText(OutlinedButton, 'Videos'), findsOneWidget);
    expect(find.widgetWithText(OutlinedButton, 'Movies'), findsOneWidget);
  });

  testWidgets('a saved folder without access shows a message',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({
      'picked_folders': jsonEncode([
        {'token': 'content://gone/folder', 'name': 'Gone'},
      ]),
    });

    await pumpApp(tester);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Gone'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));

    expect(find.byType(SnackBar), findsOneWidget);

    // Let the snackbar dismiss itself so no timer is left pending.
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('a folder remembered while the tab is open shows up',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});

    await pumpApp(tester);
    await tester.pumpAndSettle();
    expect(find.text('Picked folders'), findsNothing);

    // A pick writes through the provider, and the tab watching it
    // picks the new folder up without being told to reload.
    final container = ProviderScope.containerOf(
      tester.element(find.byType(FolderTab)),
      listen: false,
    );
    await container
        .read(savedFoldersProvider.notifier)
        .remember(const SavedFolder(token: 'file:///films', name: 'Films'));
    await tester.pumpAndSettle();

    expect(find.text('Picked folders'), findsOneWidget);
    expect(find.widgetWithText(OutlinedButton, 'Films'), findsOneWidget);
  });

  testWidgets('the history tab shows the watch history',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});

    await pumpApp(tester);
    await openTab(tester, 'History');
    await tester.pumpAndSettle();

    expect(find.text('No watch history yet'), findsOneWidget);
  });

  testWidgets('history tab shows thumbnail, duration and watch position',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({
      'watch_history': jsonEncode([
        {
          'uri': 'file:///videos/movie.mp4',
          'title': 'movie.mp4',
          'durationMs': 3723000, // 1:02:03
          'positionMs': 2712000, // 0:45:12
          'watchedAt': 1700000000000,
        },
      ]),
    });

    await pumpApp(tester);
    await openTab(tester, 'History');
    await tester.pumpAndSettle();

    expect(find.byType(ListTile), findsOneWidget);
    expect(find.text('movie.mp4'), findsOneWidget);
    expect(find.text('1:02:03 • last at 0:45:12'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    // No thumbnail can be generated in a test: the tile falls back to an icon.
    expect(find.byIcon(Icons.video_file_outlined), findsOneWidget);
    // Nothing was saved about a page: no "via" line.
    expect(find.textContaining('via '), findsNothing);
  });

  testWidgets('history tile names the page the video came from',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({
      'watch_history': jsonEncode([
        {
          'uri': 'https://cdn.example.com/trip/vacation.mp4',
          'title': 'vacation.mp4',
          'durationMs': 60000,
          'positionMs': 5000,
          'watchedAt': 1700000000000,
          'webPageUrl': 'https://example.com/watch',
          'webPageTitle': 'Summer trip',
        },
      ]),
    });

    await pumpApp(tester);
    await openTab(tester, 'History');
    await tester.pumpAndSettle();

    expect(find.text('vacation.mp4'), findsOneWidget);
    expect(find.text('via Summer trip'), findsOneWidget);
  });

  testWidgets('a watch recorded while the history tab is open shows up',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});

    await pumpApp(tester);
    await openTab(tester, 'History');
    await tester.pumpAndSettle();
    expect(find.text('No watch history yet'), findsOneWidget);

    // The player records through the same provider, so the newest
    // watch appears here with no reload of the tab.
    final container = ProviderScope.containerOf(
      tester.element(find.byType(HistoryTab)),
      listen: false,
    );
    await container
        .read(watchHistoryProvider.notifier)
        .record(makeHistoryEntry('file:///v/new.mp4'));
    await tester.pumpAndSettle();

    expect(find.text('No watch history yet'), findsNothing);
    expect(find.text('new.mp4'), findsOneWidget);
    expect(find.text('0:01:00 • last at 0:00:01'), findsOneWidget);
  });

  testWidgets('tapping a history entry opens the player for it',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({
      'watch_history': jsonEncode([
        {
          'uri': 'file:///videos/movie.mp4',
          'title': 'movie.mp4',
          'durationMs': 3723000,
          'positionMs': 2712000,
          'watchedAt': 1700000000000,
        },
      ]),
    });

    await pumpApp(tester);
    await openTab(tester, 'History');
    await tester.pumpAndSettle();

    await tester.tap(find.text('movie.mp4'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(PlayerPage), findsOneWidget);
  });

  // --------------------------------------------------------------- browser

  /// Pumps the app on the browser tab of the landing page. [prefs]
  /// seeds what the last run remembered (the browser history).
  Future<void> openBrowser(
    WidgetTester tester, {
    Map<String, Object> prefs = const {},
  }) async {
    SharedPreferences.setMockInitialValues(prefs);
    await pumpApp(tester);
    await tester.pumpAndSettle();
    await openTab(tester, 'Web page');
    await tester.pumpAndSettle();
  }

  /// The browser's state, where a reported video request, a system
  /// back press or the menu would land.
  WebPageTabState browserState(WidgetTester tester) =>
      tester.state<WebPageTabState>(find.byType(WebPageTab));

  testWidgets('the web page tab is a browser', (WidgetTester tester) async {
    await openBrowser(tester);

    // A strip of open pages, an address field and the nav buttons.
    expect(find.byKey(const ValueKey('browser-tab-0')), findsOneWidget);
    expect(find.byTooltip('New tab'), findsOneWidget);
    expect(find.byTooltip('Back'), findsOneWidget);
    expect(find.byTooltip('Forward'), findsOneWidget);
    expect(find.byTooltip('Reload'), findsOneWidget);
    expect(pageUrlField(), findsOneWidget);
    // No web view can run in widget tests: the chrome says so.
    expect(
      find.text('The browser runs inside the Android app'),
      findsOneWidget,
    );
  });

  test('the omnibox opens an address or searches google', () {
    expect(
      browserTargetUri('example.com/watch')?.toString(),
      'https://example.com/watch',
    );
    expect(
      browserTargetUri('localhost:8080')?.toString(),
      'https://localhost:8080',
    );
    expect(
      browserTargetUri('cats and dogs')?.toString(),
      'https://www.google.com/search?q=cats+and+dogs',
    );
    expect(
      browserTargetUri('flutter')?.toString(),
      'https://www.google.com/search?q=flutter',
    );
    expect(browserTargetUri('   '), isNull);
  });

  testWidgets('typing an address in the omnibox shows where it goes',
      (WidgetTester tester) async {
    await openBrowser(tester);

    await tester.enterText(pageUrlField(), 'example.com/watch');
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pump();

    expect(find.text('https://example.com/watch'), findsOneWidget);
  });

  testWidgets('tabs can be opened, switched and closed',
      (WidgetTester tester) async {
    await openBrowser(tester);

    await tester.tap(find.byTooltip('New tab'));
    await tester.pump();
    expect(find.byKey(const ValueKey('browser-tab-1')), findsOneWidget);

    // Switching between the open pages works with the chips.
    await tester.tap(find.byKey(const ValueKey('browser-tab-0')));
    await tester.pump();
    expect(find.byKey(const ValueKey('browser-tab-0')), findsOneWidget);

    // Closing the newest tab leaves the first one alone.
    await tester.tap(find.byTooltip('Close tab').last);
    await tester.pump();
    expect(find.byKey(const ValueKey('browser-tab-1')), findsNothing);
    expect(find.byKey(const ValueKey('browser-tab-0')), findsOneWidget);
  });

  testWidgets('switching landing tabs away and back leaves the browser alone',
      (WidgetTester tester) async {
    await openBrowser(tester);

    // Two pages open, the newest one in front...
    await tester.tap(find.byTooltip('New tab'));
    await tester.pump();
    expect(find.byKey(const ValueKey('browser-tab-1')), findsOneWidget);

    // ...an address left in the field, and an offer up on the page
    // in front — which is the newest one, so it belongs to it alone.
    await tester.enterText(pageUrlField(), 'example.com/watch');
    await tester.pump();
    browserState(tester).debugShowVideoOffer('https://cdn.example.com/a.mp4');
    await tester.pump();
    expect(find.byKey(const ValueKey('video-offer-toast')), findsOneWidget);

    // Another tab of the landing page takes the screen.
    await openTab(tester, 'Downloads');
    await tester.pumpAndSettle();
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      3,
    );
    // The browser is off stage, not torn down: its pages are still
    // in the tree, they simply are not showing.
    expect(find.byKey(const ValueKey('browser-tab-1')), findsNothing);
    expect(
      find.byKey(const ValueKey('browser-tab-1'), skipOffstage: false),
      findsOneWidget,
    );

    // Back on the browser tab: both pages are still open, the newest
    // one is still the one in front with its offer, and the address
    // is still in the field.
    await openTab(tester, 'Web page');
    await tester.pumpAndSettle();
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      2,
    );
    expect(find.byKey(const ValueKey('browser-tab-0')), findsOneWidget);
    expect(find.byKey(const ValueKey('browser-tab-1')), findsOneWidget);
    expect(find.byKey(const ValueKey('video-offer-toast')), findsOneWidget);
    expect(
      tester.widget<TextField>(pageUrlField()).controller!.text,
      'example.com/watch',
    );

    // The pages are still live: switching between them still moves
    // the offer with the tab it was found on.
    await tester.tap(find.byKey(const ValueKey('browser-tab-0')));
    await tester.pump();
    expect(find.byKey(const ValueKey('video-offer-toast')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('browser-tab-1')));
    await tester.pump();
    expect(find.byKey(const ValueKey('video-offer-toast')), findsOneWidget);
  });

  testWidgets('ad blocking can be switched off and on',
      (WidgetTester tester) async {
    await openBrowser(tester);

    // The switch lives in the strip's menu: on by default, so the
    // menu says so and carries the filled shield.
    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    expect(find.text('Block ads: on'), findsOneWidget);
    expect(find.byIcon(Icons.shield), findsOneWidget);

    await tester.tap(find.text('Block ads: on'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    expect(find.text('Block ads: off'), findsOneWidget);
    expect(find.byIcon(Icons.shield_outlined), findsOneWidget);
    expect(find.byIcon(Icons.shield), findsNothing);

    // And back on again.
    await tester.tap(find.text('Block ads: off'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    expect(find.text('Block ads: on'), findsOneWidget);
    expect(find.byIcon(Icons.shield), findsOneWidget);
  });

  testWidgets('the browser menu holds the blocker, history and share',
      (WidgetTester tester) async {
    await openBrowser(tester);

    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();

    expect(find.byType(PopupMenuItem<String>), findsNWidgets(3));
    expect(find.text('Block ads: on'), findsOneWidget);
    expect(
      find.widgetWithText(PopupMenuItem<String>, 'History'),
      findsOneWidget,
    );
    expect(find.text('Share'), findsOneWidget);
  });

  testWidgets('the menu hands the page address to Android share',
      (WidgetTester tester) async {
    await openBrowser(tester);
    final shared = <MethodCall>[];
    const channel = MethodChannel('movie_player/share');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (call) async {
        shared.add(call);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );

    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Share'));
    await tester.pumpAndSettle();

    expect(shared, hasLength(1));
    expect(shared.single.method, 'share');
    expect(
      (shared.single.arguments as Map<Object?, Object?>)['text'],
      'https://www.google.com',
    );
    // The share sheet is Android's, so nothing of it shows here.
    expect(find.byType(PlayerPage), findsNothing);
  });

  testWidgets('the history sheet says so when nothing was visited',
      (WidgetTester tester) async {
    await openBrowser(tester);

    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(PopupMenuItem<String>, 'History'));
    await tester.pumpAndSettle();

    expect(find.text('No pages visited yet'), findsOneWidget);
    expect(find.text('Clear'), findsNothing);
  });

  testWidgets('the history sheet lists what the last run visited',
      (WidgetTester tester) async {
    await openBrowser(
      tester,
      prefs: {
        'browser_history': jsonEncode([
          {
            'url': 'https://example.com/watch',
            'title': 'Watch movies',
            'at': DateTime.now().millisecondsSinceEpoch,
          },
          {
            'url': 'https://flutter.dev',
            'title': '',
            'at': DateTime.now()
                .subtract(const Duration(hours: 3))
                .millisecondsSinceEpoch,
          },
        ]),
      },
    );

    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(PopupMenuItem<String>, 'History'));
    await tester.pumpAndSettle();

    expect(find.text('Watch movies'), findsOneWidget);
    // A page that never reported a title shows its host instead.
    expect(find.text('flutter.dev · 3 h ago'), findsOneWidget);
    expect(find.text('Clear'), findsOneWidget);
  });

  testWidgets('back steps the browser instead of leaving the app',
      (WidgetTester tester) async {
    await openBrowser(tester);
    final platform = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        platform.add(call);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null),
    );

    // The page in front has a previous link, so back goes into it
    // and the app stays where it is.
    browserState(tester).debugSetCanGoBack(true);
    await tester.binding.handlePopRoute();
    await tester.pump();

    expect(platform, isEmpty);
    expect(find.byType(HomePage), findsOneWidget);
    expect(find.byType(PlayerPage), findsNothing);
  });

  testWidgets('back goes to the first tab when the page has no history',
      (WidgetTester tester) async {
    await openBrowser(tester);
    final platform = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        platform.add(call);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null),
    );

    await tester.binding.handlePopRoute();
    await tester.pump();

    // No previous link: back lands on the first tab (Folder) instead
    // of leaving the app.
    expect(platform, isEmpty);
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      0,
    );
    expect(find.text('Play videos from folder'), findsOneWidget);
    expect(find.byType(HomePage), findsOneWidget);
  });

  testWidgets('back from another tab goes to the first tab',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await pumpApp(tester);
    await tester.pumpAndSettle();
    await openTab(tester, 'Downloads');
    await tester.pumpAndSettle();

    final platform = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        platform.add(call);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null),
    );

    await tester.binding.handlePopRoute();
    await tester.pump();

    expect(platform, isEmpty);
    expect(
      tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      0,
    );
    expect(find.text('Play videos from folder'), findsOneWidget);
  });

  testWidgets('back on the first tab leaves the app',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await pumpApp(tester);
    await tester.pumpAndSettle();

    final platform = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        platform.add(call);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null),
    );

    await tester.binding.handlePopRoute();
    await tester.pump();

    // Already on the first tab of the first route: nothing to pop, so
    // the app leaves.
    expect(
      platform.map((call) => call.method),
      contains('SystemNavigator.pop'),
    );
    expect(find.byType(HomePage), findsOneWidget);
  });

  // ------------------------------------------------------------ video offer

  testWidgets('a video the page loads is offered at the bottom',
      (WidgetTester tester) async {
    await openBrowser(tester);

    // No video found yet: no offer card.
    expect(find.byKey(const ValueKey('video-offer-toast')), findsNothing);

    browserState(tester).debugShowVideoOffer(
      'https://cdn.example.com/movies/the-thing.mp4?token=abc',
    );
    await tester.pump();

    // The offer names the video — host and last node, no scheme or
    // query — with dismiss and play buttons to its right.
    expect(find.byKey(const ValueKey('video-offer-toast')), findsOneWidget);
    expect(find.text('Play This Video?'), findsOneWidget);
    expect(
        find.text(
            displayVideoUrl('https://cdn.example.com/movies/the-thing.mp4')),
        findsOneWidget);
    expect(find.byTooltip('Dismiss'), findsOneWidget);
    expect(find.byIcon(Icons.play_circle_fill_rounded), findsOneWidget);
    expect(find.byTooltip('Play'), findsOneWidget);
  });

  testWidgets('playing the offered video opens the player',
      (WidgetTester tester) async {
    await openBrowser(tester);

    browserState(tester)
        .debugShowVideoOffer('https://cdn.example.com/movies/the-thing.mp4');
    await tester.pump();

    await tester.tap(find.byTooltip('Play'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(PlayerPage), findsOneWidget);
    // The offer was used up, not left behind under the player.
    expect(
      find.byKey(const ValueKey('video-offer-toast'), skipOffstage: false),
      findsNothing,
    );
  });

  testWidgets('the offer is remembered per tab', (WidgetTester tester) async {
    await openBrowser(tester);

    browserState(tester).debugShowVideoOffer('https://cdn.example.com/a.mp4');
    await tester.pump();
    expect(find.byKey(const ValueKey('video-offer-toast')), findsOneWidget);

    // A fresh page has nothing offered yet.
    await tester.tap(find.byTooltip('New tab'));
    await tester.pump();
    expect(find.byKey(const ValueKey('video-offer-toast')), findsNothing);

    // Back to the first page: its offer is still up.
    await tester.tap(find.byKey(const ValueKey('browser-tab-0')));
    await tester.pump();
    expect(find.byKey(const ValueKey('video-offer-toast')), findsOneWidget);
    expect(find.text(displayVideoUrl('https://cdn.example.com/a.mp4')),
        findsOneWidget);
  });

  testWidgets('dismissing hides the card but keeps the video listed',
      (WidgetTester tester) async {
    await openBrowser(tester);

    browserState(tester).debugShowVideoOffer(
      'https://cdn.example.com/movies/the-thing.mp4',
    );
    await tester.pump();

    await tester.tap(find.byTooltip('Dismiss'));
    await tester.pump();
    expect(find.byKey(const ValueKey('video-offer-toast')), findsNothing);

    // The badge counts it anyway...
    expect(find.text('1'), findsOneWidget);
    expect(find.byTooltip('Found videos'), findsOneWidget);

    // ...and the list behind the badge still holds it; tapping it
    // plays it in the app's player.
    await tester.tap(find.byTooltip('Found videos'));
    await tester.pumpAndSettle();
    expect(find.text('Found videos'), findsOneWidget);
    expect(
      find.text(
          displayVideoUrl('https://cdn.example.com/movies/the-thing.mp4')),
      findsOneWidget,
    );

    await tester.tap(find
        .text(displayVideoUrl('https://cdn.example.com/movies/the-thing.mp4')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(PlayerPage), findsOneWidget);
  });

  testWidgets('the newest find is offered and all are listed',
      (WidgetTester tester) async {
    await openBrowser(tester);

    browserState(tester).debugShowVideoOffer('https://cdn.example.com/a.mp4');
    await tester.pump();
    browserState(tester).debugShowVideoOffer('https://cdn.example.com/b.mp4');
    await tester.pump();

    // The card always shows the last found video, the first is only
    // on the list behind the badge.
    expect(find.text(displayVideoUrl('https://cdn.example.com/a.mp4')),
        findsNothing);
    expect(find.text(displayVideoUrl('https://cdn.example.com/b.mp4')),
        findsOneWidget);
    expect(find.text('2'), findsOneWidget);

    await tester.tap(find.byTooltip('Found videos'));
    await tester.pumpAndSettle();
    expect(find.text('Found videos'), findsOneWidget);
    expect(find.text(displayVideoUrl('https://cdn.example.com/a.mp4')),
        findsOneWidget);
    // Both are listed, the offered one among them.
    expect(find.byType(ListTile), findsNWidgets(2));
  });

  // ----------------------------------------------------------- downloads

  testWidgets('the offer can be downloaded from the card',
      (WidgetTester tester) async {
    await openBrowser(tester);

    browserState(tester).debugShowVideoOffer(
      'https://cdn.example.com/movies/the-thing.mp4',
    );
    await tester.pump();

    await tester.tap(find.byTooltip('Download'));
    await tester.pumpAndSettle();

    // The card stays up (it still plays or dismisses) and the
    // download is on the list with the name of its last path node.
    expect(find.byKey(const ValueKey('video-offer-toast')), findsOneWidget);
    expect(DownloadManager.instance.entries, hasLength(1));
    expect(DownloadManager.instance.entries.single.fileName, 'the-thing.mp4');
    expect(DownloadManager.instance.entries.single.pageTitle, isNull);
  });

  testWidgets('every found video can be downloaded from the list',
      (WidgetTester tester) async {
    await openBrowser(tester);

    browserState(tester).debugShowVideoOffer('https://cdn.example.com/a.mp4');
    await tester.pump();
    browserState(tester).debugShowVideoOffer('https://cdn.example.com/b.mp4');
    await tester.pump();

    await tester.tap(find.byTooltip('Found videos'));
    await tester.pumpAndSettle();

    // One download button per row, the card's own one behind the
    // sheet not counted.
    final buttons = find.descendant(
      of: find.byType(ListTile),
      matching: find.byTooltip('Download'),
    );
    expect(buttons, findsNWidgets(2));

    await tester.tap(buttons.first);
    await tester.pumpAndSettle();

    // The sheet closes and the row's video — the newest, on top —
    // goes to the downloader.
    expect(find.text('Found videos'), findsNothing);
    expect(DownloadManager.instance.entries, hasLength(1));
    expect(DownloadManager.instance.entries.single.fileName, 'b.mp4');
  });

  testWidgets('a stream download asks which quality first',
      (WidgetTester tester) async {
    // The sheet comes from a manifest the test's own server is not
    // going to read: the manager is handed the answers.
    DownloadManager.install(
      DownloadManager(
        directory: downloadDirs.last,
        runner: (entry) async {},
        inspector: (url) async => DownloadInspection(
          url: url,
          fileName: 'master.ts',
          options: const [
            DownloadOption(
              url: 'https://cdn.example.com/hi.m3u8',
              label: '1080p',
              detail: '2000 kbps',
            ),
            DownloadOption(
              url: 'https://cdn.example.com/lo.m3u8',
              label: '360p',
              detail: '400 kbps',
            ),
          ],
        ),
      ),
    );
    await openBrowser(tester);
    browserState(tester)
        .debugShowVideoOffer('https://cdn.example.com/master.m3u8');
    await tester.pump();

    await tester.tap(find.byTooltip('Download'));
    await tester.pumpAndSettle();

    // Nothing is queued until a quality is picked.
    expect(find.text('Choose quality'), findsOneWidget);
    expect(find.text('1080p'), findsOneWidget);
    expect(find.text('2000 kbps'), findsOneWidget);
    expect(DownloadManager.instance.entries, isEmpty);

    await tester.tap(find.text('1080p'));
    await tester.pumpAndSettle();

    // The picked variant's address is what is fetched, under a name
    // that says which quality it is.
    expect(find.text('Choose quality'), findsNothing);
    final entry = DownloadManager.instance.entries.single;
    expect(entry.url, 'https://cdn.example.com/hi.m3u8');
    expect(entry.fileName, 'master 1080p.ts');
  });

  testWidgets('backing out of the quality sheet downloads nothing',
      (WidgetTester tester) async {
    DownloadManager.install(
      DownloadManager(
        directory: downloadDirs.last,
        runner: (entry) async {},
        inspector: (url) async => DownloadInspection(
          url: url,
          fileName: 'movie.mp4',
          options: const [
            DownloadOption(url: 'https://cdn.example.com/a.mp4', label: '720p'),
          ],
        ),
      ),
    );
    await openBrowser(tester);
    browserState(tester)
        .debugShowVideoOffer('https://cdn.example.com/movie.mpd');
    await tester.pump();

    await tester.tap(find.byTooltip('Download'));
    await tester.pumpAndSettle();
    expect(find.text('Choose quality'), findsOneWidget);

    // The back gesture / scrim closes the sheet without a pick.
    final navigator =
        tester.state<NavigatorState>(find.byType(Navigator).first);
    navigator.pop();
    await tester.pumpAndSettle();

    expect(find.text('Choose quality'), findsNothing);
    expect(DownloadManager.instance.entries, isEmpty);
  });

  testWidgets('a row opens its details, threads and address included',
      (WidgetTester tester) async {
    DownloadManager.install(
      DownloadManager(
        directory: downloadDirs.last,
        runner: (entry) async {
          // What a plan looks like when it has just been cut: two
          // ranged pieces, one of them already on disk.
          entry
            ..chunks = 2
            ..totalBytes = 2 * 1024 * 1024
            ..doneBytes = 600 * 1024;
          entry.pieces
            ..add(
              PieceState(index: 0, wanted: 1024 * 1024)
                ..have = 1024 * 1024
                ..done = true
                ..range = 'bytes=0-1048575',
            )
            ..add(
              PieceState(index: 1, wanted: 1024 * 1024)
                ..have = 600 * 1024
                ..active = true
                ..range = 'bytes=1048576-2097151',
            );
        },
      ),
    );
    final manager = DownloadManager.instance;
    await manager.start(
      'https://cdn.example.com/movies/the-thing.mp4',
      pageTitle: 'Some Show',
    );
    await pumpApp(tester);
    await openTab(tester, 'Downloads');
    await tester.pump();

    // Collapsed: the row is only its name, status line and buttons.
    expect(find.text('Status'), findsNothing);

    await tester.tap(find.text('the-thing.mp4'));
    await tester.pump();

    expect(find.text('Status'), findsOneWidget);
    expect(find.text('Threads'), findsOneWidget);
    expect(find.text('2 pieces, 1 going'), findsOneWidget);
    expect(find.text('Saved to'), findsOneWidget);
    expect(find.text('From'), findsOneWidget);
    expect(find.text('Some Show'), findsOneWidget);
    expect(
      find.text(
        displayVideoUrl('https://cdn.example.com/movies/the-thing.mp4'),
      ),
      findsOneWidget,
    );

    // Only the thread fetching right now gets a line of its own —
    // a stream can be thousands of segments long — and what is
    // finished or waiting is a count instead.
    expect(find.text('#2'), findsOneWidget);
    expect(find.text('bytes=1048576-2097151'), findsOneWidget);
    expect(find.text('600 KB / 1.0 MB'), findsOneWidget);
    expect(find.text('Going'), findsOneWidget);
    expect(find.text('1 done, 0 waiting'), findsOneWidget);

    expect(find.text('#1'), findsNothing);
    expect(find.text('Done'), findsNothing);
    expect(find.text('bytes=0-1048575'), findsNothing);
    expect(find.text('1.0 MB / 1.0 MB'), findsNothing);

    // Tapping it again folds the details away.
    await tester.tap(find.text('the-thing.mp4'));
    await tester.pump();
    expect(find.text('Status'), findsNothing);
  });

  testWidgets('the downloads tab lists what is waiting and clears it',
      (WidgetTester tester) async {
    await openBrowser(tester);
    browserState(tester).debugShowVideoOffer(
      'https://cdn.example.com/movies/the-thing.mp4',
    );
    await tester.pump();
    await tester.tap(find.byTooltip('Download'));
    await tester.pumpAndSettle();

    await openTab(tester, 'Downloads');
    await tester.pump();

    expect(find.text('the-thing.mp4'), findsOneWidget);
    expect(find.text('Waiting…'), findsOneWidget);
    expect(find.byTooltip('Pause'), findsOneWidget);
    expect(find.byTooltip('Delete'), findsOneWidget);

    // Deleting takes it off the list and the tab is empty again.
    await tester.tap(find.byTooltip('Delete'));
    await tester.pump();
    expect(find.text('the-thing.mp4'), findsNothing);
    expect(find.text('No downloads yet'), findsOneWidget);
  });

  testWidgets('the new download field starts with the clipboard link',
      (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    // What copying in another app usually leaves behind: a sentence
    // with a link somewhere inside it.
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async => call.method == 'Clipboard.getData'
          ? <String, dynamic>{
              'text': 'Watch https://cdn.example.com/film.mp4 !',
            }
          : null,
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null),
    );

    await pumpApp(tester);
    await openTab(tester, 'Downloads');
    await tester.pumpAndSettle();

    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller!.text, 'https://cdn.example.com/film.mp4');
  });

  testWidgets('the new download field starts a download from its address',
      (WidgetTester tester) async {
    DownloadManager.install(
      DownloadManager(
        directory: downloadDirs.last,
        runner: (entry) async {},
        inspector: (url) async => DownloadInspection(
          url: url,
          fileName: 'clip.mp4',
          options: const [],
        ),
      ),
    );
    await pumpApp(tester);
    await openTab(tester, 'Downloads');
    await tester.pump();

    await tester.enterText(
      find.byType(TextField),
      'https://cdn.example.com/clip.mp4',
    );
    await tester.tap(find.text('Download'));
    await tester.pumpAndSettle();

    expect(DownloadManager.instance.entries, hasLength(1));
    expect(DownloadManager.instance.entries.single.fileName, 'clip.mp4');
  });

  testWidgets('an address that is not a url is refused, not downloaded',
      (WidgetTester tester) async {
    await pumpApp(tester);
    await openTab(tester, 'Downloads');
    await tester.pump();

    await tester.enterText(find.byType(TextField), 'not a url');
    await tester.tap(find.text('Download'));
    await tester.pump();

    expect(find.text('Enter a valid video url'), findsOneWidget);
    expect(DownloadManager.instance.entries, isEmpty);
  });

  // ------------------------------------------------------------- network

  testWidgets('a typed url is still there when the network tab comes back',
      (WidgetTester tester) async {
    await pumpApp(tester);
    await openTab(tester, 'Network');

    await tester.enterText(videoUrlField(), 'https://example.com/mine.mp4');
    await tester.pump();

    await openTab(tester, 'Folder');
    await tester.pump();
    await openTab(tester, 'Network');
    await tester.pump();

    expect(
      tester.widget<TextField>(videoUrlField()).controller!.text,
      'https://example.com/mine.mp4',
    );
  });

  // ------------------------------------------------------ shared into app

  /// Simulates Android sending a shared link over the platform channel.
  Future<void> shareLink(WidgetTester tester, String link) async {
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'movie_player/shared_link',
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('onSharedLink', link),
      ),
      (_) {},
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  }

  test('shared links are recognised from browser text', () {
    expect(
      parseSharedLink('https://cdn.example.com/v.mp4')?.toString(),
      'https://cdn.example.com/v.mp4',
    );
    // A sentence around the link: the first url wins, without punctuation.
    expect(
      parseSharedLink('Watch https://cdn.example.com/v.mp4 !')?.toString(),
      'https://cdn.example.com/v.mp4',
    );
    // A shared host without a scheme still counts.
    expect(
      parseSharedLink('example.com/v.mp4')?.toString(),
      'https://example.com/v.mp4',
    );
    // Local videos opened from a file manager.
    expect(
      parseSharedLink('content://media/external/video/media/7')?.scheme,
      'content',
    );
    expect(parseSharedLink('just some words'), isNull);
    expect(parseSharedLink(''), isNull);
  });

  test('the link type decides between playing and scanning', () {
    expect(isDirectVideoLink(Uri.parse('https://a.com/v.mp4')), isTrue);
    expect(isDirectVideoLink(Uri.parse('https://a.com/v.mp4?x=1')), isTrue);
    expect(isDirectVideoLink(Uri.parse('content://media/video/1')), isTrue);
    expect(isDirectVideoLink(Uri.parse('https://a.com/episode/1')), isFalse);
  });

  testWidgets('a shared video link opens the player',
      (WidgetTester tester) async {
    await pumpApp(tester);
    await tester.pumpAndSettle();

    await shareLink(tester, 'https://cdn.example.com/movie.mp4');

    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(PlayerPage), findsOneWidget);
  });

  testWidgets('a shared web page link is ignored for now',
      (WidgetTester tester) async {
    await pumpApp(tester);
    await tester.pumpAndSettle();

    await shareLink(tester, 'https://example.com/episode/1');
    await tester.pump(const Duration(milliseconds: 400));

    // No player opens and the landing page stays on its first tab.
    expect(find.byType(PlayerPage), findsNothing);
    expect(find.text('Play videos from folder'), findsOneWidget);
  });
}
