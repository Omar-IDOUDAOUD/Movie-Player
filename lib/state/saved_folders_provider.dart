import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:movie_player/folder_repo.dart';

/// The folders the user picked in earlier sessions, in the order
/// they were last saved.
///
/// The Folder tab used to load them once into its own field and
/// patch that field by hand after every pick and every folder that
/// had lost access. The notifier does it in one place, so writing
/// (a pick) and showing (the tab) can never drift apart — and
/// coming back to the tab reads the list from memory instead of
/// from `SharedPreferences` again.
final savedFoldersProvider =
    AsyncNotifierProvider<SavedFoldersNotifier, List<SavedFolder>>(
  SavedFoldersNotifier.new,
);

class SavedFoldersNotifier extends AsyncNotifier<List<SavedFolder>> {
  @override
  Future<List<SavedFolder>> build() => loadSavedFolders();

  /// Saves [folder] and publishes the list that produced: a folder
  /// picked again moves to the end instead of appearing twice.
  Future<void> remember(SavedFolder folder) async {
    await rememberFolder(folder);
    await _reload();
  }

  /// Drops a folder whose access was lost, so it stops showing up
  /// as a button that cannot be opened.
  Future<void> forget(String token) async {
    await forgetFolder(token);
    await _reload();
  }

  /// Re-reads what was just written, so the state can never
  /// disagree with the store the rest of the app writes to.
  Future<void> _reload() async {
    state = AsyncData(await loadSavedFolders());
  }
}
