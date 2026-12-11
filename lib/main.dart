import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:movie_player/download_manager.dart';
import 'package:movie_player/pages/home/home_page.dart';
import 'package:movie_player/pages/player/player_page.dart';
import 'package:movie_player/link_parser.dart';
import 'package:movie_player/state/app_providers.dart';
import 'package:path_provider/path_provider.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // Every provider in the app hangs off this scope; tests pump their
  // own with overrides (see pumpApp in widget_test.dart).
  runApp(const ProviderScope(child: MoviePlayer()));
}

/// Where Android sends the links shared into (or opened with) the app.
const sharedLinkChannel = MethodChannel('movie_player/shared_link');

class MoviePlayer extends ConsumerStatefulWidget {
  const MoviePlayer({super.key});

  @override
  ConsumerState<MoviePlayer> createState() => _MoviePlayerState();
}

class _MoviePlayerState extends ConsumerState<MoviePlayer> {
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();

  @override
  void initState() {
    super.initState();
    _receiveSharedLinks();
    _prepareDownloads();
  }

  /// Points the downloader at a folder it may write to and loads
  /// whatever was left there last run. The app-specific Downloads
  /// folder needs no permission; without one (tests, a platform
  /// without path_provider) downloads simply cannot start.
  Future<void> _prepareDownloads() async {
    Directory? dir;
    try {
      dir = await getDownloadsDirectory();
    } catch (_) {
      // No path provider here (tests, desktop): try the next one.
    }
    if (dir == null) {
      try {
        dir = await getApplicationDocumentsDirectory();
      } catch (_) {
        // Nowhere to put files — downloads will say so themselves.
      }
    }
    if (dir == null) return;
    DownloadManager.install(DownloadManager(directory: dir));
  }

  /// Listens for the links Android sends over [sharedLinkChannel]: the one
  /// that opened the app, and every later share while it is running.
  Future<void> _receiveSharedLinks() async {
    sharedLinkChannel.setMethodCallHandler((call) async {
      if (call.method == 'onSharedLink') {
        _handleSharedLink((call.arguments as String?) ?? '');
      }
    });

    try {
      final initial =
          await sharedLinkChannel.invokeMethod<String>('getInitialLink');
      if (initial != null) _handleSharedLink(initial);
    } catch (_) {
      // Not running on Android (tests, desktop): no shared links arrive.
    }
  }

  /// Opens a shared video right away.
  ///
  /// A shared web page is ignored for now: the browser tab will take
  /// it over in a later step.
  void _handleSharedLink(String raw) {
    final link = parseSharedLink(raw);
    if (link == null || !isDirectVideoLink(link)) return;

    void open() {
      if (!mounted) return;
      _navigatorKey.currentState?.push(
        MaterialPageRoute(
          builder: (_) => PlayerPage(videoUri: link),
        ),
      );
    }

    if (_navigatorKey.currentState != null) {
      open();
    } else {
      // The app is still starting: the first frame creates the routes.
      WidgetsBinding.instance.addPostFrameCallback((_) => open());
    }
  }

  @override
  Widget build(BuildContext context) {
    final themeMode = ref.watch(themeModeProvider);

    return MaterialApp(
      title: 'MPlayer',
      debugShowCheckedModeBanner: false,
      navigatorKey: _navigatorKey,
      themeMode: themeMode,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.deepPurple),
        useMaterial3: true,
      ),
      darkTheme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.deepPurple,
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      home: const HomePage(),
    );
  }
}
