// Tests for the segmented, resumable downloader.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:movie_player/download_manager.dart';

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('mplayer_downloads');
  });

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  /// A loopback server that honours `Range` requests the way a CDN
  /// does: HEAD reports the size and accepts ranges, a ranged GET
  /// answers 206 with the asked-for slice.
  ///
  /// [seenRanges] collects every range header it was asked for, so
  /// a test can prove a resume really continued instead of starting
  /// over.
  Future<HttpServer> serve(List<int> body, List<String> seenRanges) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader);
      if (range != null) seenRanges.add(range);

      final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range ?? '');
      if (match == null) {
        request.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        request.response.headers.contentLength = body.length;
        if (request.method != 'HEAD') request.response.add(body);
        await request.response.close();
        return;
      }

      final start = int.parse(match.group(1)!);
      final end = match.group(2)!.isEmpty
          ? body.length - 1
          : int.parse(match.group(2)!);
      request.response.statusCode = HttpStatus.partialContent;
      request.response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/${body.length}',
      );
      request.response.add(body.sublist(start, end + 1));
      await request.response.close();
    });
    return server;
  }

  /// Waits for [entry] to reach [want], failing with its error when
  /// it gives up instead.
  Future<void> waitFor(
    DownloadEntry entry,
    DownloadStatus want, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (entry.status != want) {
      if (entry.status == DownloadStatus.error) {
        fail('download failed instead: ${entry.error}');
      }
      if (DateTime.now().isAfter(deadline)) {
        fail('still ${entry.status} after ${timeout.inSeconds}s');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  group('file names', () {
    test('the last thing in the address becomes the file name', () {
      expect(
        DownloadManager.nameFor(
          'https://cdn.example.com/movies/the-thing.mp4?sig=1',
        ),
        'the-thing.mp4',
      );
      // No extension anywhere: guessed, so the player recognises it.
      expect(
        DownloadManager.nameFor('https://cdn.example.com/files/'),
        'files.mp4',
      );
      expect(DownloadManager.nameFor('https://cdn.example.com/'), 'video.mp4');
      // Percent escapes are decoded and path trouble is cleaned up.
      expect(
        DownloadManager.nameFor('https://cdn.example.com/a%20b%3Fc.mkv'),
        'a b_c.mkv',
      );
    });

    test('a playlist saves as the stream it stands for', () {
      expect(
        DownloadManager.nameFor('http://tv.example.com/hls/master.m3u8',
            hls: true),
        'master.ts',
      );
      expect(
        DownloadManager.nameFor('http://tv.example.com/hls/720p', hls: true),
        '720p.ts',
      );
    });

    test('a nameless address falls back to the title, then the host', () async {
      final manager = DownloadManager(directory: dir, runner: (entry) async {});
      DownloadManager.install(manager);

      // Nothing in the address to name the file with, so the title
      // the video was found under becomes its name.
      final titled = await manager.start(
        'https://cdn.example.com/?v=1',
        pageTitle: 'Some Show',
      );
      expect(titled.fileName, 'Some Show.mp4');

      // No title either: where it came from keeps nameless
      // downloads apart, a repeat gaining the usual suffix.
      final bare = await manager.start('https://cdn.example.com/?v=2');
      expect(bare.fileName, 'cdn.example.com video.mp4');
      final again = await manager.start('https://cdn.example.com/?v=3');
      expect(again.fileName, 'cdn.example.com video (2).mp4');
    });

    test('what the server calls the file comes before the title', () async {
      final manager = DownloadManager(directory: dir, runner: (entry) async {});
      DownloadManager.install(manager);

      final entry = await manager.start(
        'https://cdn.example.com/movies/the-thing.mp4',
        pageTitle: 'Some Show',
      );
      expect(entry.fileName, 'the-thing.mp4');
    });
  });

  group('segmented fetching', () {
    test('a file is fetched in pieces and stitched back together', () async {
      final body = List<int>.generate(2 * 1024 * 1024, (i) => i % 251);
      final server = await serve(body, []);
      final manager = DownloadManager(directory: dir);
      DownloadManager.install(manager);

      final entry = await manager.start(
        'http://127.0.0.1:${server.port}/movie.mp4',
      );
      await waitFor(entry, DownloadStatus.done);

      // Big enough to be split: 2 MB over the 512 KB minimum.
      expect(entry.chunks, greaterThan(1));
      expect(File(entry.savePath).readAsBytesSync(), body);
      // Nothing left of the pieces once they are stitched.
      expect(
          dir.listSync().whereType<File>().any((f) => f.path.contains('.part')),
          isFalse);

      await server.close(force: true);
    });

    test('a paused download continues from the bytes on disk', () async {
      final body = List<int>.generate(100 * 1024, (i) => i % 127);
      final seenRanges = <String>[];
      final server = await serve(body, seenRanges);
      final url = 'http://127.0.0.1:${server.port}/clip.mp4';

      // The first run gets queued, writes 40 KB of it and then the
      // app goes away — exactly what a pause or a kill looks like.
      final first = DownloadManager(directory: dir, runner: (entry) async {});
      DownloadManager.install(first);
      await first.start(url);
      File('${dir.path}${Platform.pathSeparator}clip.mp4.part0')
          .writeAsBytesSync(body.sublist(0, 40 * 1024));

      // Coming back reads the same folder: the download is there,
      // paused, and resumes by asking for what is missing.
      final restarted = DownloadManager(directory: dir);
      DownloadManager.install(restarted);
      final entry = restarted.entries.single;
      expect(entry.status, DownloadStatus.paused);

      await restarted.resume(entry.id);
      await waitFor(entry, DownloadStatus.done);

      expect(seenRanges, contains('bytes=40960-'));
      expect(File(entry.savePath).readAsBytesSync(), body);

      await server.close(force: true);
    });

    test('pieces of a deleted download do not poison a fresh one', () async {
      final body = List<int>.generate(64 * 1024, (i) => i % 97);
      final seenRanges = <String>[];
      final server = await serve(body, seenRanges);

      // What a download that was deleted mid-run leaves in the
      // folder: bytes that belong to nothing.
      File('${dir.path}${Platform.pathSeparator}clip.mp4.part0')
          .writeAsBytesSync(List<int>.filled(10 * 1024, 7));

      final manager = DownloadManager(directory: dir);
      DownloadManager.install(manager);
      final entry = await manager.start(
        'http://127.0.0.1:${server.port}/clip.mp4',
      );
      await waitFor(entry, DownloadStatus.done);

      // It started over instead of stitching foreign bytes on.
      expect(seenRanges, isNot(contains('bytes=10240-')));
      expect(File(entry.savePath).readAsBytesSync(), body);

      await server.close(force: true);
    });

    test('the fattest variant of a master playlist is the one saved', () async {
      final requests = <String>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final path = request.uri.path;
        requests.add(path);
        final body = switch (path) {
          '/master.m3u8' => '#EXTM3U\n'
              '#EXT-X-STREAM-INF:BANDWIDTH=400000,RESOLUTION=640x360\n'
              'low.m3u8\n'
              '#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1920x1080\n'
              'hi.m3u8\n',
          '/hi.m3u8' => '#EXTM3U\n#EXTINF:4,\nseg0.ts\n#EXTINF:4,\nseg1.ts\n',
          '/seg0.ts' => 'HIGHSEGMENTDATA',
          '/seg1.ts' => 'HIGHSEGMENTDATA',
          '/low.m3u8' => '#EXTM3U\n#EXTINF:4,\nseg0.ts\n',
          _ => '',
        };
        request.response.headers.contentLength = body.length;
        if (request.method != 'HEAD') {
          request.response.write(body);
        }
        await request.response.close();
      });

      final manager = DownloadManager(directory: dir);
      DownloadManager.install(manager);
      final entry = await manager.start(
        'http://127.0.0.1:${server.port}/master.m3u8',
        pageTitle: 'Some Show',
      );
      await waitFor(entry, DownloadStatus.done);

      expect(entry.fileName, 'master.ts');
      expect(entry.pageTitle, 'Some Show');
      // The low variant was never even opened.
      expect(requests, isNot(contains('/low.m3u8')));
      expect(
        File(entry.savePath).readAsStringSync(),
        'HIGHSEGMENTDATAHIGHSEGMENTDATA',
      );

      await server.close(force: true);
    });
  });

  group('quality options', () {
    /// A server with a HLS master playlist, its two variants, and a
    /// DASH manifest with a video and an audio representation.
    Future<HttpServer> serveManifests() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final body = switch (request.uri.path) {
          '/master.m3u8' => '#EXTM3U\n'
              '#EXT-X-STREAM-INF:BANDWIDTH=400000,RESOLUTION=640x360\n'
              'low.m3u8\n'
              '#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1920x1080\n'
              'hi.m3u8\n',
          '/hi.m3u8' => '#EXTM3U\n#EXTINF:4,\nseg0.ts\n',
          '/low.m3u8' => '#EXTM3U\n#EXTINF:4,\nseg0.ts\n',
          '/seg0.ts' => 'SEGMENTDATA',
          '/movie.mpd' => '<?xml version="1.0"?>\n'
              '<MPD mediaPresentationDuration="PT8S" '
              'minBufferTime="PT1.5S">\n'
              '<Period>\n'
              '<AdaptationSet mimeType="video/mp4">\n'
              '<SegmentList>\n'
              '<Initialization sourceURL="init.mp4"/>\n'
              '<SegmentURL media="v720.mp4"/>\n'
              '</SegmentList>\n'
              '<Representation id="v720" bandwidth="2500000" '
              'width="1280" height="720" codecs="avc1.64001f"/>\n'
              '<Representation id="v480" bandwidth="1000000" '
              'width="854" height="480" codecs="avc1.4d401e"/>\n'
              '</AdaptationSet>\n'
              '<AdaptationSet mimeType="audio/mp4">\n'
              '<SegmentList>\n'
              '<Initialization sourceURL="init-a.mp4"/>\n'
              '<SegmentURL media="a.mp4"/>\n'
              '</SegmentList>\n'
              '<Representation id="a64" bandwidth="64000" '
              'width="0" height="0" codecs="mp4a.40.2"/>\n'
              '</AdaptationSet>\n'
              '</Period>\n'
              '</MPD>\n',
          '/init.mp4' => 'INIT',
          '/v720.mp4' => 'VIDEO720',
          _ => '',
        };
        request.response.headers.contentLength = body.length;
        if (request.method != 'HEAD') request.response.write(body);
        await request.response.close();
      });
      return server;
    }

    test('a plain file has nothing to choose', () async {
      final manager = DownloadManager(directory: dir);
      final inspection = await manager.inspect(
        'https://cdn.example.com/movies/the-thing.mp4?sig=1',
      );
      expect(inspection.options, isEmpty);
      expect(inspection.fileName, 'the-thing.mp4');
    });

    test('a master playlist offers every variant, fattest first', () async {
      final server = await serveManifests();
      final manager = DownloadManager(directory: dir);
      DownloadManager.install(manager);

      final inspection =
          await manager.inspect('http://127.0.0.1:${server.port}/master.m3u8');

      expect(inspection.options, hasLength(2));
      expect(inspection.options.first.label, '1080p');
      expect(inspection.options.first.detail, '2000 kbps');
      expect(
        inspection.options.first.url,
        'http://127.0.0.1:${server.port}/hi.m3u8',
      );
      expect(inspection.options.last.label, '360p');
      // The manifest name, not the playlist it points at.
      expect(inspection.fileName, 'master.ts');

      await server.close(force: true);
    });

    test('a DASH manifest offers one row per representation', () async {
      final server = await serveManifests();
      final manager = DownloadManager(directory: dir);
      DownloadManager.install(manager);

      final inspection =
          await manager.inspect('http://127.0.0.1:${server.port}/movie.mpd');

      expect(inspection.fileName, 'movie.mp4');
      expect(inspection.options.map((o) => o.label), ['720p', '480p', 'Audio']);
      expect(inspection.options.first.detail, contains('2500 kbps'));
      // Every row is the manifest itself: the id is what tells
      // them apart when the download starts.
      expect(inspection.options.first.url, endsWith('/movie.mpd'));
      expect(inspection.options.first.quality, 'v720');
      expect(inspection.options.last.quality, 'a64');

      await server.close(force: true);
    });

    test('the chosen representation is the one downloaded', () async {
      final server = await serveManifests();
      final manager = DownloadManager(directory: dir);
      DownloadManager.install(manager);

      final inspection =
          await manager.inspect('http://127.0.0.1:${server.port}/movie.mpd');
      final picked = inspection.options.first;
      final entry = await manager.start(
        picked.url,
        quality: picked.quality,
        nameHint: picked.quality == null
            ? null
            : '${inspection.fileName.substring(0, inspection.fileName.length - 4)}'
                ' ${picked.label}.mp4',
      );
      await waitFor(entry, DownloadStatus.done);

      expect(entry.fileName, 'movie 720p.mp4');
      // The init part first, then the segment of that one
      // representation — the other quality's bytes never fetched.
      expect(File(entry.savePath).readAsStringSync(), 'INITVIDEO720');

      await server.close(force: true);
    });

    test('a DASH address without a pick takes the biggest picture', () async {
      final server = await serveManifests();
      final manager = DownloadManager(directory: dir);
      DownloadManager.install(manager);

      final entry = await manager.start(
        'http://127.0.0.1:${server.port}/movie.mpd',
      );
      await waitFor(entry, DownloadStatus.done);

      expect(entry.quality, isNull);
      expect(File(entry.savePath).readAsStringSync(), 'INITVIDEO720');

      await server.close(force: true);
    });
  });

  group('the list', () {
    test('a running download survives a restart as a paused one', () async {
      // Nothing is fetched here: the point is the list on disk.
      final manager = DownloadManager(directory: dir, runner: (entry) async {});
      DownloadManager.install(manager);
      await manager.start('https://cdn.example.com/a.mp4');
      expect(manager.entries, hasLength(1));
      final id = manager.entries.first.id;

      // A fresh manager reads the same folder: same list, and what
      // was going now waits for a resume.
      final restarted = DownloadManager(directory: dir);
      DownloadManager.install(restarted);
      expect(restarted.entries.single.id, id);
      expect(restarted.entries.single.status, DownloadStatus.paused);

      await restarted.remove(id);
      expect(restarted.entries, isEmpty);
      expect(
        File('${dir.path}${Platform.pathSeparator}downloads.json')
            .readAsStringSync(),
        '[]',
      );
    });

    test('the same address is not queued twice', () async {
      final manager = DownloadManager(directory: dir, runner: (entry) async {});
      DownloadManager.install(manager);
      final first = await manager.start('https://cdn.example.com/a.mp4');
      final second = await manager.start('https://cdn.example.com/a.mp4');
      expect(identical(first, second), isTrue);
      expect(manager.entries, hasLength(1));
    });
  });
}
