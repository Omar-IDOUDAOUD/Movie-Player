import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// How the player was set up for one video — the per-video settings the
/// watch history keeps next to the watch itself and restores the next
/// time the video plays. Mutable so the player can update it in place
/// while the page is open; [copy] snapshots it for storage.
class PlayerSettings {
  PlayerSettings({
    this.speed = 1,
    this.movieMode = true,
    this.zoom = 1,
    this.panX = 0,
    this.panY = 0,
  });

  factory PlayerSettings.fromJson(Map<String, dynamic> json) => PlayerSettings(
        speed: (json['speed'] as num?)?.toDouble() ?? 1,
        movieMode: json['movieMode'] as bool? ?? true,
        zoom: (json['zoom'] as num?)?.toDouble() ?? 1,
        panX: (json['panX'] as num?)?.toDouble() ?? 0,
        panY: (json['panY'] as num?)?.toDouble() ?? 0,
      );

  /// Playback speed, 1 = normal.
  double speed;

  /// Whether the movie-mode tap zones are active (false = normal mode).
  bool movieMode;

  /// Pinch zoom, 1 = fitted to the screen.
  double zoom;

  /// Pan offset of a zoomed video, in logical pixels.
  double panX;
  double panY;

  /// An independent snapshot, safe to keep in a stored entry.
  PlayerSettings copy() => PlayerSettings(
        speed: speed,
        movieMode: movieMode,
        zoom: zoom,
        panX: panX,
        panY: panY,
      );

  Map<String, dynamic> toJson() => {
        'speed': speed,
        'movieMode': movieMode,
        'zoom': zoom,
        'panX': panX,
        'panY': panY,
      };
}

/// One entry of the played-videos history.
class WatchHistoryEntry {
  WatchHistoryEntry({
    required this.uri,
    required this.title,
    required this.durationMs,
    required this.positionMs,
    required this.watchedAt,
    this.webPageUrl,
    this.webPageTitle,
    PlayerSettings? settings,
  }) : settings = settings ?? PlayerSettings();

  factory WatchHistoryEntry.fromJson(Map<String, dynamic> json) =>
      WatchHistoryEntry(
        uri: json['uri'] as String,
        title: json['title'] as String,
        durationMs: (json['durationMs'] as num).toInt(),
        positionMs: (json['positionMs'] as num).toInt(),
        watchedAt: DateTime.fromMillisecondsSinceEpoch(
          (json['watchedAt'] as num).toInt(),
        ),
        // Saved by older versions without these keys: stay null/defaults.
        webPageUrl: _emptyToNull(json['webPageUrl'] as String?),
        webPageTitle: _emptyToNull(json['webPageTitle'] as String?),
        settings: json['settings'] is Map
            ? PlayerSettings.fromJson(
                Map<String, dynamic>.from(json['settings'] as Map),
              )
            : null,
      );

  static String? _emptyToNull(String? value) =>
      value == null || value.isEmpty ? null : value;

  /// The video as a uri string: `file://`, `content://` or `https://`.
  ///
  /// The unique value of an entry: one row per video source url.
  final String uri;

  /// File name of a local video (`vacation.mp4`), or the name the
  /// caller gave a network video; empty until one is known.
  final String title;

  /// Total length of the video, in milliseconds.
  final int durationMs;

  /// How long the user watched, in milliseconds (the position left at).
  final int positionMs;

  /// When the video was watched last.
  final DateTime watchedAt;

  /// The page the video was opened from, when it came from the browser.
  final String? webPageUrl;

  /// Title that page reported, when there was a page.
  final String? webPageTitle;

  /// Player settings to restore the next time this video plays.
  final PlayerSettings settings;

  Duration get duration => Duration(milliseconds: durationMs);
  Duration get position => Duration(milliseconds: positionMs);

  /// How far the user got, between 0 and 1.
  double get progress {
    if (durationMs <= 0) return 0;
    final value = positionMs / durationMs;
    return value.clamp(0.0, 1.0);
  }

  /// Where playback of a video of [durationMs] continues from this
  /// entry's watch progress, or null when it should start over:
  /// nothing worth resuming, or only the very end left (the last ten
  /// seconds play from the start again instead).
  int? resumePositionMs(int durationMs) {
    if (durationMs <= 0 || positionMs <= 0) return null;
    if (positionMs >= durationMs - 10000) return null;
    return positionMs;
  }

  Map<String, dynamic> toJson() => {
        'uri': uri,
        'title': title,
        'durationMs': durationMs,
        'positionMs': positionMs,
        'watchedAt': watchedAt.millisecondsSinceEpoch,
        'webPageUrl': webPageUrl,
        'webPageTitle': webPageTitle,
        'settings': settings.toJson(),
      };
}

/// Reads and writes the played-videos history in shared preferences.
class WatchHistory {
  WatchHistory._();

  static const _storageKey = 'watch_history';

  /// Newest entries first, at most this many.
  static const _maxEntries = 100;

  /// All watched videos, most recent first.
  ///
  /// Returns an empty list when nothing was saved yet or the storage
  /// cannot be read.
  static Future<List<WatchHistoryEntry>> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_storageKey);
      if (raw == null || raw.isEmpty) return const [];

      final decoded = jsonDecode(raw) as List<dynamic>;
      return decoded
          .whereType<Map<String, dynamic>>()
          .map(WatchHistoryEntry.fromJson)
          .toList();
    } catch (_) {
      // No history (or unreadable storage): show none.
      return const [];
    }
  }

  /// Remembers [entry] as the most recent watch of its video.
  ///
  /// One entry per video: an older entry for the same uri is replaced.
  /// Recording is best effort, failures are not fatal.
  static Future<void> record(WatchHistoryEntry entry) async {
    try {
      final entries = [...await load()]
        ..removeWhere((saved) => saved.uri == entry.uri)
        ..insert(0, entry);
      if (entries.length > _maxEntries) {
        entries.removeRange(_maxEntries, entries.length);
      }

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _storageKey,
        jsonEncode(entries.map((saved) => saved.toJson()).toList()),
      );
    } catch (_) {
      // History is best effort, failures are not fatal.
    }
  }
}
