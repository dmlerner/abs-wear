import 'dart:async';

import 'package:abs_wear/app/toast.dart';
import 'package:abs_wear/app/view/overscroll_to_previous_page.dart';
import 'package:abs_wear/l10n/l10n.dart';
import 'package:abs_wear/player/darts/cast_session.dart';
import 'package:abs_wear/player/darts/player_prefs.dart';
import 'package:abs_wear/player/player.dart';
import 'package:abs_wear/player/view/crown_volume.dart';
import 'package:abs_wear/player/view/play_toggle.dart';
import 'package:flutter/material.dart';

class PlayerPage extends StatefulWidget {
  const PlayerPage({
    required this.libraryItemId,
    required this.serverUrl,
    required this.token,
    required this.user,
    this.episodeId,
    this.autoplay = false,
    super.key,
  });
  final String libraryItemId;

  /// The episode to play when [libraryItemId] is a podcast.
  final String? episodeId;
  final String serverUrl;
  final String token;

  /// Logged-in user, to keep offline progress per account.
  final String user;

  /// booksync (todo 41zn): start playing once the book is loaded (the app
  /// was opened with "Play on open" on). Nothing changes when the book
  /// already plays, here or on a cast device.
  final bool autoplay;

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> {
  final PageController _pageController = PageController();
  late final AudioPlayerController _playerController;

  @override
  void initState() {
    super.initState();
    unawaited(PlayerPrefs.instance.load()); // booksync: skip size
    // Attaches to the book when it is the one already playing.
    final opened = NowPlaying.instance.open(
      libraryItemId: widget.libraryItemId,
      serverUrl: widget.serverUrl,
      token: widget.token,
      user: widget.user,
      episodeId: widget.episodeId,
    );
    _playerController = opened.controller..onPlaybackError = _onPlaybackError;
    // booksync (te5y): short messages about the cast.
    CastSession.instance.onNotice = _onCastNotice;
    unawaited(_init(opened.ready, created: opened.created));
  }

  void _onPlaybackError() {
    if (mounted) unawaited(showToast(context.l10n.playbackError));
  }

  // booksync (te5y)
  void _onCastNotice(CastNotice notice, String? detail) {
    if (!mounted) return;
    final l10n = context.l10n;
    final text = switch (notice) {
      CastNotice.unreachable => l10n.castUnreachable,
      CastNotice.failed => detail ?? l10n.castUnreachable,
      CastNotice.ended =>
        detail == null ? l10n.castEnded : '${l10n.castEnded}: $detail',
    };
    unawaited(showToast(text));
  }

  Future<void> _init(Future<bool> ready, {required bool created}) async {
    final ok = await ready;
    if (!mounted) return;
    final l10n = context.l10n;
    if (!ok) {
      unawaited(showToast(l10n.couldNotStartPlayback));
      // Remove this page even if a dialog is open on top of it.
      final route = ModalRoute.of(context);
      if (route != null) Navigator.of(context).removeRoute(route);
      return;
    }
    if (created && _playerController.isOffline) {
      unawaited(showToast(l10n.playingOffline));
    }
    // booksync (te5y): picks up a cast of this book that runs already.
    final attach = CastSession.instance.attach(_playerController);
    if (!widget.autoplay) return unawaited(attach);
    final c = _playerController;
    // booksync (todo 2tb1): the button spins from here until the audio
    // plays, so a tap meanwhile (it looked paused) can't cancel the play.
    final spin = !c.starting.value && c.toggleWouldPlay;
    if (spin) c.starting.value = true;
    try {
      // booksync (41zn): a running cast stays the player (the check is
      // bounded: without an answer in 1.5 s the watch plays).
      await attach.timeout(
        const Duration(milliseconds: 1500),
        onTimeout: () {},
      );
    } finally {
      // togglePlayChecked sets it again before it yields: no frame between.
      if (spin) c.starting.value = false;
    }
    if (!mounted || !spin) return;
    if (c.casting || c.playingLocally || !c.toggleWouldPlay) return;
    await togglePlayChecked(context, c);
  }

  @override
  void dispose() {
    // Playback and downloads go on; only this page's toasts stop.
    if (_playerController.onPlaybackError == _onPlaybackError) {
      _playerController.onPlaybackError = null;
    }
    if (CastSession.instance.onNotice == _onCastNotice) {
      CastSession.instance.onNotice = null;
    }
    _pageController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return CrownVolume(
      controller: _pageController,
      // booksync (te5y): casting, the crown sets the cast device's volume.
      remote: CastSession.instance.volumeFor(_playerController),
      child: Scaffold(
        body: PageView(
          scrollDirection: Axis.vertical,
          controller: _pageController,
          children: [
            PlayerViewPage(playerController: _playerController),
            OverscrollToPreviousPage(
              controller: _pageController,
              child: AmbientPlayerGate(
                playerController: _playerController,
                child: ControlViewPage(playerController: _playerController),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
