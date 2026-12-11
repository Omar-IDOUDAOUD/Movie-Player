import 'dart:developer';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:movie_player/ad_filter.dart';
import 'package:movie_player/browser_history.dart';
import 'package:movie_player/video_requests.dart';

/// One open browser page — everything the chip strip, the address bar
/// and the offer card show about it. Immutable: the notifier replaces
/// a tab with [copyWith] whenever anything about it changes.
class BrowserTab {
  const BrowserTab({
    required this.id,
    required this.url,
    this.title = '',
    this.progress = 100,
    this.canGoBack = false,
    this.canGoForward = false,
    this.controller,
    this.videos = const <String>{},
    this.offerUrl,
  });

  /// Number of the tab, stable for its lifetime (chips key on it).
  final int id;

  /// The address the field shows and the page loads.
  final String url;

  /// Page title for the chip, empty until the page reports one.
  final String title;

  /// Load progress 0-100; starts at 100 so no bar shows up before
  /// anything is loading.
  final int progress;

  final bool canGoBack;
  final bool canGoForward;

  /// Set once the platform web view for this tab exists. Lives in the
  /// model (not the widget) so navigation from anywhere can reach it;
  /// it is only ever set, never cleared.
  final InAppWebViewController? controller;

  /// Every video address found while this tab was open, oldest first
  /// and once per address — the list behind the count badge and the
  /// bottom sheet. It outlives the offer: dismissing the card does
  /// not take a video off it.
  final Set<String> videos;

  /// The video this tab currently offers on its card at the bottom
  /// of the viewport, or null: always the newest find, cleared when
  /// the card is played, dismissed or the page navigates. Stored per
  /// tab, so switching away and back brings an unplayed offer up
  /// again.
  final String? offerUrl;

  /// A copy of this tab with [url], [title], [progress], the nav
  /// flags, [controller] or [videos] replaced when given.
  ///
  /// [offerUrl] is the one exception: it takes an explicit `null` to
  /// clear the card, so leaving it out of the call keeps it.
  BrowserTab copyWith({
    String? url,
    String? title,
    int? progress,
    bool? canGoBack,
    bool? canGoForward,
    InAppWebViewController? controller,
    Set<String>? videos,
    Object? offerUrl = _keep,
  }) {
    return BrowserTab(
      id: id,
      url: url ?? this.url,
      title: title ?? this.title,
      progress: progress ?? this.progress,
      canGoBack: canGoBack ?? this.canGoBack,
      canGoForward: canGoForward ?? this.canGoForward,
      controller: controller ?? this.controller,
      videos: videos ?? this.videos,
      offerUrl:
          identical(offerUrl, _keep) ? this.offerUrl : offerUrl as String?,
    );
  }
}

/// Passed to [BrowserTab.copyWith] for "leave this field alone"; a
/// literal `null` on [BrowserTab.offerUrl] means "clear it".
const _keep = Object();

/// What the browser holds: the open pages, which one is in front,
/// the ad-blocking flag, and whether the browser subtree has joined
/// the widget tree.
///
/// The whole point of living here instead of in a widget's state:
/// switching the landing page to another tab tears down no browser
/// state — the model outlasts any view of it ([BrowserNotifier]).
class BrowserState {
  const BrowserState({
    required this.tabs,
    required this.activeId,
    required this.nextTabId,
    this.adBlockOn = true,
    this.live = false,
  });

  /// The state a fresh app starts with: one page on the home address.
  factory BrowserState.initial() => BrowserState(
        tabs: [BrowserTab(id: 0, url: BrowserNotifier.homeUrl)],
        activeId: 0,
        nextTabId: 1,
      );

  /// Every page, oldest first. Never empty (closing the last one
  /// starts a fresh one) and never mutated in place.
  final List<BrowserTab> tabs;

  /// Which page is in front.
  final int activeId;

  /// The number the next opened page gets.
  final int nextTabId;

  /// Whether ad requests are blocked and ad leftovers hidden.
  final bool adBlockOn;

  /// Whether the browser subtree is (or once was) in the widget
  /// tree. It joins on the first visit to the "Web page" tab and
  /// then never leaves, so open pages keep their state — but a user
  /// who never browses never pays for a web view.
  final bool live;

  /// The page in front; never null ([tabs] is never empty).
  BrowserTab get active => tabs.firstWhere(
        (tab) => tab.id == activeId,
        orElse: () => tabs.first,
      );

  /// The page with [id], or null when it has been closed.
  BrowserTab? tabById(int id) {
    for (final tab in tabs) {
      if (tab.id == id) return tab;
    }
    return null;
  }

  bool has(int id) => tabById(id) != null;

  BrowserState copyWith({
    List<BrowserTab>? tabs,
    int? activeId,
    int? nextTabId,
    bool? adBlockOn,
    bool? live,
  }) {
    return BrowserState(
      tabs: tabs == null ? this.tabs : List.unmodifiable(tabs),
      activeId: activeId ?? this.activeId,
      nextTabId: nextTabId ?? this.nextTabId,
      adBlockOn: adBlockOn ?? this.adBlockOn,
      live: live ?? this.live,
    );
  }
}

/// Every mutation of [BrowserState] goes through here, so the rules
/// (never an empty tab list, ids never reused, history recorded when
/// a page finishes) live in one place and can be tested without a
/// widget around them.
final browserProvider =
    NotifierProvider<BrowserNotifier, BrowserState>(BrowserNotifier.new);

class BrowserNotifier extends Notifier<BrowserState> {
  /// The address a fresh page opens on.
  static const homeUrl = 'https://www.google.com';

  @override
  BrowserState build() => BrowserState.initial();

  /// The browser subtree joins the tree on its first visit and stays
  /// in it from then on (see [BrowserState.live]).
  void markLive() {
    if (state.live) return;
    state = state.copyWith(live: true);
  }

  // ---------------------------------------------------------------- tabs

  void newTab({String url = homeUrl}) {
    final id = state.nextTabId;
    state = state.copyWith(
      tabs: [...state.tabs, BrowserTab(id: id, url: url)],
      activeId: id,
      nextTabId: id + 1,
    );
  }

  void closeTab(int id) {
    final tabs = [...state.tabs];
    final index = tabs.indexWhere((tab) => tab.id == id);
    if (index < 0) return;

    tabs.removeAt(index);
    var nextTabId = state.nextTabId;
    if (tabs.isEmpty) {
      tabs.add(BrowserTab(id: nextTabId++, url: homeUrl));
    }
    var activeId = state.activeId;
    if (activeId == id) {
      // The page that takes the closed one's place becomes active.
      activeId = tabs[index < tabs.length ? index : tabs.length - 1].id;
    }
    state = state.copyWith(
      tabs: tabs,
      activeId: activeId,
      nextTabId: nextTabId,
    );
  }

  void selectTab(int id) {
    if (id == state.activeId) return;
    state = state.copyWith(activeId: id);
  }

  // ------------------------------------------------------------ loading

  /// The address bar (or the history sheet) handed [url] over: the
  /// page in front loads it. [clearTitle] is for opening a remembered
  /// page, which starts without a title or an offer of its own.
  void loadRequested(int id, String url, {bool clearTitle = false}) {
    _update(id, (tab) {
      // Without a web view nothing will report progress back, so the
      // bar must not start either.
      final progress = tab.controller != null ? 0 : tab.progress;
      if (!clearTitle) return tab.copyWith(url: url, progress: progress);
      return tab.copyWith(
        url: url,
        progress: progress,
        title: '',
        offerUrl: null,
      );
    });
  }

  void loadStarted(int id, String? url) {
    _update(
      id,
      (tab) => tab.copyWith(
        progress: 0,
        // The page the offer was made for is going away. The found
        // videos stay: the list belongs to the tab, not the page.
        url: (url != null && url.isNotEmpty) ? url : null,
        offerUrl: null,
      ),
    );
  }

  /// A page finished loading: progress, address, and a line in the
  /// browser's history — real pages only, blank tabs and `about:`
  /// pages are no use to anyone coming back later.
  void loadStopped(int id, String? url) {
    _update(
      id,
      (tab) => tab.copyWith(
        progress: 100,
        url: (url != null && url.isNotEmpty) ? url : null,
      ),
    );
    final tab = state.tabById(id);
    if (tab == null) return;
    final uri = Uri.tryParse(tab.url);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return;
    }
    ref.read(browserHistoryProvider.notifier).record(
          tab.url,
          title: tab.title,
        );
  }

  void progressChanged(int id, int progress) {
    _update(
      id,
      (tab) =>
          tab.progress == progress ? tab : tab.copyWith(progress: progress),
    );
  }

  void titleChanged(int id, String? title) {
    _update(id, (tab) => tab.copyWith(title: title ?? ''));
    // The title usually lands after the page finished loading, so
    // the entry recorded at load time gets it here.
    final tab = state.tabById(id);
    if (tab == null || tab.title.isEmpty) return;
    ref.read(browserHistoryProvider.notifier).updateTitle(tab.url, tab.title);
  }

  void historyChanged(int id, String? url) {
    _update(
      id,
      (tab) => (url != null && url.isNotEmpty) ? tab.copyWith(url: url) : tab,
    );
  }

  /// Reads after a navigation whether the page can step back/forward.
  void navStateChanged(int id,
      {required bool canGoBack, required bool canGoForward}) {
    _update(
      id,
      (tab) => tab.copyWith(canGoBack: canGoBack, canGoForward: canGoForward),
    );
  }

  /// The platform web view for [id] exists now.
  void setController(int id, InAppWebViewController controller) {
    _update(id, (tab) => tab.copyWith(controller: controller));
  }

  // ------------------------------------------------------------- videos

  /// A resource the page finished loading: when it looks like a
  /// video, remember it for its tab and offer it at the bottom of
  /// the viewport.
  ///
  /// Every tab collects, so a page finishing in the background is
  /// not lost. An address already known — offered, played or
  /// dismissed — does not raise the card again: an HLS stream
  /// re-requests its manifest every few seconds. A new find always
  /// replaces the card that is up. An ad's video is never the page's
  /// video, so it is skipped while ad blocking is on.
  void offerVideo(int id, String url) {
    if (!isVideoRequest(url)) return;
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    if (state.adBlockOn && blocksAdUrl(uri)) return;

    _update(id, (tab) {
      final videos = {...tab.videos}
        ..removeWhere((element) => cleanUrl(element) == cleanUrl(url))
        ..add(url);
      return tab.copyWith(videos: videos, offerUrl: url);
    });
    log("EXTRACTED VIDEO : $url");
  }

  /// Shows the offer for [url] and puts it on the tab's list the way
  /// a reported video request would. Widget tests run without a web
  /// view to report one, so they call this directly.
  void debugOffer(int id, String url) {
    _update(id, (tab) {
      final videos = {...tab.videos};
      if (!videos.contains(url)) videos.add(url);
      return tab.copyWith(videos: videos, offerUrl: url);
    });
  }

  /// Hides the card; the video stays on the tab's list.
  void clearOffer(int id) {
    _update(id, (tab) => tab.copyWith(offerUrl: null));
  }

  /// Pretends the page in front has a previous link, which only a
  /// real web view can report.
  void debugSetCanGoBack(int id, bool value) {
    _update(id, (tab) => tab.copyWith(canGoBack: value));
  }

  // ------------------------------------------------------- ad blocking

  /// Switches ad blocking for every open page; returns the new flag
  /// so the caller can push it into the live web views.
  bool toggleAdBlock() {
    final on = !state.adBlockOn;
    state = state.copyWith(adBlockOn: on);
    return on;
  }

  // ------------------------------------------------------------- inner

  /// Replaces the tab with [id] through [change]; a [change] that
  /// hands back the very same tab leaves the state untouched, so a
  /// progress report that changes nothing does not wake the tree.
  void _update(int id, BrowserTab Function(BrowserTab tab) change) {
    final tabs = state.tabs;
    final index = tabs.indexWhere((tab) => tab.id == id);
    if (index < 0) return; // The page was closed while this ran.
    final updated = change(tabs[index]);
    if (identical(updated, tabs[index])) return;
    final next = [...tabs];
    next[index] = updated;
    state = state.copyWith(tabs: next);
  }
}

/// The pages this browser visited, newest first, kept across
/// restarts — the model behind the menu's history sheet.
///
/// The state is a plain list (the sheet reads it synchronously);
/// [BrowserHistoryNotifier.load] fills it from disk once, when the
/// browser first opens, and every change after that goes through
/// [BrowserHistory], the persistence class with tests of its own.
final browserHistoryProvider =
    NotifierProvider<BrowserHistoryNotifier, List<BrowserHistoryEntry>>(
  BrowserHistoryNotifier.new,
);

class BrowserHistoryNotifier extends Notifier<List<BrowserHistoryEntry>> {
  final _history = BrowserHistory();

  @override
  List<BrowserHistoryEntry> build() => const [];

  /// Brings back the pages the last run visited, so the sheet has
  /// them from its first opening on. Called once, when the browser
  /// first opens; every later change goes through [record],
  /// [updateTitle] and [clear].
  Future<void> load() async {
    await _history.load();
    state = _history.entries;
  }

  /// Remembers [url] under [title], moving an earlier visit to the
  /// same address back to the top.
  Future<void> record(String url, {String title = ''}) async {
    final saving = _history.record(url, title: title);
    state = _history.entries; // The list itself changes right away.
    await saving;
  }

  /// Corrects the title of a page already remembered.
  Future<void> updateTitle(String url, String title) async {
    final saving = _history.updateTitle(url, title);
    state = _history.entries;
    await saving;
  }

  /// Forgets every remembered page.
  Future<void> clear() async {
    final forgetting = _history.clear();
    state = const [];
    await forgetting;
  }
}
