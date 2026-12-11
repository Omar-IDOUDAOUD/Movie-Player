import 'dart:developer';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:movie_player/download_manager.dart';
import 'package:movie_player/link_parser.dart';
import 'package:movie_player/pages/player/player_page.dart';
import 'package:movie_player/quality_picker.dart';
import 'package:movie_player/state/downloads_provider.dart';
import 'package:movie_player/video_requests.dart';

/// The "Downloads" tab: every file the downloader is fetching.
///
/// Rows show where the download got to — size, speed, a progress
/// bar — and carry the controls: pause and resume (the bytes already
/// on disk are kept, so resuming continues where it stopped) and
/// delete, which throws the file away. A finished download plays in
/// the app's player when its row is tapped.
///
/// Tapping a row that is not finished yet opens its details: the
/// address, where it is being saved, the quality picked out of a
/// manifest, and one line per parallel thread — the byte range it
/// is fetching, how much of it is on disk, and whether it is
/// waiting, going or retrying.
///
/// The list itself lives in [downloadsProvider], which follows
/// [DownloadManager] — the engine persists it across restarts — so
/// the tab only has to watch it instead of holding a subscription
/// of its own.
class DownloadsTab extends ConsumerStatefulWidget {
  const DownloadsTab({super.key});

  @override
  ConsumerState<DownloadsTab> createState() => _DownloadsTabState();
}

class _DownloadsTabState extends ConsumerState<DownloadsTab> {
  /// Rows whose details are open. Several can be open at once, so
  /// two downloads can be watched side by side.
  final Set<String> _open = {};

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

  /// Tapping a finished download plays it; anything else opens its
  /// details (the buttons do the rest).
  Future<void> _tap(DownloadEntry entry) async {
    if (entry.status != DownloadStatus.done) {
      setState(() {
        if (!_open.add(entry.id)) _open.remove(entry.id);
      });
      return;
    }
    final file = File(entry.savePath);
    if (!file.existsSync()) return;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PlayerPage(
          videoFile: file,
          webPageTitle: entry.pageTitle,
          webPageUrl: entry.pageUrl,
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
    final open = _open.contains(entry.id);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ListTile(
          leading: _leading(entry),
          title: Row(
            children: [
              Expanded(
                child: Text(
                  entry.fileName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (open)
                const Icon(Icons.expand_less_rounded, size: 20)
              else if (entry.status != DownloadStatus.done)
                const Icon(Icons.expand_more_rounded, size: 20),
            ],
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
          onTap: () => _tap(entry),
        ),
        if (open) _details(context, entry),
      ],
    );
  }

  // ------------------------------------------------------------ details

  Widget _details(BuildContext context, DownloadEntry entry) {
    final theme = Theme.of(context);
    final label =
        theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.outline);
    final value = theme.textTheme.bodySmall;

    Widget line(String name, String text) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 88,
              child: Text(name, style: label),
            ),
            Expanded(
              child: Text(text, style: value),
            ),
          ],
        ),
      );
    }

    final speed = _speed(entry.speed);
    final threads = entry.pieces.length;
    final going = entry.pieces.where((p) => p.active).length;
    final done = entry.pieces.where((p) => p.done).length;
    final waiting = entry.pieces.where((p) => !p.done && !p.active).length;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Divider(height: 1),
          const SizedBox(height: 8),
          line('Status', _statusLine(entry)),
          if (entry.quality != null) line('Quality', entry.quality!),
          line(
            'Size',
            entry.totalBytes > 0
                ? '${_size(entry.doneBytes)} of ${_size(entry.totalBytes)}'
                : '${_size(entry.doneBytes)} (total unknown)',
          ),
          if (speed.isNotEmpty) line('Speed', speed),
          if (threads > 0)
            line(
              'Threads',
              '$threads piece${threads == 1 ? '' : 's'}'
                  '${going > 0 ? ', $going going' : ''}',
            ),
          line('Saved to', entry.savePath),
          if (entry.pageTitle != null) line('From', entry.pageTitle!),
          line('Address', displayVideoUrl(entry.url)),
          if (threads > 0) ...[
            const SizedBox(height: 8),
            Text(
              'Pieces',
              style: theme.textTheme.labelMedium?.copyWith(
                color: theme.colorScheme.outline,
              ),
            ),
            const SizedBox(height: 4),
            // Only the threads fetching right now get a line of
            // their own: a stream can be thousands of segments
            // long and listing every one makes the tab crawl.
            // What is left over is a count instead.
            for (final piece in entry.pieces.where((p) => p.active))
              _piece(context, piece),
            if (done + waiting > 0)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '$done done, $waiting waiting',
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: theme.colorScheme.outline),
                ),
              ),
          ],
        ],
      ),
    );
  }

  /// One line of the thread breakdown: what the piece is fetching,
  /// how much of it is on disk, and where it got to.
  Widget _piece(BuildContext context, PieceState piece) {
    final theme = Theme.of(context);
    final wanted = piece.wanted;
    final fraction = wanted != null && wanted > 0
        ? (piece.have / wanted).clamp(0.0, 1.0)
        : (piece.done ? 1.0 : null);

    final String state;
    final IconData icon;
    if (piece.done) {
      state = 'Done';
      icon = Icons.check_rounded;
    } else if (piece.active) {
      state = piece.attempt > 0 ? 'Retry ${piece.attempt}' : 'Going';
      icon = Icons.swap_horiz_rounded;
    } else {
      state = 'Waiting';
      icon = Icons.schedule_rounded;
    }

    // A ranged piece says which bytes it owns; a stream segment is
    // only ever a whole piece of the stream.
    final where = piece.range ??
        (wanted != null ? 'whole file' : 'segment ${piece.index + 1}');

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          Icon(icon, size: 14, color: theme.colorScheme.outline),
          const SizedBox(width: 8),
          SizedBox(
            width: 44,
            child: Text(
              '#${piece.index + 1}',
              style: theme.textTheme.bodySmall,
            ),
          ),
          Expanded(
            child: Text(
              where,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: theme.colorScheme.outline),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            wanted != null
                ? '${_size(piece.have)} / ${_size(wanted)}'
                : _size(piece.have),
            style: theme.textTheme.bodySmall,
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: 52,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(2),
              child: LinearProgressIndicator(
                value: fraction,
                minHeight: 3,
              ),
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: 56,
            child: Text(
              state,
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: theme.colorScheme.outline),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // The provider's very first frame can still be on its way; the
    // engine holds the same list, so the tab starts where it left
    // off instead of flashing an empty state.
    final entries =
        ref.watch(downloadsProvider).value ?? DownloadManager.instance.entries;
    log(entries.firstOrNull?.status.toString() ?? "", name: "DownloadsTab");

    return Column(
      children: [
        // Where a download is started by hand; everything the
        // browser finds lands in the list below it as well.
        const _NewDownload(),
        Expanded(
          child: entries.isEmpty
              ? const Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.download_rounded,
                        size: 48,
                        color: Colors.black38,
                      ),
                      SizedBox(height: 12),
                      Text('No downloads yet'),
                    ],
                  ),
                )
              : ListView.builder(
                  itemCount: entries.length,
                  itemBuilder: (context, index) =>
                      _row(context, entries[index]),
                ),
        ),
      ],
    );
  }
}

/// The "New Download" block at the top of the Downloads tab: an
/// address and a button, and the file joins the list right below.
///
/// The field starts with whatever link the clipboard holds, so the
/// usual flow — copy a video address in the browser, come here — is
/// a single tap on Download.
class _NewDownload extends StatefulWidget {
  const _NewDownload();

  @override
  State<_NewDownload> createState() => _NewDownloadState();
}

class _NewDownloadState extends State<_NewDownload> {
  final _urlController = TextEditingController();

  /// Shown under the field while the address is refused, cleared by
  /// the next keystroke.
  var _inputError = false;

  /// True from the tap until the download is queued, so the button
  /// cannot start the same file twice while a manifest is being read.
  var _starting = false;

  @override
  void initState() {
    super.initState();
    _fillFromClipboard();
    _focusNode = FocusNode();
  }

  @override
  void dispose() {
    _urlController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  /// Puts the link on the clipboard into the field, so the tab opens
  /// ready to download whatever was just copied.
  ///
  /// Only a link is taken — text that is not an address would only
  /// produce an error — and only while the field is still empty, so
  /// a slow read never overwrites something typed in the meantime.
  Future<void> _fillFromClipboard() async {
    String? text;
    try {
      text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    } catch (_) {
      // No clipboard access: the field simply stays as it is.
      return;
    }
    if (!mounted || text == null || _urlController.text.isNotEmpty) return;

    final link = parseSharedLink(text);
    if (link == null) return;
    setState(() => _urlController.text = link.toString());
  }

  /// Queues what the field holds. An address that offers several
  /// qualities asks which one first; everything else starts straight
  /// away — the same route the Network tab's download button takes.
  Future<void> _download() async {
    final url = _urlController.text.trim();
    if (parseVideoUri(url) == null) {
      setState(() => _inputError = true);
      return;
    }

    setState(() {
      _inputError = false;
      _starting = true;
    });

    try {
      DownloadInspection inspection;
      try {
        inspection = await DownloadManager.instance.inspect(url);
      } catch (_) {
        // The manifest could not be read: taking the address as it
        // is still gets the user a file.
        inspection = DownloadInspection(
          url: url,
          options: const [],
          fileName: DownloadManager.nameFor(url),
        );
      }
      if (!mounted) return;

      var target = inspection.url;
      String? quality;
      String? nameHint;
      if (inspection.options.isNotEmpty) {
        final picked = await pickDownloadQuality(context, inspection);
        if (picked == null || !mounted) return;
        target = picked.url;
        quality = picked.quality;
        nameHint = qualityFileName(inspection.fileName, picked);
      }

      final entry = await DownloadManager.instance.start(
        target,
        quality: quality,
        nameHint: nameHint,
      );
      // The same address is never queued twice: starting one that is
      // already there hands back its entry, paused — carry on from
      // where it stopped.
      if (entry.status == DownloadStatus.paused) {
        DownloadManager.instance.resume(entry.id);
      }
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(content: Text('Could not start that download')),
        );
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  late FocusNode _focusNode;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('New Download', style: theme.textTheme.titleSmall),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: TextField(
                  focusNode: _focusNode,
                  onTapOutside: (event) => _focusNode.unfocus(),
                  controller: _urlController,
                  keyboardType: TextInputType.url,
                  textInputAction: TextInputAction.go,
                  onChanged: (_) {
                    if (_inputError) setState(() => _inputError = false);
                  },
                  onSubmitted: (_) => _download(),
                  decoration: InputDecoration(
                    hintText: 'Video address',
                    errorText: _inputError ? 'Enter a valid video url' : null,
                    isDense: true,
                    border: const OutlineInputBorder(),
                    focusedBorder: const OutlineInputBorder(),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: _starting ? null : _download,
                icon: _starting
                    ? const SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.download_rounded),
                label: const Text('Download'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
