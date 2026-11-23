import 'package:flutter/material.dart';
import 'package:movie_player/download_manager.dart';

/// The sheet of qualities [inspection] found, one row each, or null
/// when the user backed out of it.
///
/// A plain file never gets here — its inspection has no options —
/// so the caller only shows this when there really is a choice
/// between, say, a HLS master playlist's variants or the
/// representations of a DASH manifest.
Future<DownloadOption?> pickDownloadQuality(
  BuildContext context,
  DownloadInspection inspection,
) {
  return showModalBottomSheet<DownloadOption>(
    context: context,
    isScrollControlled: true,
    constraints:
        BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .7),
    builder: (sheetContext) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                'Choose quality',
                style: Theme.of(sheetContext).textTheme.titleMedium,
              ),
            ),
          ),
          Flexible(
            child: ListView.builder(
              shrinkWrap: true,
              padding: const EdgeInsets.symmetric(vertical: 8),
              itemCount: inspection.options.length,
              itemBuilder: (context, index) {
                final option = inspection.options[index];
                return ListTile(
                  leading: const Icon(Icons.high_quality_rounded),
                  title: Text(option.label),
                  subtitle: option.detail == null || option.detail!.isEmpty
                      ? null
                      : Text(
                          option.detail!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                  onTap: () => Navigator.pop(sheetContext, option),
                );
              },
            ),
          ),
        ],
      ),
    ),
  );
}

/// The file name a picked quality gets: `movie.mp4` →
/// `movie 1080p.mp4`, so two downloads of one video do not fight
/// over a name.
String qualityFileName(String fileName, DownloadOption option) {
  final dot = fileName.lastIndexOf('.');
  if (dot <= 0) return '$fileName ${option.label}';
  return '${fileName.substring(0, dot)} ${option.label}'
      '${fileName.substring(dot)}';
}
