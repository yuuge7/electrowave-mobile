import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/database/database.dart';
import '../../core/database/database_provider.dart';
import '../../features/library/views/tag_editor_sheet.dart';
import '../../features/player/providers/player_providers.dart';
import '../../features/playlists/providers/playlist_providers.dart';
import 'app_sheet.dart';
import 'art_thumb.dart';

/// [showStats] is false on the track's own stats page, where the entry
/// would only reopen the page underneath.
Future<void> showTrackContextMenu(
  BuildContext context,
  Track track, {
  bool showStats = true,
}) {
  return showAppSheet<void>(
    context,
    builder: (sheetContext) =>
        _TrackMenuSheet(track: track, showStats: showStats),
  );
}

class _TrackMenuSheet extends ConsumerWidget {
  const _TrackMenuSheet({required this.track, required this.showStats});

  final Track track;
  final bool showStats;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final controller = ref.read(playerControllerProvider.notifier);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ListTile(
          leading: ArtThumb(
            artPath: track.albumArtPath,
            seed: track.album.isNotEmpty ? track.album : track.title,
          ),
          title:
              Text(track.title, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle:
              Text(track.artist, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
        const Divider(height: 1),
        ListTile(
          leading: Icon(
            track.isFavorite ? Icons.favorite : Icons.favorite_border,
            color:
                track.isFavorite ? Theme.of(context).colorScheme.primary : null,
          ),
          title: Text(
              track.isFavorite ? 'Remove from favorites' : 'Add to favorites'),
          onTap: () async {
            Navigator.pop(context);
            await ref
                .read(databaseProvider)
                .setFavorite(track.id, !track.isFavorite);
          },
        ),
        ListTile(
          leading: const Icon(Icons.playlist_play),
          title: const Text('Play next'),
          onTap: () {
            controller.playNextInQueue(track);
            Navigator.pop(context);
            _toast(context, 'Playing next: ${track.title}');
          },
        ),
        ListTile(
          leading: const Icon(Icons.queue_music),
          title: const Text('Add to queue'),
          onTap: () {
            controller.addToQueue(track);
            Navigator.pop(context);
            _toast(context, 'Added to queue: ${track.title}');
          },
        ),
        ListTile(
          leading: const Icon(Icons.playlist_add),
          title: const Text('Add to playlist'),
          onTap: () async {
            Navigator.pop(context);
            await _showAddToPlaylist(context, ref, track);
          },
        ),
        ListTile(
          leading: const Icon(Icons.edit_outlined),
          title: const Text('Edit tags'),
          onTap: () async {
            Navigator.pop(context);
            await showTagEditor(context, track);
          },
        ),
        ListTile(
          leading: const Icon(Icons.album_outlined),
          title: const Text('Go to album'),
          onTap: () {
            Navigator.pop(context);
            final album = albumKey(track.album, track.albumArtist);
            context.push('/album/${Uri.encodeComponent(album)}');
          },
        ),
        ListTile(
          leading: const Icon(Icons.person_outline),
          title: const Text('Go to artist'),
          onTap: () {
            Navigator.pop(context);
            context.push('/artist/${Uri.encodeComponent(track.artist)}');
          },
        ),
        if (showStats)
          ListTile(
            leading: const Icon(Icons.insights_outlined),
            title: const Text('Track stats'),
            onTap: () {
              Navigator.pop(context);
              context.push('/track/${track.id}/stats');
            },
          ),
        ListTile(
          leading: const Icon(Icons.delete_outline),
          title: const Text('Remove from library'),
          onTap: () async {
            Navigator.pop(context);
            await ref.read(databaseProvider).softDeleteTrack(track.id);
            unawaited(controller.removeTrackFromQueues(track.id));
            if (context.mounted) {
              _toast(context, 'Removed from library: ${track.title}');
            }
          },
        ),
        const SizedBox(height: 8),
      ],
    );
  }
}

void _toast(BuildContext context, String message) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  messenger
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
}

Future<void> _showAddToPlaylist(
  BuildContext context,
  WidgetRef ref,
  Track track,
) async {
  await showAppSheet<void>(
    context,
    builder: (sheetContext) {
      return Consumer(
        builder: (context, ref, _) {
          final playlists = ref.watch(playlistsProvider).value ?? [];
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.add),
                title: const Text('New playlist'),
                onTap: () async {
                  final navigator = Navigator.of(sheetContext);
                  final name = await promptForText(
                    context,
                    title: 'New playlist',
                    hint: 'Playlist name',
                  );
                  if (name == null || name.trim().isEmpty) return;
                  final db = ref.read(databaseProvider);
                  final id = await db.createPlaylist(name.trim());
                  await db.addTrackToPlaylist(id, track.id);
                  navigator.pop();
                },
              ),
              for (final entry in playlists)
                ListTile(
                  leading: const Icon(Icons.queue_music),
                  title: Text(entry.playlist.name,
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Text(
                    '${entry.trackCount} '
                    '${entry.trackCount == 1 ? 'track' : 'tracks'}',
                  ),
                  onTap: () async {
                    final navigator = Navigator.of(sheetContext);
                    await ref
                        .read(databaseProvider)
                        .addTrackToPlaylist(entry.playlist.id, track.id);
                    navigator.pop();
                  },
                ),
              const SizedBox(height: 8),
            ],
          );
        },
      );
    },
  );
}

/// Small shared text-input dialog (new playlist, rename, custom minutes...).
///
/// [validate] returns what is wrong with the input, or null when it is fine.
/// The dialog stays open and shows it, so nothing typed is lost.
Future<String?> promptForText(
  BuildContext context, {
  required String title,
  String hint = '',
  String initial = '',
  TextInputType keyboardType = TextInputType.text,
  String? Function(String value)? validate,
}) {
  return showDialog<String>(
    context: context,
    builder: (_) => _TextPrompt(
      title: title,
      hint: hint,
      initial: initial,
      keyboardType: keyboardType,
      validate: validate,
    ),
  );
}

class _TextPrompt extends StatefulWidget {
  const _TextPrompt({
    required this.title,
    required this.hint,
    required this.initial,
    required this.keyboardType,
    required this.validate,
  });

  final String title;
  final String hint;
  final String initial;
  final TextInputType keyboardType;
  final String? Function(String value)? validate;

  @override
  State<_TextPrompt> createState() => _TextPromptState();
}

class _TextPromptState extends State<_TextPrompt> {
  late final _controller = TextEditingController(text: widget.initial);
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final error = widget.validate?.call(_controller.text);
    if (error == null) {
      Navigator.pop(context, _controller.text);
    } else {
      setState(() => _error = error);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        controller: _controller,
        autofocus: true,
        keyboardType: widget.keyboardType,
        decoration: InputDecoration(
          hintText: widget.hint,
          errorText: _error,
          errorMaxLines: 3,
        ),
        onChanged: (_) {
          if (_error != null) setState(() => _error = null);
        },
        // Keeps the keyboard up, where the default would close it even when
        // the input is refused.
        onEditingComplete: _submit,
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _submit, child: const Text('OK')),
      ],
    );
  }
}
