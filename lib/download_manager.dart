import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:math';

/// How one download is going.
enum DownloadStatus { queued, running, paused, error, done }

/// One file the downloader is fetching, as the list shows it.
class DownloadEntry {
  DownloadEntry({
    required this.id,
    required this.url,
    required this.fileName,
    required this.dirPath,
    this.pageTitle,
    this.pageUrl,
    this.hls = false,
    this.quality,
  });

  /// Stable across restarts so the list can be rebuilt from disk.
  final String id;

  /// The address the bytes come from (a playlist when [hls]).
  final String url;

  /// Name the finished file gets inside the download folder.
  String fileName;

  /// Folder the finished file lands in.
  final String dirPath;

  /// Page the video was offered on, when there was one — what the
  /// row says the file came from.
  final String? pageTitle;

  /// Address of that page, saved with the watch history when the
  /// finished file is played; null when there was no page.
  final String? pageUrl;

  /// Whether [url] is a HLS playlist: its segments are fetched one
  /// by one and stitched together, instead of one byte stream.
  bool hls;

  /// The quality picked out of a DASH manifest (its representation
  /// id), null for plain files — and for HLS, where the chosen
  /// variant already has its own address.
  final String? quality;

  /// Whether the bytes come from a manifest that lists segments —
  /// an HLS playlist or a DASH manifest — instead of one file.
  bool get segmented =>
      hls || Uri.tryParse(url)?.path.toLowerCase().endsWith('.mpd') == true;

  /// Total size in bytes, -1 until a response says otherwise.
  int totalBytes = -1;

  /// Bytes already on disk.
  int doneBytes = 0;

  /// Bytes per second over the last tick; 0 while not running.
  double speed = 0;

  DownloadStatus status = DownloadStatus.queued;

  /// Why it stopped when [status] is [DownloadStatus.error].
  String? error;

  /// Where the finished file is.
  String get savePath => '$dirPath${Platform.pathSeparator}$fileName';

  /// What one parallel thread of this download is doing, aligned
  /// with the piece numbers: [index] of the list is the piece.
  final List<PieceState> pieces = [];

  /// The state of piece [index], or null when the plan that made
  /// the pieces is not the current one.
  PieceState? pieceAt(int index) =>
      index < pieces.length && pieces[index].index == index
          ? pieces[index]
          : null;

  // ---- runtime bookkeeping: never shown, never worth re-reading ----

  /// How many pieces the file was split into (1 when it was not).
  int chunks = 1;

  /// Piece numbers already on disk; a resume skips them.
  final Set<int> finished = {};

  /// The client the running requests use. Closing it (with force)
  /// drops every open connection, which is how a pause stops fast.
  HttpClient? client;

  /// Stop signal, set by a pause, a delete or a failed piece that
  /// takes the rest of the download down with it.
  bool abort = false;

  /// Whether [abort] came from the user asking to stop. The loops
  /// cannot tell a pause from a failure without it.
  bool userPaused = false;

  DateTime _lastTick = DateTime.now();
  int _lastBytes = 0;

  Map<String, Object?> toMap() => {
        'id': id,
        'url': url,
        'fileName': fileName,
        'dirPath': dirPath,
        'pageTitle': pageTitle,
        'pageUrl': pageUrl,
        'hls': hls,
        'quality': quality,
        'totalBytes': totalBytes,
        'doneBytes': doneBytes,
        'status': status.name,
        'error': error,
        'chunks': chunks,
        'finished': finished.toList(),
        'pieces': [
          for (final p in pieces) [p.index, p.wanted, p.have, p.done],
        ],
      };

  factory DownloadEntry.fromMap(Map<String, Object?> map) => DownloadEntry(
        id: map['id']! as String,
        url: map['url']! as String,
        fileName: map['fileName']! as String,
        dirPath: map['dirPath']! as String,
        pageTitle: map['pageTitle'] as String?,
        pageUrl: map['pageUrl'] as String?,
        hls: map['hls'] as bool? ?? false,
        quality: map['quality'] as String?,
      )
        ..totalBytes = map['totalBytes'] as int? ?? -1
        ..doneBytes = map['doneBytes'] as int? ?? 0
        ..chunks = map['chunks'] as int? ?? 1
        ..status = DownloadStatus.values.firstWhere(
          (s) => s.name == map['status'],
          orElse: () => DownloadStatus.paused,
        )
        ..error = map['error'] as String?
        ..finished.addAll(
          (map['finished'] as List?)?.cast<int>() ?? const <int>[],
        )
        ..pieces.addAll([
          for (final raw in (map['pieces'] as List?) ?? const [])
            PieceState.fromList(raw as List),
        ]);
}

/// What one parallel thread of a download is doing — the rows the
/// details view in the Downloads tab lists.
class PieceState {
  PieceState({required this.index, this.wanted});

  factory PieceState.fromList(List raw) => PieceState(
        index: raw[0] as int,
        wanted: raw.length > 1 ? raw[1] as int? : null,
      )
        ..have = raw.length > 2 ? raw[2] as int? ?? 0 : 0
        ..done = raw.length > 3 ? raw[3] as bool? ?? false : false;

  /// Number of the piece (0-based) — also the suffix of its part
  /// file, and the order the finished file is stitched in.
  final int index;

  /// Bytes the piece must reach, null when only the end of the
  /// stream says so: a whole-file piece or a stream segment.
  int? wanted;

  /// Bytes of it that are on disk.
  int have = 0;

  /// Whether the piece is whole.
  bool done = false;

  /// Whether a request for it is in the air right now.
  bool active = false;

  /// The `Range` header last asked for, or null for a plain GET —
  /// what the details view shows as what the thread is fetching.
  String? range;

  /// Which try of the piece is in the air, 0 for the first.
  int attempt = 0;
}

/// One quality a manifest address offers to download.
class DownloadOption {
  const DownloadOption({
    required this.url,
    required this.label,
    this.detail,
    this.quality,
  });

  /// Where this quality's bytes come from: its own variant playlist
  /// for HLS, the manifest itself for DASH (which then needs
  /// [quality] to know which representation to fetch).
  final String url;

  /// What the row says — `1080p`, `Audio`, `480p`.
  final String label;

  /// Bitrate, mime type and codec under the label.
  final String? detail;

  /// The DASH representation id behind this option.
  final String? quality;
}

/// What looking at an address found before downloading it.
class DownloadInspection {
  const DownloadInspection({
    required this.url,
    required this.options,
    required this.fileName,
  });

  /// The address that was looked at.
  final String url;

  /// Qualities to choose from. Empty means there is nothing to
  /// pick: a plain file, or a stream that only has one quality.
  final List<DownloadOption> options;

  /// The name the download gets whatever is picked.
  final String fileName;
}

/// A byte range one piece of the file covers, or a whole file from
/// wherever the piece left off when there is no range to ask for.
class _Chunk {
  _Chunk(this.url, {this.start, this.end, required this.file});

  final Uri url;

  /// First byte of the piece inside [url]'s body, null when the
  /// piece is the whole thing.
  final int? start;

  /// Last byte of the piece, inclusive; null runs to the end.
  final int? end;

  final File file;

  /// Length the piece should reach once it is whole, null when
  /// only the stream's end says so.
  int? get length => start == null || end == null ? null : end! - start! + 1;
}

class _Probe {
  const _Probe(this.total, this.ranges);

  final int total;
  final bool ranges;
}

/// One `#EXT-X-STREAM-INF` entry of a master playlist.
class _Variant {
  const _Variant({
    required this.uri,
    required this.bandwidth,
    this.resolution,
    this.name,
  });

  /// The playlist address, as written in the master playlist.
  final String uri;

  /// Bits per second the server says the variant runs at.
  final int bandwidth;

  /// `1920x1080` when the manifest says the picture size.
  final String? resolution;

  /// `NAME="720p"` when the manifest names the variant.
  final String? name;

  /// The row in the quality sheet: the height when there is one,
  /// the name next, the bitrate last.
  String get label {
    final height = resolution?.split('x').last.trim();
    if (height != null && height.isNotEmpty && height != '0') {
      return '${height}p';
    }
    if (name != null && name!.isNotEmpty) return name!;
    if (bandwidth > 0) return '${(bandwidth / 1000).round()} kbps';
    return 'Auto';
  }

  /// Bitrate under the label, so the sheet can show why one row
  /// differs from the next when the heights match.
  String get detail =>
      bandwidth > 0 ? '${(bandwidth / 1000).round()} kbps' : (resolution ?? '');
}

/// One `<Representation>` of a DASH manifest: a single quality of
/// one adaptation set, with the address and the segmentation it
/// inherits from around it.
class _Representation {
  const _Representation({
    required this.attrs,
    required this.body,
    this.baseUrl,
    this.template,
    this.list,
    this.timeline,
  });

  /// Every attribute of the tag, merged over its adaptation set's.
  final Map<String, String> attrs;

  /// What sits inside the `<Representation>` tag.
  final String body;

  /// The `<BaseURL>` chain hanging off this representation.
  final Uri? baseUrl;

  /// The `<SegmentTemplate>` that says how the bytes are split,
  /// this representation's or the set's around it.
  final Map<String, String>? template;

  /// The `<SegmentList>` that names every segment instead.
  final String? list;

  /// The `<SegmentTimeline>` that gives every segment its start.
  final String? timeline;

  String? get id => attrs['id'];
  int? get bandwidth => int.tryParse(attrs['bandwidth'] ?? '');
  int? get height => int.tryParse(attrs['height'] ?? '');
  int? get width => int.tryParse(attrs['width'] ?? '');
  String? get mimeType => attrs['mimeType'] ?? attrs['contentType'];

  /// Whether this representation is sound rather than picture —
  /// DASH keeps them in separate adaptation sets.
  bool get isAudio =>
      (mimeType?.startsWith('audio') ?? false) ||
      attrs['contentType'] == 'audio';

  /// The row in the quality sheet.
  String get label {
    if (isAudio) return 'Audio';
    final h = height;
    if (h != null && h > 0) return '${h}p';
    final w = width;
    if (w != null && w > 0) return '${w}p wide';
    if (id != null && id!.isNotEmpty) return id!;
    return 'Auto';
  }

  /// Bitrate and codec under the label.
  String get detail {
    final parts = <String>[
      if (bandwidth != null && bandwidth! > 0)
        '${(bandwidth! / 1000).round()} kbps',
      if (attrs['codecs'] != null) attrs['codecs']!,
      if (mimeType != null) mimeType!,
    ];
    return parts.join(' · ');
  }
}

/// Thrown inside a piece when the download is being stopped; not a
/// failure, just the loops letting go.
class _Aborted implements Exception {
  const _Aborted();
}

/// Keeps at most a few HLS segments in the air at once: the whole
/// segment list is handed to the fetch loop together, and a stream
/// server would rather serve a handful of connections than dozens.
class _Gate {
  int _open = 0;
  final _waiters = <Completer<void>>[];

  Future<void> acquire() {
    if (_open < DownloadManager._hlsParallel) {
      _open++;
      return Future<void>.value();
    }
    final waiter = Completer<void>();
    _waiters.add(waiter);
    return waiter.future;
  }

  void release() {
    if (_waiters.isNotEmpty) {
      // Hand the slot straight over: the count stays where it is.
      _waiters.removeAt(0).complete();
    } else if (_open > 0) {
      _open--;
    }
  }
}

/// The app's downloader: IDM-style segmented fetching with pause and
/// resume, plus the HLS special case.
///
/// A plain file is probed for its size and whether the server honours
/// `Range` requests, then split into up to [_maxChunks] pieces that
/// are fetched at the same time, each into its own `.part` file. A
/// piece resumes at its part file's length, so pausing (or the
/// connection dropping) costs nothing: the next run asks for what is
/// missing. When every piece is done they are stitched, in order,
/// into the finished file and the parts go away.
///
/// A `.m3u8` address is a HLS playlist rather than a file: the
/// fattest variant is picked, its segments are fetched the same way
/// (one part each, in parallel) and stitched into a `.ts`.
///
/// The list and every status change are written to `downloads.json`
/// in the download folder, so the tab shows the same thing after a
/// restart.
class DownloadManager {
  DownloadManager({
    required Directory? directory,
    this.runner,
    this.inspector,
  }) : _dirPath = directory?.path;

  /// How a download is actually executed. Tests inject their own so
  /// no test ever opens a socket.
  final Future<void> Function(DownloadEntry entry)? runner;
  static DownloadManager? _instance;

  /// The manager the app uses. [main] installs the real one; until
  /// then (and in tests) entries fail with a clear message instead
  /// of crashing.
  static DownloadManager get instance =>
      _instance ??= DownloadManager(directory: null);

  /// Puts [manager] in charge and loads what it saved last time.
  static void install(DownloadManager manager) {
    _instance = manager;
    _log('install: downloader pointed at ${manager._dirPath ?? 'nowhere'}');
    manager._load();
  }

  /// One line per operation under the `Download` tag, so `adb
  /// logcat -s flutter` (or DevTools' logging page) shows exactly
  /// what the downloader is doing and when.
  static void _log(String message) => developer.log(message, name: 'Download');

  static const _maxChunks = 8;

  /// Smallest piece worth splitting off; a few bytes of a split buy
  /// nothing but connection overhead.
  static const _minChunk = 512 * 1024;

  /// Pieces fetched at the same time for a HLS playlist: segments
  /// are small and many, so fewer parallel requests keep the stream
  /// happy while still going faster than one at a time.
  static const _hlsParallel = 4;

  final String? _dirPath;
  final List<DownloadEntry> _entries = [];
  final _updates = StreamController<List<DownloadEntry>>.broadcast();
  Timer? _ticker;
  final _gate = _Gate();

  /// The list, newest first.
  List<DownloadEntry> get entries => List.unmodifiable(_entries);

  /// Fires with the whole list whenever anything changes, and about
  /// four times a second while a download runs (for the progress
  /// bar and the speed).
  Stream<List<DownloadEntry>> get updates => _updates.stream;

  /// Queues [url] for download and returns as soon as it is on the
  /// list; the bytes are fetched in the background.
  ///
  /// The same address that is already going comes back instead of
  /// starting a second copy of it.
  ///
  /// The saved file name is what the server calls the file, then
  /// [pageTitle] when the address carries no name of its own, then
  /// the address's host — a duplicate gains a ` (2)` suffix either
  /// way. [nameHint] (a picked quality's already-built name) wins
  /// over all of it.
  Future<DownloadEntry> start(
    String url, {
    String? pageTitle,
    String? pageUrl,
    String? quality,
    String? nameHint,
  }) async {
    final hls = _looksHls(url);
    final known = _entries.cast<DownloadEntry?>().firstWhere(
          (e) =>
              e!.url == url &&
              e.quality == quality &&
              e.status != DownloadStatus.done,
          orElse: () => null,
        );
    if (known != null) {
      _log('start: already on the list as ${known.id} '
          '(${known.status.name}) — $url');
      return known;
    }

    // What the file is called, most meaningful first: what the
    // server calls it, the title the video carries, then where it
    // came from. A picked quality arrives already named.
    final name = nameHint ??
        _serverName(url, hls) ??
        _titleName(pageTitle, hls) ??
        _domainName(url, hls);
    final dirPath = _dirPath ?? '';
    final entry = DownloadEntry(
      id: '${DateTime.now().microsecondsSinceEpoch}-${_entries.length}',
      url: url,
      fileName: _uniqueName(name),
      dirPath: dirPath,
      pageTitle: pageTitle,
      pageUrl: pageUrl,
      hls: hls,
      quality: quality,
    );
    // Pieces under this name belong to a download that is gone: a
    // fresh one starts from scratch, never from their bytes.
    _wipeParts(entry);
    if (_dirPath == null) {
      entry.status = DownloadStatus.error;
      entry.error = 'Storage is not ready';
      _log('start: no folder to save into — $url');
    }
    _entries.insert(0, entry);
    _save();
    _notify();

    if (entry.status != DownloadStatus.error) {
      _log('start: ${entry.id} queued as "${entry.fileName}" '
          '(${hls ? 'hls' : 'file'}'
          '${quality == null ? '' : ', $quality'}, '
          'from ${pageTitle ?? 'no page'}) — $url');
      _execute(entry);
    }
    return entry;
  }

  /// Looks at [url] to see whether it offers several qualities — an
  /// HLS master playlist, a DASH manifest — without starting
  /// anything. A plain file costs no request at all.
  ///
  /// Fails when the manifest cannot be read: the caller then
  /// downloads the address as it is.
  Future<DownloadInspection> inspect(String url) =>
      (inspector ?? _inspect)(url);

  /// How a download is actually looked at. Tests inject their own
  /// so no test ever opens a socket.
  final Future<DownloadInspection> Function(String url)? inspector;

  Future<DownloadInspection> _inspect(String url) async {
    final hls = _looksHls(url);
    final fileName = _nameFor(url, hls);
    final manifest = !hls && _looksDash(url);

    // Nothing to choose from, and nothing to ask the network: a
    // plain file, or a stream that cannot be a master playlist.
    if (!hls && !manifest) {
      return DownloadInspection(
        url: url,
        options: const [],
        fileName: fileName,
      );
    }

    final uri = Uri.parse(url);
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20);
    try {
      final text = await _readText(client, uri);
      final options = hls ? _hlsOptions(text, uri) : _dashOptions(text, uri);
      _log('inspect: $url → ${options.length} quality option(s)');
      return DownloadInspection(
        url: url,
        options: options,
        fileName: fileName,
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _execute(DownloadEntry entry) {
    _log('run: ${entry.id} starting (${entry.status.name})');
    return (runner ?? _run)(entry);
  }

  /// Stops the running fetch and keeps what has arrived so far.
  Future<void> pause(String id) async {
    final entry = _byId(id);
    if (entry == null) {
      _log('pause: $id is not on the list');
      return;
    }
    if (entry.status != DownloadStatus.running &&
        entry.status != DownloadStatus.queued) {
      _log('pause: ${entry.id} is ${entry.status.name}, nothing to stop');
      return;
    }
    _log('pause: ${entry.id} at ${entry.doneBytes}'
        '${entry.totalBytes > 0 ? '/${entry.totalBytes}' : ''} bytes');
    entry
      ..abort = true
      ..userPaused = true;
    entry.client?.close(force: true);
    entry.client = null;
    entry.status = DownloadStatus.paused;
    entry.speed = 0;
    _save();
    _notify();
  }

  /// Picks a paused or failed download up where it left off.
  Future<void> resume(String id) async {
    final entry = _byId(id);
    if (entry == null) {
      _log('resume: $id is not on the list');
      return;
    }
    if (entry.status != DownloadStatus.paused &&
        entry.status != DownloadStatus.error) {
      _log('resume: ${entry.id} is ${entry.status.name}, nothing to resume');
      return;
    }
    _log('resume: ${entry.id} from ${entry.doneBytes} bytes'
        '${entry.error == null ? '' : ' after "${entry.error}"'}');
    _execute(entry);
  }

  /// Stops the download and throws away everything it wrote,
  /// finished file included.
  Future<void> remove(String id) async {
    final entry = _byId(id);
    if (entry == null) {
      _log('remove: $id is not on the list');
      return;
    }
    _log('remove: ${entry.id} ("${entry.fileName}", '
        '${entry.status.name}) and its pieces');
    entry
      ..abort = true
      ..userPaused = true;
    entry.client?.close(force: true);
    entry.client = null;
    _entries.remove(entry);
    final file = File(entry.savePath);
    if (file.existsSync()) {
      try {
        file.deleteSync();
      } catch (_) {}
    }
    for (var i = 0; i < entry.chunks; i++) {
      final part = File('${entry.savePath}.part$i');
      if (part.existsSync()) {
        try {
          part.deleteSync();
        } catch (_) {}
      }
    }
    _save();
    _notify();
  }

  DownloadEntry? _byId(String id) {
    for (final e in _entries) {
      if (e.id == id) return e;
    }
    return null;
  }

  // ------------------------------------------------------- the fetch

  Future<void> _run(DownloadEntry e) async {
    if (_dirPath == null) return;
    e
      ..abort = false
      ..userPaused = false
      ..status = DownloadStatus.running
      ..error = null;
    _log('fetch: ${e.id} running, ${e.doneBytes} bytes already on disk');
    _startTicker(e);
    _notify();

    try {
      await _download(e);
      await _assemble(e);
      e.status = DownloadStatus.done;
      e.speed = 0;
      _log('done: ${e.id} → "${e.fileName}" (${e.doneBytes} bytes)');
    } on _Aborted {
      e.status = e.userPaused ? DownloadStatus.paused : DownloadStatus.error;
      e.speed = 0;
      if (!e.userPaused) e.error ??= 'Stopped';
      _log(e.userPaused
          ? 'stopped: ${e.id} paused at ${e.doneBytes} bytes'
          : 'stopped: ${e.id} aborted by a failing piece');
    } catch (err) {
      e
        ..status = DownloadStatus.error
        ..error = '$err'
        ..speed = 0;
      _log('failed: ${e.id} after ${e.doneBytes} bytes — $err');
    } finally {
      e.client?.close(force: true);
      e.client = null;
      _save();
      _notify();
      _stopTickerWhenIdle();
    }
  }

  Future<void> _download(DownloadEntry e) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20);
    e.client = client;
    try {
      final plan = await _plan(client, e);
      e.chunks = plan.length;
      _log('plan: ${e.id} in ${plan.length} piece(s), '
          '${e.totalBytes > 0 ? '${e.totalBytes} bytes' : 'size unknown'}');

      // The details view lists one thread per piece: rebuild the
      // states from the fresh plan, keeping what a resume already
      // knows about pieces that are still the same.
      final previous = {
        for (final p in e.pieces) p.index: p,
      };
      e.pieces
        ..clear()
        ..addAll([
          for (var i = 0; i < plan.length; i++)
            PieceState(index: i, wanted: plan[i].length)
              ..have = plan[i].file.existsSync() ? plan[i].file.lengthSync() : 0
              ..done = e.finished.contains(i) && plan[i].file.existsSync()
              ..range = previous[i]?.range,
        ]);

      // Whatever is already on disk counts from the first byte, so
      // a resumed download shows its real progress at once.
      e.finished
          .removeWhere((i) => i >= plan.length || !plan[i].file.existsSync());
      var onDisk = 0;
      for (final chunk in plan) {
        if (chunk.file.existsSync()) onDisk += chunk.file.lengthSync();
      }
      e.doneBytes = onDisk;
      if (onDisk > 0) _log('resume: ${e.id} continues from $onDisk bytes');
      _notify();

      // One failing piece takes the whole download down: it would
      // leave a hole the finished file could never fill.
      try {
        await Future.wait([
          for (var i = 0; i < plan.length; i++)
            _fetchPiece(client, e, i, plan[i]),
        ]);
      } catch (_) {
        e.abort = true;
        _log('abort: ${e.id} — a piece gave up, the rest stops too');
        rethrow;
      }
    } finally {
      client.close(force: true);
      if (identical(e.client, client)) e.client = null;
    }
  }

  /// Works out what the download is made of: byte ranges for a file
  /// the server can hand over piecewise, one whole stream when it
  /// cannot, or the segment list for HLS.
  Future<List<_Chunk>> _plan(HttpClient c, DownloadEntry e) async {
    if (e.hls) return _planHls(c, e);
    if (_looksDash(e.url)) return _planDash(c, e);
    return _planPlain(c, e);
  }

  /// A plain file: probed for its size, then split into as many
  /// ranged pieces as the server will take at once. [at] overrides
  /// the address when the bytes come from somewhere other than the
  /// entry's own URL (a DASH representation's single file).
  Future<List<_Chunk>> _planPlain(
    HttpClient c,
    DownloadEntry e, {
    Uri? at,
  }) async {
    final uri = at ?? Uri.parse(e.url);
    final probe = await _probe(c, uri);

    if (probe.ranges && probe.total >= 2 * _minChunk) {
      final count = min(_maxChunks, probe.total ~/ _minChunk);
      final size = (probe.total / count).ceil();
      e.totalBytes = probe.total;
      _log('probe: ${probe.total} bytes, ranges honoured → $count pieces '
          'of ~$size bytes');
      return [
        for (var i = 0; i < count; i++)
          _Chunk(
            uri,
            start: i * size,
            end: min(probe.total - 1, (i + 1) * size - 1),
            file: File('${e.savePath}.part$i'),
          ),
      ];
    }

    _log(probe.ranges
        ? 'probe: ${probe.total} bytes, too small to split → one piece'
        : 'probe: size ${probe.total < 0 ? 'unknown' : probe.total}, '
            'no ranges → one piece');
    e.totalBytes = probe.total;
    return [_Chunk(uri, file: File('${e.savePath}.part0'))];
  }

  Future<List<_Chunk>> _planHls(HttpClient c, DownloadEntry e) async {
    var playlist = Uri.parse(e.url);
    var text = await _readText(c, playlist);

    // A master playlist only points at other playlists: climb to the
    // fattest actual stream, a couple of hops at most.
    for (var hop = 0; hop < 3; hop++) {
      final variant = _bestVariant(text);
      if (variant == null) break;
      _log('hls: master playlist, fattest variant → $variant');
      playlist = playlist.resolve(variant);
      text = await _readText(c, playlist);
    }
    if (_bestVariant(text) != null) {
      _log('hls: still a master playlist after three hops — giving up');
      throw StateError('Could not read the stream playlist');
    }
    if (text.contains('#EXT-X-BYTERANGE')) {
      _log('hls: byte-range segments, not supported');
      throw StateError('This stream packs segments by byte range');
    }
    if (RegExp(r'#EXT-X-KEY:.*METHOD=(?!NONE)').hasMatch(text)) {
      _log('hls: encrypted stream, not supported');
      throw StateError('This stream is encrypted');
    }

    final segments = <Uri>[];
    for (final raw in text.split('\n')) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      segments.add(playlist.resolve(line));
    }
    if (segments.isEmpty) {
      _log('hls: media playlist with no segments');
      throw StateError('The stream has no segments');
    }
    _log('hls: ${segments.length} segments from $playlist');

    e.totalBytes = -1;
    return [
      for (var i = 0; i < segments.length; i++)
        _Chunk(segments[i], file: File('${e.savePath}.part$i')),
    ];
  }

  Future<_Probe> _probe(HttpClient c, Uri uri) async {
    try {
      final resp = await (await c.headUrl(uri)).close();
      await resp.drain<void>();
      if (resp.statusCode == HttpStatus.ok) {
        final len = int.tryParse(
          resp.headers.value(HttpHeaders.contentLengthHeader) ?? '',
        );
        final ranges =
            (resp.headers.value(HttpHeaders.acceptRangesHeader) ?? '')
                .toLowerCase();
        if (len != null && len > 0) {
          _log('probe: HEAD → $len bytes, ranges: '
              '${ranges.contains('bytes')}');
          return _Probe(len, ranges.contains('bytes'));
        }
        _log('probe: HEAD answered 200 with no length, '
            'trying a ranged GET');
      } else {
        _log('probe: HEAD → ${resp.statusCode}, trying a ranged GET');
      }
    } catch (err) {
      // Plenty of servers refuse HEAD; the range probe below still
      // works against them.
      _log('probe: HEAD refused ($err), trying a ranged GET');
    }
    try {
      final req = await c.getUrl(uri);
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
      final resp = await req.close();
      await resp.drain<void>();
      if (resp.statusCode == HttpStatus.partialContent) {
        final header = resp.headers.value(HttpHeaders.contentRangeHeader) ?? '';
        final total =
            int.tryParse(header.substring(header.lastIndexOf('/') + 1));
        _log('probe: ranged GET ${resp.statusCode} → $header');
        if (total != null && total > 0) return _Probe(total, true);
      } else if (resp.statusCode == HttpStatus.ok) {
        final len = resp.headers.contentLength;
        _log('probe: ranged GET ignored, plain body of $len bytes');
        if (len > 0) return _Probe(len, false);
      } else {
        _log('probe: ranged GET → ${resp.statusCode}, size unknown');
      }
    } catch (err) {
      // Without a size the download still runs, just single-stream.
      _log('probe: ranged GET failed ($err), size stays unknown');
    }
    return const _Probe(-1, false);
  }

  /// The address of the fattest variant in a master playlist, or
  /// null when [text] is not one (it has no `#EXT-X-STREAM-INF`).
  String? _bestVariant(String text) {
    final variants = _variants(text);
    if (variants.isEmpty) return null;
    variants.sort((a, b) => b.bandwidth.compareTo(a.bandwidth));
    return variants.first.uri;
  }

  /// Every variant a master playlist points at, as the quality
  /// options the user picks from.
  List<DownloadOption> _hlsOptions(String text, Uri manifest) => [
        for (final variant in _variants(text))
          DownloadOption(
            url: manifest.resolve(variant.uri).toString(),
            label: variant.label,
            detail: variant.detail,
          ),
      ];

  /// All `#EXT-X-STREAM-INF` entries of a master playlist, fattest
  /// first. Empty when [text] is a media playlist instead.
  List<_Variant> _variants(String text) {
    final found = <_Variant>[];
    String? pending;

    for (final raw in text.split('\n')) {
      final line = raw.trim();
      if (line.startsWith('#EXT-X-STREAM-INF')) {
        final attrs = _attrsOf(line.substring(line.indexOf(':') + 1));
        pending = jsonEncode(attrs);
      } else if (line.startsWith('#')) {
        // Only the URI line directly under the tag belongs to it.
        pending = null;
      } else if (line.isNotEmpty && pending != null) {
        final attrs = jsonDecode(pending) as Map<String, Object?>;
        found.add(
          _Variant(
            uri: line,
            bandwidth: int.tryParse('${attrs['BANDWIDTH']}') ?? 0,
            resolution: attrs['RESOLUTION'] as String?,
            name: attrs['NAME'] as String?,
          ),
        );
        pending = null;
      }
    }
    found.sort((a, b) => b.bandwidth.compareTo(a.bandwidth));
    return found;
  }

  // ------------------------------------------------------------- dash

  static bool _looksDash(String url) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    return path.endsWith('.mpd');
  }

  /// The quality options of a DASH manifest: one per representation
  /// that says where its bytes are. Throws when nothing in it can
  /// be fetched, so the caller can fall back to taking it as is.
  List<DownloadOption> _dashOptions(String text, Uri manifest) {
    final duration = _dashDuration(text);
    final options = <DownloadOption>[];

    for (final rep in _dashRepresentations(text)) {
      // Unfetchable representations are left out rather than
      // offered and then failing.
      try {
        _dashMedia(
          rep,
          manifest,
          durationSeconds: duration,
        );
      } catch (_) {
        continue;
      }
      options.add(
        DownloadOption(
          url: manifest.toString(),
          label: rep.isAudio ? 'Audio' : rep.label,
          detail: rep.detail,
          quality: rep.id,
        ),
      );
    }
    if (options.isEmpty) {
      _log('dash: nothing in the manifest can be fetched');
      throw StateError('This manifest does not say where its video is');
    }
    // Biggest picture first, sound last.
    options.sort((a, b) {
      final aAudio = a.label == 'Audio';
      final bAudio = b.label == 'Audio';
      if (aAudio != bAudio) return aAudio ? 1 : -1;
      return b.label.compareTo(a.label);
    });
    return options;
  }

  Future<List<_Chunk>> _planDash(HttpClient c, DownloadEntry e) async {
    final manifest = Uri.parse(e.url);
    final text = await _readText(c, manifest);
    final reps = _dashRepresentations(text);
    if (reps.isEmpty) {
      _log('dash: the manifest has no representations');
      throw StateError('This manifest has no video');
    }

    _Representation? chosen;
    if (e.quality != null) {
      for (final rep in reps) {
        if (rep.id == e.quality) {
          chosen = rep;
          break;
        }
      }
      if (chosen == null) {
        _log('dash: quality "${e.quality}" is gone, taking the best');
      }
    }
    chosen ??= _bestRepresentation(reps);

    final uris = _dashMedia(
      chosen,
      manifest,
      durationSeconds: _dashDuration(text),
    );
    _log('dash: ${chosen.id ?? 'representation'} → ${uris.length} part(s)');

    // A single file is fetched the ordinary way, so the server's
    // ranges can still be used to pull it in parallel.
    if (uris.length == 1 && chosen.template == null && chosen.list == null) {
      return _planPlain(c, e, at: uris.first);
    }

    e.totalBytes = -1;
    return [
      for (var i = 0; i < uris.length; i++)
        _Chunk(uris[i], file: File('${e.savePath}.part$i')),
    ];
  }

  /// The representation worth taking when none was picked: the
  /// biggest picture, falling back to sound.
  static _Representation _bestRepresentation(List<_Representation> reps) {
    var best = reps.first;
    for (final rep in reps) {
      if (rep.isAudio != best.isAudio) {
        if (!rep.isAudio) best = rep;
        continue;
      }
      final better = (rep.height ?? 0) > (best.height ?? 0) ||
          ((rep.height ?? 0) == (best.height ?? 0) &&
              (rep.bandwidth ?? 0) > (best.bandwidth ?? 0));
      if (better) best = rep;
    }
    return best;
  }

  /// The addresses of [rep]'s bytes in the order they must be
  /// stitched: the initialization part first, then every segment —
  /// or the one file it points at.
  List<Uri> _dashMedia(
    _Representation rep,
    Uri manifest, {
    required double? durationSeconds,
  }) {
    final base = rep.baseUrl ?? manifest;

    if (rep.template != null) {
      final template = rep.template!;
      final media = template['media'];
      if (media == null) {
        throw StateError('This representation has no media address');
      }
      final timescale = int.tryParse(template['timescale'] ?? '') ?? 1;
      final segmentLength = int.tryParse(template['duration'] ?? '');
      final startNumber = int.tryParse(template['startNumber'] ?? '') ?? 1;
      final repId = rep.id ?? '';
      final bandwidth = rep.bandwidth ?? 0;

      List<int>? times;
      if (rep.timeline != null) {
        times = _timelineTimes(rep.timeline!, timescale, durationSeconds);
      } else if (segmentLength != null && durationSeconds != null) {
        final count =
            max(1, (durationSeconds * timescale / segmentLength).ceil());
        times = [for (var i = 0; i < count; i++) i * segmentLength];
      }
      if (times == null || times.isEmpty) {
        throw StateError('This stream does not say how long it is');
      }

      final segments = <Uri>[];
      final init = template['initialization'];
      if (init != null) {
        segments.add(
          base.resolve(_fillTemplate(init, repId, bandwidth, startNumber, 0)),
        );
      }
      for (var i = 0; i < times.length; i++) {
        segments.add(
          base.resolve(
            _fillTemplate(media, repId, bandwidth, startNumber + i, times[i]),
          ),
        );
      }
      return segments;
    }

    if (rep.list != null) {
      final list = rep.list!;
      final segments = <Uri>[];
      final init = RegExp(r'<Initialization\b([^>]*?)/\s*>').firstMatch(list);
      if (init != null) {
        final source = _attrsOf(init.group(1)!)['sourceURL'];
        if (source != null) segments.add(base.resolve(source));
      }
      for (final m in RegExp(r'<SegmentURL\b([^>]*?)/\s*>').allMatches(list)) {
        final media = _attrsOf(m.group(1)!)['media'];
        if (media != null) segments.add(base.resolve(media));
      }
      if (segments.isEmpty) throw StateError('This stream lists no segments');
      return segments;
    }

    if (rep.baseUrl != null) return [rep.baseUrl!];
    throw StateError('This representation does not say where it is');
  }

  /// The start time of every segment of a `<SegmentTimeline>`, in
  /// timescale units.
  List<int> _timelineTimes(
    String timeline,
    int timescale,
    double? durationSeconds,
  ) {
    final times = <int>[];
    var cursor = 0;

    for (final m in RegExp(r'<S\b([^>]*?)/\s*>').allMatches(timeline)) {
      final attrs = _attrsOf(m.group(1)!);
      final length = int.tryParse(attrs['d'] ?? '') ?? 0;
      if (length <= 0) continue;
      final start = int.tryParse(attrs['t'] ?? '') ?? cursor;
      var repeat = int.tryParse(attrs['r'] ?? '0') ?? 0;
      if (repeat < 0) {
        // Open ended: runs until the presentation is over.
        repeat = durationSeconds == null
            ? 0
            : max(
                0, ((durationSeconds * timescale - start) / length).ceil() - 1);
      }
      for (var i = 0; i <= repeat; i++) {
        times.add(start + i * length);
      }
      cursor = start + (repeat + 1) * length;
    }
    return times;
  }

  /// Every `<Representation>` of a DASH manifest, with the base
  /// address and the template or segment list it inherits from the
  /// adaptation set around it.
  List<_Representation> _dashRepresentations(String text) {
    final periodAt = text.indexOf('<Period');
    final head = periodAt < 0 ? text : text.substring(0, periodAt);
    final periodTag = RegExp(r'<Period\b([^>]*)>').firstMatch(text);
    final bodyStart = periodTag?.end ?? 0;
    final bodyEnd = text.indexOf('</Period>');
    final periodBody = text.substring(
      bodyStart,
      bodyEnd < 0 ? text.length : bodyEnd,
    );
    final periodBase = _resolveBase(
      _resolveBase(null, _leadingBaseUrl(head)),
      _leadingBaseUrl(_before(periodBody, '<AdaptationSet')),
    );

    final reps = <_Representation>[];
    final adaptationSets = RegExp(
      r'<AdaptationSet\b([^>]*)>(.*?)</AdaptationSet>',
      dotAll: true,
    );
    for (final adaptation in adaptationSets.allMatches(periodBody)) {
      final adaptationAttrs = _attrsOf(adaptation.group(1)!);
      final adaptationBody = adaptation.group(2)!;
      final adaptationBase = _resolveBase(
        periodBase,
        _leadingBaseUrl(_before(adaptationBody, '<Representation')),
      );
      final inheritedTemplate = _tagAttrs(adaptationBody, 'SegmentTemplate');
      final inheritedList = _tagBody(adaptationBody, 'SegmentList');
      final inheritedTimeline = _tagBody(adaptationBody, 'SegmentTimeline');

      final representationRe = RegExp(
        r'<Representation\b([^>]*?)(?:/>|>(.*?)</Representation>)',
        dotAll: true,
      );
      for (final match in representationRe.allMatches(adaptationBody)) {
        final body = match.group(2) ?? '';
        reps.add(
          _Representation(
            attrs: {...adaptationAttrs, ..._attrsOf(match.group(1)!)},
            body: body,
            baseUrl: _resolveBase(adaptationBase, _leadingBaseUrl(body)),
            template: _tagAttrs(body, 'SegmentTemplate') ?? inheritedTemplate,
            list: _tagBody(body, 'SegmentList') ?? inheritedList,
            timeline: _tagBody(body, 'SegmentTimeline') ?? inheritedTimeline,
          ),
        );
      }
    }
    return reps;
  }

  /// The length of the whole presentation in seconds, from the
  /// `PT1H2M3S` on the manifest or on its period.
  double? _dashDuration(String text) {
    final declared = RegExp(
      r'(?:mediaPresentationDuration|duration)="([^"]+)"',
    ).allMatches(text);
    for (final match in declared) {
      final seconds = _parseIsoDuration(match.group(1)!);
      if (seconds != null) return seconds;
    }
    return null;
  }

  static double? _parseIsoDuration(String value) {
    final match = RegExp(
      r'^PT(?:(\d+(?:\.\d+)?)H)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)S)?$',
    ).firstMatch(value.trim());
    if (match == null) return null;
    final hours = double.tryParse(match.group(1) ?? '') ?? 0;
    final minutes = double.tryParse(match.group(2) ?? '') ?? 0;
    final seconds = double.tryParse(match.group(3) ?? '') ?? 0;
    if (hours == 0 && minutes == 0 && seconds == 0) return null;
    return hours * 3600 + minutes * 60 + seconds;
  }

  /// `BANDWIDTH=400000,RESOLUTION=640x360,CODECS="avc1,mp4a"` → the
  /// map behind it, with the quotes taken off the values.
  static Map<String, String> _attrsOf(String source) {
    final attrs = <String, String>{};
    final pair = RegExp(r'([A-Za-z0-9_:-]+)\s*=\s*("(?:[^"]*)"|[^,]*)');
    for (final match in pair.allMatches(source)) {
      var value = match.group(2)!.trim();
      if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
        value = value.substring(1, value.length - 1);
      }
      attrs[match.group(1)!] = value;
    }
    return attrs;
  }

  /// The attributes of the first `<tag ...>` of [xml], null when
  /// there is none.
  static Map<String, String>? _tagAttrs(String xml, String tag) {
    final match = RegExp('<$tag\\b([^>]*?)/\\s*>').firstMatch(xml);
    return match == null ? null : _attrsOf(match.group(1)!);
  }

  /// What sits between `<tag ...>` and `</tag>`, null when there is
  /// no such tag.
  static String? _tagBody(String xml, String tag) {
    final match = RegExp(
      '<$tag\\b[^>]*>(.*?)</$tag>',
      dotAll: true,
    ).firstMatch(xml);
    return match?.group(1);
  }

  /// The text of [xml] before its first [tag].
  static String _before(String xml, String tag) {
    final at = xml.indexOf(tag);
    return at < 0 ? xml : xml.substring(0, at);
  }

  /// The first `<BaseURL>` that belongs to this level of the
  /// manifest — not one further down inside a representation.
  static String? _leadingBaseUrl(String xml) {
    final at = xml.indexOf('<BaseURL');
    if (at < 0) return null;
    final match = RegExp(r'<BaseURL>\s*([^<]+?)\s*</BaseURL>').firstMatch(xml);
    return match?.group(1);
  }

  /// Chains one `<BaseURL>` onto the address it hangs from: a
  /// relative one resolves against it, an absolute one replaces it,
  /// and nothing leaves what was there alone.
  static Uri? _resolveBase(Uri? parent, String? child) {
    if (child == null || child.trim().isEmpty) return parent;
    final uri = Uri.tryParse(child.trim());
    if (uri == null) return parent;
    if (parent == null) return uri;
    return parent.resolveUri(uri);
  }

  /// Fills a `$RepresentationID$`, `$Bandwidth$`, `$Number$` and
  /// `$Time$` template, honouring the `%05d` padding some manifests
  /// write and `$$` as a literal dollar.
  static String _fillTemplate(
    String template,
    String repId,
    int bandwidth,
    int number,
    int time,
  ) {
    var out = template.replaceAll(r'$$', '\u0000');
    out = out.replaceAllMapped(
      RegExp(r'\$([A-Za-z]+)(?:%0(\d+)d)?\$'),
      (match) {
        final width = int.tryParse(match.group(2) ?? '') ?? 0;
        String pad(int value) =>
            width > 0 ? value.toString().padLeft(width, '0') : '$value';
        return switch (match.group(1)) {
          'RepresentationID' => repId,
          'Bandwidth' => pad(bandwidth),
          'Number' => pad(number),
          'Time' => pad(time),
          _ => match.group(0)!,
        };
      },
    );
    return out.replaceAll('\u0000', r'$');
  }

  Future<String> _readText(HttpClient c, Uri uri) async {
    final resp = await (await c.getUrl(uri)).close();
    final bytes = await resp.expand((chunk) => chunk).toList();
    if (resp.statusCode != HttpStatus.ok) {
      _log('playlist: ${uri.path} → HTTP ${resp.statusCode}');
      throw HttpException('HTTP ${resp.statusCode}', uri: uri);
    }
    _log('playlist: read ${bytes.length} bytes from $uri');
    return utf8.decode(bytes, allowMalformed: true);
  }

  Future<void> _fetchPiece(
    HttpClient c,
    DownloadEntry e,
    int index,
    _Chunk chunk,
  ) async {
    if (e.abort) throw const _Aborted();
    final state = e.pieceAt(index);
    // A piece the list says is done is only skipped while its file
    // is really there — a missing part is fetched again.
    if (e.finished.contains(index) && chunk.file.existsSync()) {
      _log('piece $index: already on disk, skipped');
      state
        ?..done = true
        ..active = false
        ..have = chunk.file.lengthSync();
      return;
    }

    // The HLS plan is long: segments are small and a stream server
    // wants a few at a time, not all of them at once.
    if (e.hls) await _gate.acquire();
    try {
      var attempt = 0;
      while (true) {
        if (e.abort) throw const _Aborted();
        try {
          state?.active = true;
          await _streamPiece(c, e, chunk, index);
          e.finished.add(index);
          state
            ?..done = true
            ..active = false
            ..have = chunk.file.lengthSync();
          _log('piece $index: complete (${chunk.file.lengthSync()} bytes)');
          return;
        } catch (err) {
          state?.active = false;
          if (e.abort) throw const _Aborted();
          if (++attempt >= 4) {
            _log('piece $index: gave up after $attempt attempts — $err');
            rethrow;
          }
          // A dropped connection is the normal case for a long
          // file: wait a moment, then ask for what is missing.
          state?.attempt = attempt;
          _log('piece $index: attempt $attempt failed ($err), '
              'retrying in ${attempt}s');
          await Future<void>.delayed(Duration(seconds: attempt));
        }
      }
    } finally {
      if (e.hls) _gate.release();
    }
  }

  Future<void> _streamPiece(
    HttpClient c,
    DownloadEntry e,
    _Chunk chunk,
    int index,
  ) async {
    var have = chunk.file.existsSync() ? chunk.file.lengthSync() : 0;
    final wanted = chunk.length;
    final state = e.pieceAt(index);
    state
      ?..have = have
      ..wanted = wanted
      ..attempt = 0;
    if (wanted != null && have >= wanted) return;

    final req = await c.getUrl(chunk.url);
    String? range;
    if (have > 0 || chunk.start != null) {
      final from = (chunk.start ?? 0) + have;
      final to = chunk.end;
      range = to == null ? 'bytes=$from-' : 'bytes=$from-$to';
      req.headers.set(HttpHeaders.rangeHeader, range);
    }
    state?.range = range;
    final resp = await req.close();
    _log('get ${chunk.url} ${range ?? '(no range)'} → ${resp.statusCode}');

    if (resp.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
      // Everything this piece wanted is already on disk.
      await resp.drain<void>();
      _log('piece: 416, what was asked for is already on disk');
      return;
    }
    if (resp.statusCode == HttpStatus.ok) {
      if (have > 0) {
        // The server ignored the resume and is sending the whole
        // body: the part has to start over.
        _log('piece: resume ignored, restarting from 0 '
            '(-$have bytes)');
        chunk.file.writeAsBytesSync(const [], flush: true);
        e.doneBytes -= have;
        have = 0;
        state?.have = 0;
      }
      if (chunk.start != null) {
        // Every piece would get the same bytes then, which cannot
        // be stitched into anything.
        await resp.drain<void>();
        _log('piece: 200 for a ranged piece — the server has no '
            'range support');
        throw StateError('The server does not support ranges');
      }
    } else if (resp.statusCode != HttpStatus.partialContent) {
      await resp.drain<void>();
      _log('piece: refused with HTTP ${resp.statusCode}');
      throw HttpException('HTTP ${resp.statusCode}', uri: chunk.url);
    }

    if (e.totalBytes < 0) {
      final total = resp.headers.contentLength;
      if (total > 0) {
        e.totalBytes = chunk.start == null ? total : chunk.start! + total;
        _log('size learned from the body: ${e.totalBytes} bytes');
      }
    }

    final sink = await chunk.file.open(mode: FileMode.append);
    var written = 0;
    try {
      await for (final data in resp) {
        if (e.abort) throw const _Aborted();
        sink.writeFromSync(data);
        written += data.length;
        e.doneBytes += data.length;
        state?.have = have + written;
      }
      await sink.flush();
      _log('piece: wrote $written bytes from ${chunk.url}');
    } finally {
      await sink.close();
    }
  }

  /// Stitches the pieces, in order, into the finished file and
  /// clears the parts away.
  Future<void> _assemble(DownloadEntry e) async {
    for (var i = 0; i < e.chunks; i++) {
      if (!File('${e.savePath}.part$i').existsSync()) {
        _log('stitch: piece $i is missing — ${e.id} cannot finish');
        throw StateError('A piece of the file is missing');
      }
    }
    _log('stitch: joining ${e.chunks} pieces into "${e.fileName}"');
    final out = File(e.savePath);
    final sink = await out.open(mode: FileMode.write);
    try {
      for (var i = 0; i < e.chunks; i++) {
        await for (final data in File('${e.savePath}.part$i').openRead()) {
          sink.writeFromSync(data);
        }
      }
    } finally {
      await sink.close();
    }
    for (var i = 0; i < e.chunks; i++) {
      final part = File('${e.savePath}.part$i');
      if (part.existsSync()) {
        try {
          part.deleteSync();
        } catch (_) {}
      }
    }
    e.doneBytes = out.lengthSync();
    e.totalBytes = e.doneBytes;
    _log('stitch: finished, ${e.doneBytes} bytes, pieces removed');
  }

  // ------------------------------------------------------------- list

  void _startTicker(DownloadEntry e) {
    e
      .._lastTick = DateTime.now()
      .._lastBytes = e.doneBytes;
    if (_ticker != null) return;
    _log('ticker: progress reporting on');
    _ticker = Timer.periodic(const Duration(milliseconds: 250), (_) {
      final now = DateTime.now();
      var running = false;
      for (final entry in _entries) {
        if (entry.status != DownloadStatus.running) continue;
        running = true;
        final seconds = now.difference(entry._lastTick).inMicroseconds / 1e6;
        if (seconds > 0) {
          entry.speed = (entry.doneBytes - entry._lastBytes) / seconds;
          entry
            .._lastTick = now
            .._lastBytes = entry.doneBytes;
        }
      }
      _notify();
      if (!running) {
        _ticker?.cancel();
        _ticker = null;
      }
    });
  }

  void _stopTickerWhenIdle() {
    final running = _entries.any((e) => e.status == DownloadStatus.running);
    if (!running) {
      if (_ticker != null) _log('ticker: nothing running, reporting off');
      _ticker?.cancel();
      _ticker = null;
    }
  }

  void _notify() => _updates.add(List.of(_entries));

  // ------------------------------------------------------- saved list

  File get _store => File(
        '$_dirPath${Platform.pathSeparator}downloads.json',
      );

  void _save() {
    if (_dirPath == null) return;
    try {
      _store.writeAsStringSync(
        jsonEncode([for (final e in _entries) e.toMap()]),
        flush: true,
      );
      final count = _entries.length;
      _log('save: $count entr${count == 1 ? 'y' : 'ies'}');
    } catch (err) {
      // A list that cannot be written down still works for this run.
      _log('save: could not write downloads.json — $err');
    }
  }

  void _load() {
    if (_dirPath == null) return;
    try {
      if (!_store.existsSync()) {
        _log('load: nothing saved yet in $_dirPath');
        return;
      }
      final raw = jsonDecode(_store.readAsStringSync());
      _entries
        ..clear()
        ..addAll(
          (raw as List).cast<Map<String, Object?>>().map(DownloadEntry.fromMap),
        );
      final count = _entries.length;
      _log('load: $count entr${count == 1 ? 'y' : 'ies'} '
          'from downloads.json');
    } catch (err) {
      _log('load: downloads.json unreadable ($err), starting empty');
      _entries.clear();
    }
    for (final e in _entries) {
      if (e.status == DownloadStatus.running ||
          e.status == DownloadStatus.queued) {
        // The app was killed mid-fetch: what is on disk is still
        // there, it just needs a resume.
        _log('load: ${e.id} was ${e.status.name} at shutdown → paused');
        e
          ..status = DownloadStatus.paused
          ..speed = 0;
      }
      if (e.status == DownloadStatus.done) {
        final file = File(e.savePath);
        if (file.existsSync()) {
          e.doneBytes = file.lengthSync();
        } else {
          _log('load: ${e.id} was done but "${e.fileName}" is gone '
              '→ paused');
          e.status = DownloadStatus.paused;
        }
      }
    }
  }

  // ------------------------------------------------------------ naming

  static bool _looksHls(String url) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    return path.endsWith('.m3u8') || path.contains('.m3u8/');
  }

  /// The file name a download gets from its address alone: the
  /// last thing in the address, cleaned up, with a guessed
  /// extension when the address does not carry one (signed CDN
  /// addresses often do not), or `video.mp4` when it carries no
  /// name at all.
  static String nameFor(String url, {bool hls = false}) => _nameFor(url, hls);

  static String _nameFor(String url, bool hls) =>
      _serverName(url, hls) ?? _withExtension('video', hls);

  /// What the server calls the file: the last thing in the
  /// address, cleaned up and given an extension the player will
  /// recognise. Null when the address carries no name of its own
  /// — `https://cdn.example.com/` names nothing.
  static String? _serverName(String url, bool hls) {
    final uri = Uri.tryParse(url);
    var name = '';
    if (uri != null) {
      for (final segment in uri.pathSegments.reversed) {
        if (segment.isNotEmpty) {
          name = segment;
          break;
        }
      }
      try {
        name = Uri.decodeComponent(name);
      } catch (_) {
        // Already decoded, or not decodable: keep it as it came.
      }
    }
    name = name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
    if (name.isEmpty || name == '.' || name == '..') return null;
    return _withExtension(name, hls);
  }

  /// The extension a name still needs: `.m3u8` and `.mpd` stand
  /// for what they actually save as, and a name with no dot at
  /// all gets a guessed one so the player recognises the file.
  static String _withExtension(String name, bool hls) {
    if (hls && name.toLowerCase().endsWith('.m3u8')) {
      // The playlist is not what gets saved: its segments are.
      return '${name.substring(0, name.length - 5)}.ts';
    }
    if (name.toLowerCase().endsWith('.mpd')) {
      // Nor is the manifest: the chosen representation is.
      return '${name.substring(0, name.length - 4)}.mp4';
    }
    if (!name.contains('.')) return '$name.${hls ? 'ts' : 'mp4'}';
    return name;
  }

  /// The title a download is saved under when its address carries
  /// no name of its own: the page (or the user) already gave the
  /// video a title, so that is what the file is called. Null when
  /// there is no title either.
  static String? _titleName(String? title, bool hls) {
    if (title == null) return null;
    final name = title.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_').trim();
    if (name.isEmpty) return null;
    final hasExtension = RegExp(r'\.[A-Za-z0-9]{1,5}$').hasMatch(name);
    return hasExtension ? name : '$name.${hls ? 'ts' : 'mp4'}';
  }

  /// Last resort: where the file came from, so two nameless
  /// downloads from one host still read apart —
  /// `cdn.example.com video.mp4`.
  static String _domainName(String url, bool hls) {
    final host = (Uri.tryParse(url)?.host ?? '')
        .replaceAll(RegExp(r'[\\/:*?"<>|:]'), '_');
    final fallback = _withExtension('video', hls);
    return host.isEmpty ? fallback : '$host $fallback';
  }

  /// Keeps two downloads of the same name from writing over each
  /// other: `movie.mp4`, `movie (2).mp4`, ...
  ///
  /// Both count: a finished file on disk, and a name another entry
  /// on the list is already going to use (it may not have written
  /// anything yet).
  String _uniqueName(String name) {
    final dot = name.lastIndexOf('.');
    final base = dot <= 0 ? name : name.substring(0, dot);
    final ext = dot <= 0 ? '' : name.substring(dot);
    final hasFolder = _dirPath != null && _dirPath.isNotEmpty;

    bool taken(String candidate) {
      final inList = _entries.any(
        (e) => e.dirPath == _dirPath && e.fileName == candidate,
      );
      if (inList) return true;
      if (!hasFolder) return false;
      return File('$_dirPath${Platform.pathSeparator}$candidate').existsSync();
    }

    var candidate = name;
    var n = 1;
    while (taken(candidate)) {
      n++;
      candidate = '$base ($n)$ext';
    }
    return candidate;
  }

  /// Throws away pieces left behind by a download that is gone, so
  /// a fresh one never mistakes them for its own progress.
  void _wipeParts(DownloadEntry entry) {
    if (entry.dirPath.isEmpty) return;
    // Another entry is fetching under the same name right now: its
    // pieces are live, not leftovers.
    final busy = _entries.any(
      (other) =>
          other.dirPath == entry.dirPath &&
          other.fileName == entry.fileName &&
          (other.status == DownloadStatus.running ||
              other.status == DownloadStatus.queued),
    );
    if (busy) return;

    final dir = Directory(entry.dirPath);
    if (!dir.existsSync()) return;
    final prefix = '${entry.fileName}.part';
    for (final item in dir.listSync()) {
      if (item is! File) continue;
      final name = item.path.split(Platform.pathSeparator).last;
      if (!name.startsWith(prefix)) continue;
      try {
        item.deleteSync();
        _log('wipe: dropped leftover "$name"');
      } catch (err) {
        // Already gone, or held by something else: the next run
        // will deal with it.
        _log('wipe: could not drop "$name" — $err');
      }
    }
  }
}
