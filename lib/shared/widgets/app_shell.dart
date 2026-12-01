import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/database/database_provider.dart';
import '../../features/library/providers/library_providers.dart';
import '../../features/player/providers/player_providers.dart';
import 'deck_nav_bar.dart';
import 'mini_player.dart';

/// Bottom-nav shell: Library, Playlists, Stats, Settings, with the mini
/// player docked above the navigation bar on every tab.
class AppShell extends ConsumerStatefulWidget {
  const AppShell({super.key, required this.navigationShell});

  final StatefulNavigationShell navigationShell;

  @override
  ConsumerState<AppShell> createState() => _AppShellState();
}

class _AppShellState extends ConsumerState<AppShell> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // Playback-notification permission (Android 13+), best effort. If it
      // was permanently denied this returns without prompting; Settings →
      // Playback surfaces that state and links to the system page.
      unawaited(ref.read(permissionServiceProvider).requestNotifications());

      if (ref.read(importAppliedProvider)) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Backup imported successfully'),
            duration: Duration(seconds: 4),
          ),
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    // Transient playback messages (missing files etc.) as snackbars.
    ref.listen(playerMessageProvider, (_, message) {
      if (message != null) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text(message)));
        ref.read(playerMessageProvider.notifier).state = null;
      }
    });

    return Scaffold(
      body: widget.navigationShell,
      bottomNavigationBar: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.navigationShell.currentIndex != 0 &&
              ref.watch(scanControllerProvider).running)
            ListTile(
              dense: true,
              title: Text(
                'Scanning ${ref.watch(scanControllerProvider).processed}/${ref.watch(scanControllerProvider).total}',
              ),
              trailing: TextButton(
                onPressed: ref.read(scanControllerProvider.notifier).cancel,
                child: const Text('Cancel'),
              ),
            ),
          ShellBar(
            selectedIndex: widget.navigationShell.currentIndex,
            onSelected: (index) => widget.navigationShell.goBranch(
              index,
              initialLocation: index == widget.navigationShell.currentIndex,
            ),
          ),
        ],
      ),
    );
  }
}

/// Too short to spend the height a phone held upright has to spare — a phone
/// on its side, or half of a split screen.
bool isShortScreen(BuildContext context) =>
    MediaQuery.sizeOf(context).height < 500;

/// The mini player above the navigation, or beside it on a short, wide screen,
/// where the two stacked would cover most of the content.
class ShellBar extends ConsumerWidget {
  const ShellBar({
    super.key,
    required this.selectedIndex,
    required this.onSelected,
  });

  final int selectedIndex;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final hasTrack = ref.watch(
      playerControllerProvider.select((s) => s.current != null),
    );
    final nav = DeckNavBar(
      selectedIndex: selectedIndex,
      onSelected: onSelected,
      destinations: const [
        DeckDestination(
          icon: Icons.library_music_outlined,
          selectedIcon: Icons.library_music,
          label: 'Library',
        ),
        DeckDestination(
          icon: Icons.queue_music_outlined,
          selectedIcon: Icons.queue_music,
          label: 'Lists',
        ),
        DeckDestination(
          icon: Icons.insights_outlined,
          selectedIcon: Icons.insights,
          label: 'Stats',
        ),
        DeckDestination(
          icon: Icons.tune_outlined,
          selectedIcon: Icons.tune,
          label: 'Setup',
        ),
      ],
    );

    final wide = MediaQuery.sizeOf(context).width >= 600;
    if (hasTrack && wide && isShortScreen(context)) {
      return Material(
        color: Theme.of(context).colorScheme.surface,
        child: SafeArea(
          top: false,
          child: Row(
            children: [
              const Expanded(child: MiniPlayer()),
              Expanded(child: nav),
            ],
          ),
        ),
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [const MiniPlayer(), nav],
    );
  }
}
