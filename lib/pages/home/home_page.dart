import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:movie_player/pages/home/tabs/downloads_tab.dart';
import 'package:movie_player/pages/home/tabs/folder_tab.dart';
import 'package:movie_player/pages/home/tabs/history_tab.dart';
import 'package:movie_player/pages/home/tabs/network_tab.dart';
import 'package:movie_player/pages/home/tabs/web_page_tab.dart';
import 'package:movie_player/state/app_providers.dart';
import 'package:movie_player/state/browser_provider.dart';

/// The landing page: a bottom navigation bar over the five tab views —
/// pick a folder, play a network video, browse the web, manage
/// downloads and the watch history.
///
/// The "MPlayer" app bar belongs to the first tab only; the other tabs
/// take the full height (the web page tab turns it into a floating
/// browser bar instead).
///
/// Only the tab in front is built: switching builds the next one and
/// lets the previous go — nothing is stacked behind the tab showing,
/// so a tab starts fresh when you come back to it. The browser is the
/// one exception: once its tab has been opened it stays in the tree
/// for the rest of the run and merely steps off stage
/// ([Offstage]) while another tab is in front, so the pages it holds
/// — and everything around them — survive a switch away and back
/// ([BrowserState.live]).
///
/// Which tab is showing lives in [homeTabProvider] rather than in this
/// state: the page rebuilds freely and anything else in the app can
/// move to a tab.
///
/// The system back button belongs to the browser first: while the
/// "Web page" tab has a previous link, back steps into it. With no
/// previous link (or on any other tab) back goes to the first tab —
/// the Folder one — and only a press on that first tab leaves the
/// app ([WebPageTabState.goBack]).
class HomePage extends ConsumerStatefulWidget {
  const HomePage({super.key});

  @override
  ConsumerState<HomePage> createState() => _HomePageState();
}

class _HomePageState extends ConsumerState<HomePage> {
  /// The first tab, "Folder": back always lands here first.
  static const _folderTabIndex = 0;

  /// Index of the "Web page" tab in the destinations below, where
  /// the system back button hands over to the browser.
  static const _webTabIndex = 2;

  /// The browser, so back can ask it for a previous link.
  final GlobalKey<WebPageTabState> _webKey = GlobalKey<WebPageTabState>();

  @override
  Widget build(BuildContext context) {
    final tabIndex = ref.watch(homeTabProvider);

    // Picking the browser's tab for the first time brings the browser
    // into the tree; from then on it never leaves it again.
    ref.listen(homeTabProvider, (previous, next) {
      if (next == _webTabIndex) ref.read(browserProvider.notifier).markLive();
    });

    // Built once the browser has been opened — or the moment its tab
    // is in front — and kept from then on.
    final browserLive =
        ref.watch(browserProvider.select((state) => state.live)) ||
            tabIndex == _webTabIndex;

    return PopScope(
      // Nothing pops this route by itself: [_handleBack] decides
      // what every press of the system back button does.
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        _handleBack();
      },
      child: Scaffold(
        // The app bar belongs to the folder tab only; the other tabs
        // make the full height their own.
        appBar: tabIndex == _folderTabIndex
            ? AppBar(
                title: const Text('MPlayer'),
                centerTitle: true,
                actions: [
                  IconButton(
                    onPressed: () =>
                        ref.read(themeModeProvider.notifier).toggle(),
                    icon: Icon(
                      Theme.of(context).brightness == Brightness.dark
                          ? Icons.light_mode_rounded
                          : Icons.dark_mode_rounded,
                    ),
                    tooltip: 'Toggle theme',
                  ),
                ],
              )
            : null,
        // Without an app bar the body keeps the status bar padding, so
        // it must consume it here (a no-op behind the app bar).
        body: SafeArea(
          top: true,
          bottom: false,
          child: Stack(
            fit: StackFit.expand,
            children: [
              // The tab in front — the browser has a layer of its own
              // below, so this is nothing while it shows.
              switch (tabIndex) {
                0 => const FolderTab(),
                1 => const NetworkTab(),
                3 => const DownloadsTab(),
                4 => const HistoryTab(),
                _ => const SizedBox.shrink(),
              },
              // The browser joins the tree the first time its tab is
              // picked and never leaves it again: off stage — and
              // deaf to touches — while another tab is in front, so
              // its pages keep every state they had.
              if (browserLive)
                Positioned.fill(
                  child: IgnorePointer(
                    ignoring: tabIndex != _webTabIndex,
                    child: Offstage(
                      offstage: tabIndex != _webTabIndex,
                      child: WebPageTab(key: _webKey),
                    ),
                  ),
                ),
            ],
          ),
        ),
        bottomNavigationBar: NavigationBar(
          selectedIndex: tabIndex,
          onDestinationSelected: (index) {
            // A hidden tab must not keep the keyboard for its inputs.
            FocusManager.instance.primaryFocus?.unfocus();
            ref.read(homeTabProvider.notifier).state = index;
          },
          destinations: const [
            NavigationDestination(
              icon: Icon(Icons.folder_open_outlined),
              selectedIcon: Icon(Icons.folder_open),
              label: 'Folder',
            ),
            NavigationDestination(
              icon: Icon(Icons.play_circle_outline),
              selectedIcon: Icon(Icons.play_circle_fill),
              label: 'Network',
            ),
            NavigationDestination(
              icon: Icon(Icons.language),
              label: 'Web page',
            ),
            NavigationDestination(
              icon: Icon(Icons.download_outlined),
              selectedIcon: Icon(Icons.download),
              label: 'Downloads',
            ),
            NavigationDestination(
              icon: Icon(Icons.history),
              label: 'History',
            ),
          ],
        ),
      ),
    );
  }

  /// One press of the system back button: the browser steps one
  /// link back while it can; with no previous link — or on any other
  /// tab — back goes to the first tab (Folder), and only a press on
  /// that first tab leaves the app. Dialogs and sheets above this
  /// page are popped by the navigator before this is ever asked.
  void _handleBack() {
    final tabIndex = ref.read(homeTabProvider);
    if (tabIndex == _webTabIndex && (_webKey.currentState?.goBack() ?? false)) {
      return;
    }
    if (tabIndex != _folderTabIndex) {
      // A hidden tab must not keep the keyboard for its inputs.
      FocusManager.instance.primaryFocus?.unfocus();
      ref.read(homeTabProvider.notifier).state = _folderTabIndex;
      return;
    }
    // First tab of the first route: nothing to pop back to, so leave.
    SystemNavigator.pop();
  }
}
