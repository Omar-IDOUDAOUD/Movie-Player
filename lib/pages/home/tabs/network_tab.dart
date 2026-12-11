import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:movie_player/pages/player/player_page.dart';
import 'package:movie_player/pages/home/tabs/tab_body.dart';
import 'package:movie_player/link_parser.dart';
import 'package:movie_player/state/app_providers.dart';

/// The "Network" tab: play a video url directly.
///
/// The two fields are backed by [networkUrlProvider] and
/// [networkTitleProvider]: this tab is built again on every visit,
/// so without them a typed address would be gone as soon as the user
/// looked at another tab.
class NetworkTab extends ConsumerStatefulWidget {
  const NetworkTab({super.key});

  @override
  ConsumerState<NetworkTab> createState() => _NetworkTabState();
}

class _NetworkTabState extends ConsumerState<NetworkTab> {
  late final TextEditingController _urlController;
  late final TextEditingController _titleController;
  bool _inputError = false;

  @override
  void initState() {
    super.initState();
    _urlController = TextEditingController(text: ref.read(networkUrlProvider));
    _titleController =
        TextEditingController(text: ref.read(networkTitleProvider));
  }

  @override
  void dispose() {
    _urlController.dispose();
    _titleController.dispose();
    super.dispose();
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
          onChanged: (value) =>
              ref.read(networkTitleProvider.notifier).state = value,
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
                onChanged: (value) {
                  ref.read(networkUrlProvider.notifier).state = value;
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
            // IconButton(
            //   onPressed: _download,
            //   icon: const Icon(Icons.download_rounded),
            //   tooltip: 'Download',
            // ),
          ],
        ),
      ],
    );
  }
}
