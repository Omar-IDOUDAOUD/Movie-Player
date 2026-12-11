import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:movie_player/download_manager.dart';

/// The downloads the engine holds, as it reports them: whatever is
/// there now, then every change after that.
///
/// [DownloadManager.updates] only speaks when something actually
/// changes, so the list is seeded from [DownloadManager.entries] —
/// the Downloads tab has to show what is already on disk from its
/// first frame, not from the first progress tick.
///
/// The seed is a value the tab also reads directly while the very
/// first frame is still on its way (the same job `initialData` did
/// for the `StreamBuilder` this replaces), so nothing flickers in
/// and nothing that is already queued can be missed.
final downloadsProvider = StreamProvider<List<DownloadEntry>>(
  (ref) async* {
    yield DownloadManager.instance.entries;
    yield* DownloadManager.instance.updates;
  },
);
