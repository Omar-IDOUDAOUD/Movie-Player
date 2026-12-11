import 'dart:io';
import 'dart:typed_data';

import 'package:fc_native_video_thumbnail/fc_native_video_thumbnail.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:movie_player/pages/player/player_page.dart';
import 'package:movie_player/state/watch_history_provider.dart';
import 'package:movie_player/watch_history.dart';

/// The "History" tab: the videos the user played, with the last watch
/// position of each.
///
/// Every entry shows a thumbnail, the title (file name or url), the
/// duration, how far the user got and — when the video came from a
/// web page — the page it was found on. Tapping one resumes it in
/// the [PlayerPage] with everything the entry saved.
///
/// The list itself lives in [watchHistoryProvider], so it stays
/// current while this tab is on screen: the player writes through
/// the same provider when it records a watch.
class HistoryTab extends ConsumerStatefulWidget {
  const HistoryTab({super.key});

  @override
  ConsumerState<HistoryTab> createState() => _HistoryTabState();
}

class _HistoryTabState extends ConsumerState<HistoryTab> {
  static final _fcThumbnail = FcNativeVideoThumbnail();

  /// One future per video, so a thumbnail is generated at most once.
  final Map<String, Future<Uint8List?>> _thumbnailCache = {};

  /// Opens [entry] in the player. Everything the entry saved — its
  /// name, the page it came from and the player settings — travels
  /// along, so the next watch keeps them.
  Future<void> _open(WatchHistoryEntry entry) async {
    final uri = Uri.tryParse(entry.uri);
    if (uri == null) return;

    final Widget player;
    if (uri.scheme == 'file') {
      player = PlayerPage(
        videoFile: File.fromUri(uri),
        videoTitle: entry.title,
        webPageUrl: entry.webPageUrl,
        webPageTitle: entry.webPageTitle,
        settings: entry.settings,
      );
    } else {
      player = PlayerPage(
        videoUri: uri,
        videoTitle: entry.title,
        webPageUrl: entry.webPageUrl,
        webPageTitle: entry.webPageTitle,
        settings: entry.settings,
      );
    }
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => player),
    );
    // Nothing to reload on the way back: the player records through
    // [watchHistoryProvider], so the list this tab watches already
    // holds the new watch position — and holds it the moment the
    // write lands, rather than only when this route is popped.
  }

  /// Generates a thumbnail, or returns null when the platform can't.
  Future<Uint8List?> _loadThumbnail(WatchHistoryEntry entry) async {
    final uri = Uri.tryParse(entry.uri);
    if (uri == null) return null;

    final isFile = uri.scheme == 'file';
    try {
      return await _fcThumbnail.saveThumbnailToBytes(
        srcFile: isFile ? uri.toFilePath() : entry.uri,
        width: 168,
        height: 120,
        quality: 70,
        srcFileUri: !isFile && uri.scheme != 'http' && uri.scheme != 'https',
      );
    } catch (_) {
      // No thumbnail: the tile falls back to an icon.
      return null;
    }
  }

  Widget _thumbnail(WatchHistoryEntry entry) {
    final future = _thumbnailCache.putIfAbsent(
      entry.uri,
      () => _loadThumbnail(entry),
    );

    return SizedBox(
      width: 56,
      height: 40,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: FutureBuilder<Uint8List?>(
          future: future,
          builder: (context, snapshot) {
            final data = snapshot.data;
            if (data != null) {
              return Image.memory(data, fit: BoxFit.cover);
            }
            return ColoredBox(
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
              child: const Icon(Icons.video_file_outlined, size: 20),
            );
          },
        ),
      ),
    );
  }

  /// `H:MM:SS`, the same format the player uses.
  String _formatDuration(Duration duration) {
    final totalSeconds = duration.inSeconds;
    final hours = totalSeconds ~/ 3600;
    final minutes = (totalSeconds % 3600) ~/ 60;
    final seconds = totalSeconds % 60;
    return '$hours:${minutes.toString().padLeft(2, '0')}:'
        '${seconds.toString().padLeft(2, '0')}';
  }

  Widget _buildEmpty() {
    return const Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.history, size: 48, color: Colors.black38),
          SizedBox(height: 12),
          Text('No watch history yet'),
        ],
      ),
    );
  }

  Widget _buildEntry(BuildContext context, WatchHistoryEntry entry) {
    final subtitle = '${_formatDuration(entry.duration)} • last at '
        '${_formatDuration(entry.position)}';
    // The page the video was found on, when it had one — its url when
    // the page's title already is the tile's title.
    final source = entry.webPageTitle == entry.title
        ? entry.webPageUrl
        : entry.webPageTitle ?? entry.webPageUrl;

    return ListTile(
      leading: _thumbnail(entry),
      title: Text(entry.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            subtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall,
          ),
          if (source != null) ...[
            const SizedBox(height: 2),
            Text(
              'via $source',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
          const SizedBox(height: 4),
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: entry.progress,
              minHeight: 3,
            ),
          ),
        ],
      ),
      onTap: () => _open(entry),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ref.watch(watchHistoryProvider).when(
          loading: () => const Center(
            child: SizedBox.square(
              dimension: 35,
              child: CircularProgressIndicator(),
            ),
          ),
          // A history that cannot be read shows as no history: the
          // same thing the old future did when it failed.
          error: (error, stackTrace) => _buildEmpty(),
          data: (entries) {
            if (entries.isEmpty) return _buildEmpty();

            return ListView.builder(
              itemCount: entries.length,
              itemBuilder: (context, index) => _buildEntry(
                context,
                entries[index],
              ),
            );
          },
        );
  }
}
