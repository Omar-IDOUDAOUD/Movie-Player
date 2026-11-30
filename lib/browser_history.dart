import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// One page the built-in browser visited.
class BrowserHistoryEntry {
  const BrowserHistoryEntry({
    required this.url,
    required this.title,
    required this.at,
  });

  factory BrowserHistoryEntry.fromJson(Map<String, dynamic> json) =>
      BrowserHistoryEntry(
        url: json['url'] as String,
        title: (json['title'] as String?) ?? '',
        at: DateTime.fromMillisecondsSinceEpoch((json['at'] as num).toInt()),
      );

  Map<String, dynamic> toJson() => {
        'url': url,
        'title': title,
        'at': at.millisecondsSinceEpoch,
      };

  /// Address of the page.
  final String url;

  /// Title the page reported, empty until it does.
  final String title;

  /// When the page last finished loading here.
  final DateTime at;
}

/// The pages the browser visited: newest first, one entry per address
/// — visiting a page again moves it back to the top — capped and kept
/// across restarts.
class BrowserHistory {
  static const _key = 'browser_history';

  /// How much is kept. A busy session grows fast and nobody scrolls
  /// back a thousand rows.
  static const _maxEntries = 100;

  final List<BrowserHistoryEntry> _entries = [];

  /// A snapshot of the entries, newest first.
  List<BrowserHistoryEntry> get entries => List.unmodifiable(_entries);

  /// Loads what the last run remembered.
  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      if (raw == null || raw.isEmpty) return;
      final list = jsonDecode(raw) as List<dynamic>;
      _entries
        ..clear()
        ..addAll(list.map(
          (item) => BrowserHistoryEntry.fromJson(item as Map<String, dynamic>),
        ));
    } catch (_) {
      // Nothing readable in there: start with an empty history.
    }
  }

  /// Remembers [url] under [title], moving an earlier visit to the
  /// same address back to the top.
  Future<void> record(String url, {String title = ''}) async {
    if (url.isEmpty) return;
    _entries
      ..removeWhere((entry) => entry.url == url)
      ..insert(
        0,
        BrowserHistoryEntry(url: url, title: title, at: DateTime.now()),
      );
    if (_entries.length > _maxEntries) {
      _entries.removeRange(_maxEntries, _entries.length);
    }
    await _save();
  }

  /// Corrects the title of a page already remembered: the title
  /// usually arrives after the page finished loading.
  Future<void> updateTitle(String url, String title) async {
    if (url.isEmpty || title.isEmpty) return;
    final index = _entries.indexWhere((entry) => entry.url == url);
    if (index < 0 || _entries[index].title == title) return;
    final entry = _entries[index];
    _entries[index] = BrowserHistoryEntry(
      url: entry.url,
      title: title,
      at: entry.at,
    );
    await _save();
  }

  /// Forgets every remembered page.
  Future<void> clear() async {
    _entries.clear();
    await _save();
  }

  Future<void> _save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _key,
        jsonEncode([for (final entry in _entries) entry.toJson()]),
      );
    } catch (_) {
      // Nowhere to persist (tests, desktop): the list still works
      // for as long as the app runs.
    }
  }
}
