import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:movie_player/watch_history.dart';

/// The watch history: the videos the user played, where each one was
/// left off and the player settings it was played with.
///
/// Every read and every write of the list goes through here. The
/// player records with [WatchHistoryNotifier.record] instead of
/// calling the static [WatchHistory.record] itself, and the History
/// tab watches this instead of loading the list of its own — so the
/// tab shows the watch position the player just wrote without
/// reading `SharedPreferences` again, and without the tab having to
/// reload itself every time the player route comes back.
final watchHistoryProvider =
    AsyncNotifierProvider<WatchHistoryNotifier, List<WatchHistoryEntry>>(
  WatchHistoryNotifier.new,
);

class WatchHistoryNotifier extends AsyncNotifier<List<WatchHistoryEntry>> {
  @override
  Future<List<WatchHistoryEntry>> build() => WatchHistory.load();

  /// Writes [entry] through to storage and hands the resulting list
  /// to everything watching: one entry per video, newest first —
  /// exactly the rules [WatchHistory.record] applies.
  ///
  /// The state is set after the write, never before, so a watcher
  /// can never see a history that storage does not have.
  Future<void> record(WatchHistoryEntry entry) async {
    await WatchHistory.record(entry);
    state = AsyncData(await WatchHistory.load());
  }
}
