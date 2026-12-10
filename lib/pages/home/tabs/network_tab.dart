import 'package:flutter/material.dart';
import 'package:movie_player/download_manager.dart';
import 'package:movie_player/pages/player/player_page.dart';
import 'package:movie_player/pages/home/tabs/tab_body.dart';
import 'package:movie_player/link_parser.dart';
import 'package:movie_player/quality_picker.dart';

/// The "Network" tab: play a video url directly.
class NetworkTab extends StatefulWidget {
  const NetworkTab({super.key});

  @override
  State<NetworkTab> createState() => _NetworkTabState();
}

class _NetworkTabState extends State<NetworkTab> {
  final TextEditingController _urlController = TextEditingController(
      text:
          "https://vroba-store4-ikj.cdnz.quest/hls2/02/00107/afc36qbhk8yg_,l,n,.urlset/master.m3u8?t=CDv57UXPDWeLn5X4ewZZ-fLm8vP-Hsj6AEHjfWwA5YI&s=1795439800&e=43200&v=207120&i=0.3&sp=0");
  final TextEditingController _titleController = TextEditingController();
  bool _inputError = false;

  @override
  void dispose() {
    _urlController.dispose();
    _titleController.dispose();
    super.dispose();
  }

  Future<void> _download() async {
    final url = _urlController.text.trim();
    if (url.isEmpty) return;

    // A stream address asks which quality first; everything else
    // starts straight away.
    DownloadInspection inspection;
    try {
      inspection = await DownloadManager.instance.inspect(url);
    } catch (_) {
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

    final x = await DownloadManager.instance.start(
      target,
      quality: quality,
      nameHint: nameHint,
    );
    if (x.status == DownloadStatus.paused) {
      DownloadManager.instance.resume(x.id);
    }
  }

  void _submit() {
    final uri = parseVideoUri(_urlController.text);
    if (uri == null) {
      setState(() => _inputError = true);
      return;
    }

    setState(() => _inputError = false);
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PlayerPage(
          videoUri: uri,
          videoTitle: _titleController.text,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return TabBody(
      children: [
        const Text('Play Network Video'),
        const SizedBox(
          height: 5,
        ),
        TextField(
          controller: _titleController,
          keyboardType: TextInputType.name,
          textInputAction: TextInputAction.next,
          decoration: const InputDecoration(
            hintText: 'Video Title (Optional)',
            border: OutlineInputBorder(),
            focusedBorder: OutlineInputBorder(),
          ),
        ),
        const SizedBox(
          height: 6,
        ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              child: TextField(
                maxLines: 10,
                controller: _urlController,
                keyboardType: TextInputType.url,
                textInputAction: TextInputAction.go,
                onChanged: (_) {
                  if (_inputError) {
                    setState(() => _inputError = false);
                  }
                },
                onSubmitted: (_) => _submit(),
                decoration: InputDecoration(
                  hintText: 'Url',
                  errorText: _inputError ? 'Enter a valid video url' : null,
                  border: const OutlineInputBorder(),
                  focusedBorder: const OutlineInputBorder(),
                ),
              ),
            ),
            IconButton(
              onPressed: _submit,
              icon: const Icon(Icons.play_arrow_rounded),
              tooltip: 'Play',
            ),
            IconButton(
              onPressed: _download,
              icon: const Icon(Icons.download_rounded),
              tooltip: 'Download',
            ),
          ],
        ),
      ],
    );
  }
}
