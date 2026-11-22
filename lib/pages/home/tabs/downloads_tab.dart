import 'dart:developer';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:movie_player/download_manager.dart';
import 'package:movie_player/pages/player/player_page.dart';

/// The "Downloads" tab: every file the downloader is fetching.
///
/// Rows show where the download got to — size, speed, a progress
/// bar — and carry the controls: pause and resume (the bytes already
/// on disk are kept, so resuming continues where it stopped) and
/// delete, which throws the file away. A finished download plays in
/// the app's player when its row is tapped.
///
/// The list comes straight from [DownloadManager], which persists it
/// across restarts.
class DownloadsTab extends StatefulWidget {
  const DownloadsTab({super.key});

  @override
  State<DownloadsTab> createState() => _DownloadsTabState();
}

class _DownloadsTabState extends State<DownloadsTab> {
  /// `1.2 MB`, `830 KB`: short enough for a row's subtitle.
  String _size(int bytes) {
    if (bytes <= 0) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB'];
    var value = bytes.toDouble();
    var unit = 0;
    while (value >= 1024 && unit < units.length - 1) {
      value /= 1024;
      unit++;
    }
    final text = value >= 100 || unit == 0
        ? value.toStringAsFixed(0)
        : value.toStringAsFixed(1);
    return '$text ${units[unit]}';
  }

  String _speed(double bytesPerSecond) {
    if (bytesPerSecond <= 0) return '';
    return '${_size(bytesPerSecond.round())}/s';
  }

  /// What the row says under the file name.
  String _statusLine(DownloadEntry entry) {
    switch (entry.status) {
      case DownloadStatus.queued:
        return 'Waiting…';
      case DownloadStatus.running:
        final done = _size(entry.doneBytes);
        final speed = _speed(entry.speed);
        if (entry.totalBytes > 0) {
          return '$done of ${_size(entry.totalBytes)}'
              '${speed.isEmpty ? '' : ' • $speed'}';
        }
        return '$done${speed.isEmpty ? '' : ' • $speed'}';
      case DownloadStatus.paused:
        if (entry.totalBytes > 0) {
          return 'Paused • ${_size(entry.doneBytes)} of '
              '${_size(entry.totalBytes)}';
        }
        return 'Paused • ${_size(entry.doneBytes)}';
      case DownloadStatus.error:
        return entry.error ?? 'Failed';
      case DownloadStatus.done:
        return 'Done • ${_size(entry.doneBytes)} • tap to play';
    }
  }

  /// Tapping a finished download plays it; anything else is not
  /// finished, so the row does nothing (the buttons do).
  Future<void> _open(DownloadEntry entry) async {
    if (entry.status != DownloadStatus.done) return;
    final file = File(entry.savePath);
    if (!file.existsSync()) return;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PlayerPage(
          videoFile: file,
          videoTitle: entry.pageTitle,
        ),
      ),
    );
  }

  Widget _leading(DownloadEntry entry) {
    switch (entry.status) {
      case DownloadStatus.queued:
        return const Icon(Icons.schedule_rounded);
      case DownloadStatus.running:
        return const SizedBox.square(
          dimension: 24,
          child: CircularProgressIndicator(strokeWidth: 2.5),
        );
      case DownloadStatus.paused:
        return const Icon(Icons.pause_circle_outline_rounded);
      case DownloadStatus.error:
        return Icon(
          Icons.error_outline_rounded,
          color: Theme.of(context).colorScheme.error,
        );
      case DownloadStatus.done:
        return const Icon(Icons.check_circle_outline_rounded);
    }
  }

  /// Pause when it runs, start again when it does not — a paused
  /// or failed download picks up from the bytes already on disk.
  Widget _trailing(DownloadEntry entry) {
    final manager = DownloadManager.instance;
    final running = entry.status == DownloadStatus.running ||
        entry.status == DownloadStatus.queued;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (entry.status != DownloadStatus.done)
          IconButton(
            onPressed: () =>
                running ? manager.pause(entry.id) : manager.resume(entry.id),
            icon:
                Icon(running ? Icons.pause_rounded : Icons.play_arrow_rounded),
            tooltip: running ? 'Pause' : 'Resume',
            visualDensity: VisualDensity.compact,
          ),
        IconButton(
          onPressed: () => manager.remove(entry.id),
          icon: const Icon(Icons.delete_outline_rounded),
          tooltip: 'Delete',
          visualDensity: VisualDensity.compact,
        ),
      ],
    );
  }

  Widget _row(BuildContext context, DownloadEntry entry) {
    final running = entry.status == DownloadStatus.running;
    final known = entry.totalBytes > 0;

    return ListTile(
      leading: _leading(entry),
      title: Text(
        entry.fileName,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            _statusLine(entry),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall,
          ),
          if (running || entry.status == DownloadStatus.paused) ...[
            const SizedBox(height: 4),
            ClipRRect(
              borderRadius: BorderRadius.circular(2),
              child: LinearProgressIndicator(
                value: known
                    ? (entry.doneBytes / entry.totalBytes).clamp(0.0, 1.0)
                    : null,
                minHeight: 3,
              ),
            ),
          ],
        ],
      ),
      trailing: _trailing(entry),
      onTap: () => _open(entry),
    );
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<DownloadEntry>>(
      stream: DownloadManager.instance.updates,
      initialData: DownloadManager.instance.entries,
      builder: (context, snapshot) {
        log(snapshot.data?.firstOrNull?.status.toString() ?? "", name: "DownloadsTab");
        final entries = snapshot.data ?? const <DownloadEntry>[];
        if (entries.isEmpty) {
          return const Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.download_rounded, size: 48, color: Colors.black38),
                SizedBox(height: 12),
                Text('No downloads yet'),
              ],
            ),
          );
        }
        return ListView.builder(
          itemCount: entries.length,
          itemBuilder: (context, index) => _row(context, entries[index]),
        );
      },
    );
  }
}
