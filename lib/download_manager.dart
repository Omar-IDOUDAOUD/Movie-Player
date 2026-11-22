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
    this.hls = false,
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

  /// Whether [url] is a HLS playlist: its segments are fetched one
  /// by one and stitched together, instead of one byte stream.
  bool hls;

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
        'hls': hls,
        'totalBytes': totalBytes,
        'doneBytes': doneBytes,
        'status': status.name,
        'error': error,
        'finished': finished.toList(),
      };

  factory DownloadEntry.fromMap(Map<String, Object?> map) => DownloadEntry(
        id: map['id']! as String,
        url: map['url']! as String,
        fileName: map['fileName']! as String,
        dirPath: map['dirPath']! as String,
        pageTitle: map['pageTitle'] as String?,
        hls: map['hls'] as bool? ?? false,
      )
        ..totalBytes = map['totalBytes'] as int? ?? -1
        ..doneBytes = map['doneBytes'] as int? ?? 0
        ..status = DownloadStatus.values.firstWhere(
          (s) => s.name == map['status'],
          orElse: () => DownloadStatus.paused,
        )
        ..error = map['error'] as String?
        ..finished.addAll(
          (map['finished'] as List?)?.cast<int>() ?? const <int>[],
        );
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
  DownloadManager({required Directory? directory, this.runner})
      : _dirPath = directory?.path;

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
  Future<DownloadEntry> start(String url, {String? pageTitle}) async {
    final hls = _looksHls(url);
    final known = _entries.cast<DownloadEntry?>().firstWhere(
          (e) => e!.url == url && e.status != DownloadStatus.done,
          orElse: () => null,
        );
    if (known != null) {
      _log('start: already on the list as ${known.id} '
          '(${known.status.name}) — $url');
           
      return known;
    }

    final dirPath = _dirPath ?? '';
    final entry = DownloadEntry(
      id: '${DateTime.now().microsecondsSinceEpoch}-${_entries.length}',
      url: url,
      fileName: _uniqueName(_nameFor(url, hls)),
      dirPath: dirPath,
      pageTitle: pageTitle,
      hls: hls,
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
          '(${hls ? 'hls' : 'file'}, from ${pageTitle ?? 'no page'}) — $url');
      _execute(entry);
    }
    return entry;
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
    final uri = Uri.parse(e.url);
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
  ///
  /// The line under each `#EXT-X-STREAM-INF` is the playlist it
  /// points at; the highest `BANDWIDTH` wins.
  String? _bestVariant(String text) {
    String? best;
    var bestBandwidth = -1;
    String? pending;

    for (final raw in text.split('\n')) {
      final line = raw.trim();
      if (line.startsWith('#EXT-X-STREAM-INF')) {
        final match = RegExp(r'BANDWIDTH=(\d+)').firstMatch(line);
        pending = match?.group(1) ?? '0';
      } else if (line.isNotEmpty && !line.startsWith('#') && pending != null) {
        final bandwidth = int.tryParse(pending) ?? 0;
        if (bandwidth > bestBandwidth) {
          bestBandwidth = bandwidth;
          best = line;
        }
        pending = null;
      }
    }
    return best;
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
    // A piece the list says is done is only skipped while its file
    // is really there — a missing part is fetched again.
    if (e.finished.contains(index) && chunk.file.existsSync()) {
      _log('piece $index: already on disk, skipped');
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
          await _streamPiece(c, e, chunk);
          e.finished.add(index);
          _log('piece $index: complete (${chunk.file.lengthSync()} bytes)');
          return;
        } catch (err) {
          if (e.abort) throw const _Aborted();
          if (++attempt >= 4) {
            _log('piece $index: gave up after $attempt attempts — $err');
            rethrow;
          }
          // A dropped connection is the normal case for a long
          // file: wait a moment, then ask for what is missing.
          _log('piece $index: attempt $attempt failed ($err), '
              'retrying in ${attempt}s');
          await Future<void>.delayed(Duration(seconds: attempt));
        }
      }
    } finally {
      if (e.hls) _gate.release();
    }
  }

  Future<void> _streamPiece(HttpClient c, DownloadEntry e, _Chunk chunk) async {
    var have = chunk.file.existsSync() ? chunk.file.lengthSync() : 0;
    final wanted = chunk.length;
    if (wanted != null && have >= wanted) return;

    final req = await c.getUrl(chunk.url);
    String? range;
    if (have > 0 || chunk.start != null) {
      final from = (chunk.start ?? 0) + have;
      final to = chunk.end;
      range = to == null ? 'bytes=$from-' : 'bytes=$from-$to';
      req.headers.set(HttpHeaders.rangeHeader, range);
    }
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

  /// The file name a download gets: the last thing in the address,
  /// cleaned up, with a guessed extension when the address does not
  /// carry one (signed CDN addresses often do not).
  static String nameFor(String url, {bool hls = false}) => _nameFor(url, hls);

  static String _nameFor(String url, bool hls) {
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
    if (name.isEmpty || name == '.' || name == '..') name = 'video';
    if (hls && name.toLowerCase().endsWith('.m3u8')) {
      // The playlist is not what gets saved: its segments are.
      name = '${name.substring(0, name.length - 5)}.ts';
    } else if (!name.contains('.')) {
      name = '$name.${hls ? 'ts' : 'mp4'}';
    }
    return name;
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
