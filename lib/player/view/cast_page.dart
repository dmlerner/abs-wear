// booksync (todo te5y): pick where the book plays: this watch or a Cast
// device of the desktop's booksync-cast service (cast_session.dart).
import 'dart:async';

import 'package:abs_wear/app/toast.dart';
import 'package:abs_wear/app/view/crown_scrollbar.dart';
import 'package:abs_wear/app/view/round_title.dart';
import 'package:abs_wear/l10n/l10n.dart';
import 'package:abs_wear/player/darts/audio_player.dart';
import 'package:abs_wear/player/darts/cast_client.dart';
import 'package:abs_wear/player/darts/cast_session.dart';
import 'package:abs_wear/player/volume.dart';
import 'package:flutter/material.dart';

/// Opens [CastPage] for [controller]'s book.
Future<void> openCast(BuildContext context, AudioPlayerController controller) =>
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => CastPage(controller: controller)),
    );

/// A crown-scrollable list: while casting, the device's volume and "This
/// watch" (stop casting) first; then the Cast devices. A tap on a device
/// casts there and goes back to the player.
class CastPage extends StatefulWidget {
  const CastPage({required this.controller, super.key});

  final AudioPlayerController controller;

  static const double rowHeight = 52;

  /// How long an empty device list waits before asking again (discovery
  /// may still be finding devices).
  @visibleForTesting
  static Duration emptyRetry = const Duration(seconds: 2);

  static IconData iconFor(String kind) => switch (kind) {
    'audio' => Icons.speaker_rounded,
    'group' => Icons.speaker_group_rounded,
    _ => Icons.tv_rounded,
  };

  @override
  State<CastPage> createState() => _CastPageState();
}

class _CastPageState extends State<CastPage> {
  final ScrollController _scroll = ScrollController();
  final CastSession _session = CastSession.instance;
  List<CastDevice>? _devices;
  bool _failed = false;
  String? _startingId;
  Timer? _retry;
  int _emptyRetries = 0;

  @override
  void initState() {
    super.initState();
    _session.addListener(_changed);
    unawaited(_load());
  }

  @override
  void dispose() {
    _retry?.cancel();
    _session.removeListener(_changed);
    _scroll.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _load() async {
    _retry?.cancel();
    setState(() {
      _devices = null;
      _failed = false;
    });
    try {
      final devices = await _session.devices(widget.controller);
      if (!mounted) return;
      setState(() => _devices = devices);
      if (devices.isEmpty && _emptyRetries++ < 3) {
        _retry = Timer(CastPage.emptyRetry, () => unawaited(_load()));
      }
    } on CastException {
      if (mounted) setState(() => _failed = true);
    }
  }

  Future<void> _start(CastDevice device) async {
    if (_session.isCastingFor(widget.controller) &&
        _session.status.device == device.id) {
      Navigator.of(context).pop();
      return;
    }
    final l10n = context.l10n;
    setState(() => _startingId = device.id);
    try {
      await _session.start(widget.controller, device);
      if (mounted) Navigator.of(context).pop();
    } on CastException catch (e) {
      unawaited(showToast(e.unreachable ? l10n.castUnreachable : e.message));
    } finally {
      if (mounted) setState(() => _startingId = null);
    }
  }

  Future<void> _stop() async {
    await _session.stop();
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final active = _session.active;
    final devices = _devices;
    final rows = <Widget>[
      SizedBox(
        height: CastPage.rowHeight,
        child: Center(child: RoundTitle(l10n.cast)),
      ),
      if (active) _volumeRow(theme),
      if (active)
        _row(
          key: const Key('cast-this-watch'),
          icon: Icons.watch_rounded,
          title: l10n.castThisWatch,
          onTap: () => unawaited(_stop()),
        ),
      if (_failed)
        _message(theme, l10n.castUnreachable)
      else if (devices == null)
        SizedBox(
          height: CastPage.rowHeight,
          child: Center(
            child: SizedBox.square(
              dimension: 24,
              child: CircularProgressIndicator(
                strokeWidth: 2.5,
                semanticsLabel: l10n.loading,
              ),
            ),
          ),
        )
      else if (devices.isEmpty)
        _message(theme, l10n.castNoDevices)
      else
        for (final d in devices)
          _row(
            key: Key('cast-device-${d.id}'),
            icon: CastPage.iconFor(d.kind),
            title: d.name,
            subtitle: d.model,
            current: active && _session.status.device == d.id,
            busy: _startingId == d.id,
            onTap: _startingId == null ? () => unawaited(_start(d)) : null,
          ),
      if (_failed || (devices != null && devices.isEmpty))
        Center(
          child: TextButton.icon(
            key: const Key('cast-retry'),
            style: TextButton.styleFrom(minimumSize: const Size(96, 52)),
            onPressed: () {
              _emptyRetries = 0;
              unawaited(_load());
            },
            icon: const Icon(Icons.refresh_rounded),
            label: Text(l10n.castRetry, style: theme.textTheme.labelLarge),
          ),
        ),
    ];
    return CrownScrollbar(
      controller: _scroll,
      child: Scaffold(
        body: ListView(
          controller: _scroll,
          padding: const EdgeInsets.symmetric(vertical: 40),
          children: rows,
        ),
      ),
    );
  }

  Widget _message(ThemeData theme, String text) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
    child: Text(
      text,
      key: const Key('cast-message'),
      textAlign: TextAlign.center,
      style: theme.textTheme.bodySmall,
    ),
  );

  /// The cast device's volume: -/+ one step (5 %) per tap.
  Widget _volumeRow(ThemeData theme) {
    final l10n = context.l10n;
    final level = _session.status.volume;
    final percent = level == null ? null : (level * 100).round();
    Widget button(int steps) => IconButton(
      key: Key(steps < 0 ? 'cast-volume-down' : 'cast-volume-up'),
      iconSize: 28,
      constraints: const BoxConstraints.tightFor(width: 56, height: 52),
      tooltip: steps < 0 ? l10n.volumeDown : l10n.volumeUp,
      icon: Icon(steps < 0 ? Icons.remove_rounded : Icons.add_rounded),
      onPressed: () => unawaited(_session.stepVolume(steps)),
    );
    return SizedBox(
      height: CastPage.rowHeight,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          button(-1),
          SizedBox(
            width: 52,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(volumeIcon(level ?? 0.5), size: 18),
                Text(
                  percent == null ? '–' : '$percent%',
                  style: theme.textTheme.labelSmall,
                  semanticsLabel: percent == null
                      ? null
                      : l10n.volumeLevel(percent),
                ),
              ],
            ),
          ),
          button(1),
        ],
      ),
    );
  }

  Widget _row({
    required Key key,
    required IconData icon,
    required String title,
    String subtitle = '',
    bool current = false,
    bool busy = false,
    VoidCallback? onTap,
  }) {
    final theme = Theme.of(context);
    return Container(
      height: CastPage.rowHeight,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
      child: Material(
        color: current ? Colors.white12 : Colors.transparent,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          key: key,
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                if (busy)
                  const SizedBox.square(
                    dimension: 22,
                    child: CircularProgressIndicator(strokeWidth: 2.5),
                  )
                else
                  Icon(icon, size: 22),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelMedium!.copyWith(
                          fontWeight: current ? FontWeight.bold : null,
                        ),
                      ),
                      if (subtitle.isNotEmpty)
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall!.copyWith(
                            fontSize: 10,
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
