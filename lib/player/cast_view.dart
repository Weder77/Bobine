import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../cast/cast_device.dart';
import '../cast/cast_media.dart';
import '../cast/cast_service.dart';
import '../cast/cast_session.dart';
import '../cast/cast_subtitles.dart';
import '../cast/subtitle_file.dart';
import '../cast/subtitle_text.dart';
import '../core/theme.dart';
import '../ui/widgets/common.dart';
import '../ui/widgets/net_image.dart';
import 'player_chrome.dart';

/// What the TV is doing, in a few words.
String castStateLabel(CastService c) {
  if (c.connecting) return 'Connexion à la télé…';
  final error = c.error;
  if (error != null) return error;
  if (c.waitingForSubtitles) return 'Préparation des sous-titres…${_percent(c.subtitles)}';
  return switch (c.status.state) {
    RemoteState.loading => 'Ouverture du flux sur la télé…',
    RemoteState.buffering => 'Mise en mémoire sur la télé…',
    RemoteState.playing => 'Lecture sur la télé',
    RemoteState.paused => 'En pause sur la télé',
    RemoteState.ended => 'Terminé',
    RemoteState.idle => 'Lecture arrêtée sur la télé',
    RemoteState.error => 'Erreur de lecture',
  };
}

/// Which subtitles the TV shows, or why it shows none; null when there is
/// nothing to say.
String? castSubtitleLabel(CastService c) {
  final subs = c.subtitles;
  if (subs == null || c.waitingForSubtitles) return null;
  final notice = subs.notice;
  if (notice != null) return notice;
  final track = subs.chosen;
  if (track == null) return null;
  final name = 'Sous-titres : ${subs.name(track)}';
  if (subs.readyId == null) return '$name, en préparation…${_percent(subs)}';
  // Those of the next minutes show, those of the rest of the film do not yet.
  return subs.progress == null ? name : '$name (la suite arrive…${_percent(subs)})';
}

/// Why the "Subtitles" key has nothing to offer while casting.
String castNoSubtitles(CastService c) {
  if (c.device?.protocol != CastProtocol.chromecast) return 'Bobine n’envoie pas les sous-titres à une télé DLNA';
  return c.viaRelay
      ? 'Pas de sous-titres pour ce flux sur Chromecast'
      : 'Pas de sous-titres en direct : la vidéo doit passer par cet ordinateur';
}

/// How to keep the subtitles and the language chosen here on a DLNA TV, which
/// is only given the film: some (Philips) show no subtitles at all for a video
/// sent by a computer. Null when there is nothing to say.
String? castMirrorHint(CastService c, {bool? windows}) {
  final item = c.item.value;
  if (c.device?.protocol != CastProtocol.dlna || item == null || item.isLive) return null;
  final how = (windows ?? Platform.isWindows)
      ? 'appuie sur Windows + K et choisis la télé'
      : 'recopie l’écran de cet ordinateur sur la télé';
  return 'Les sous-titres et la langue choisis ici ne suivent pas sur une télé DLNA. '
      'Pour les garder : arrête la diffusion, $how, puis regarde ici en plein écran.';
}

String _percent(CastSubtitles? s) => s?.progress == null ? '' : ' ${(s!.progress! * 100).floor()} %';

IconData castDeviceIcon(CastDevice d) => d.protocol == CastProtocol.chromecast ? Icons.cast_rounded : Icons.tv_rounded;

// ------------------------------------------------------------------ panel

/// "Caster": devices of the network, the one in use, and how to stop.
class CastPanel extends StatefulWidget {
  const CastPanel({super.key, required this.cast, required this.onPick, required this.onStop, required this.onClose});
  final CastService cast;
  final ValueChanged<CastDevice> onPick;

  /// Stops casting and plays here again.
  final VoidCallback onStop;
  final VoidCallback onClose;

  @override
  State<CastPanel> createState() => _CastPanelState();
}

class _CastPanelState extends State<CastPanel> {
  @override
  void initState() {
    super.initState();
    // Deferred: the search notifies listeners, not allowed while building.
    scheduleMicrotask(widget.cast.scanIfStale);
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.cast;
    return ListenableBuilder(
      listenable: Listenable.merge([c, c.devices, c.scanning]),
      builder: (context, _) {
        final current = c.device;
        final others = c.devices.value.where((d) => d != current).toList();
        final scanning = c.scanning.value;
        return PlayerSidePanel(
          right: true,
          width: 420,
          kicker: 'Sur la télé ou un autre écran',
          title: 'Caster',
          onClose: widget.onClose,
          footer: Padding(
            padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
            child: Text(
              'La télé doit être allumée et sur le même réseau que cet ordinateur. Fonctionne avec '
              'Chromecast, Google TV, Android TV et les télés DLNA (Samsung, LG, Sony, Philips…). '
              'Si Windows demande d’autoriser Bobine sur le réseau, accepte : c’est par là que la télé reçoit la vidéo.',
              style: const TextStyle(fontSize: 12.5, height: 1.45, color: DarkColors.faint),
            ),
          ),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(24, 4, 24, 16),
            children: [
              if (current != null) ...[
                _title('En cours'),
                _DeviceRow(device: current, selected: true, detail: castStateLabel(c), onTap: widget.onClose),
                const SizedBox(height: 10),
                Align(
                  alignment: Alignment.centerLeft,
                  child: OutlinedButton.icon(
                    onPressed: widget.onStop,
                    icon: const Icon(Icons.cancel_presentation_rounded, size: 18),
                    label: const Text('Arrêter et regarder ici'),
                  ),
                ),
                const SizedBox(height: 26),
              ],
              Row(
                children: [
                  Expanded(child: _title(current == null ? 'Appareils' : 'Autres appareils')),
                  if (scanning)
                    const Padding(
                      padding: EdgeInsets.only(right: 12, bottom: 8),
                      child: SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2, color: DarkColors.accent),
                      ),
                    )
                  else
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: TextButton.icon(
                        onPressed: () => c.scan(),
                        style: TextButton.styleFrom(
                          foregroundColor: DarkColors.textSoft,
                          minimumSize: const Size(0, 30),
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                        ),
                        icon: const Icon(Icons.refresh_rounded, size: 16),
                        label: const Text('Actualiser', style: TextStyle(fontSize: 13)),
                      ),
                    ),
                ],
              ),
              for (final d in others)
                _DeviceRow(device: d, selected: false, detail: d.kindLabel, onTap: () => widget.onPick(d)),
              if (others.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                  child: Text(
                    scanning ? 'Recherche sur le réseau…' : 'Aucun appareil trouvé.',
                    style: const TextStyle(fontSize: 14, color: DarkColors.muted),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  static Widget _title(String t) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Text(t.toUpperCase(), style: darkLabel(color: DarkColors.faint, size: 12)),
  );
}

class _DeviceRow extends StatelessWidget {
  const _DeviceRow({required this.device, required this.selected, required this.detail, required this.onTap});
  final CastDevice device;
  final bool selected;
  final String detail;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => HoverBuilder(
    onActivate: onTap,
    focusRingRadius: 8,
    builder: (context, hover) => GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 11),
        decoration: BoxDecoration(
          color: hover ? const Color(0x0FFFFFFF) : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          children: [
            Icon(
              selected ? Icons.cast_connected_rounded : castDeviceIcon(device),
              size: 22,
              color: selected ? DarkColors.accent : DarkColors.textSoft,
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    device.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      height: 1.2,
                      color: selected ? DarkColors.text : DarkColors.textSoft,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    detail,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: darkMono(12, height: 1.3, color: selected ? DarkColors.accent : DarkColors.faint),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

// -------------------------------------------------------------- subtitles

/// "Sous-titres" while a Chromecast plays a film: its tracks and their size.
class CastSubtitlesPanel extends StatelessWidget {
  const CastSubtitlesPanel({
    super.key,
    required this.cast,
    required this.scale,
    required this.onScale,
    required this.onClose,
  });
  final CastService cast;
  final double scale;
  final ValueChanged<double> onScale;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: cast,
    builder: (context, _) {
      final subs = cast.subtitles;
      final tracks = subs?.tracks ?? const <SubtitleTrackInfo>[];
      final note = subs?.notice ?? (tracks.isEmpty ? _empty(subs) : null);
      return PlayerSidePanel(
        right: true,
        width: 420,
        kicker: 'Sur la télé',
        title: 'Sous-titres',
        onClose: onClose,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(24, 4, 24, 28),
          children: [
            if (tracks.isNotEmpty)
              panelSection('Langue', [
                PanelChoice(
                  label: 'Désactivés',
                  selected: subs!.chosen == null,
                  onTap: () => cast.selectSubtitle(null),
                ),
                for (final t in tracks)
                  PanelChoice(
                    label: subs.name(t.index),
                    detail: switch (t.kind) {
                      SubtitleKind.image => 'Images',
                      SubtitleKind.other => 'Format non géré',
                      SubtitleKind.text => t.index == subs.chosen ? _percent(subs).trim() : null,
                    },
                    selected: t.index == subs.chosen,
                    onTap: t.kind == SubtitleKind.text ? () => cast.selectSubtitle(t.index) : null,
                  ),
              ]),
            if (note != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                child: Text(note, style: const TextStyle(fontSize: 14, height: 1.45, color: DarkColors.textSoft)),
              ),
            if (tracks.isEmpty && subs?.problem == SubtitleException.network) ...[
              const Padding(
                padding: EdgeInsets.fromLTRB(10, 0, 10, 14),
                child: Text(
                  'Réessayer relance le film là où il en est.',
                  style: TextStyle(fontSize: 12.5, height: 1.45, color: DarkColors.faint),
                ),
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.only(left: 10),
                  child: OutlinedButton(
                    onPressed: cast.loading ? null : cast.reopenSubtitles,
                    child: const Text('Réessayer'),
                  ),
                ),
              ),
            ],
            if (tracks.any((t) => t.kind == SubtitleKind.image))
              const Padding(
                padding: EdgeInsets.fromLTRB(10, 8, 10, 0),
                child: Text(
                  'Les sous-titres en images ne s’affichent pas sur Chromecast.',
                  style: TextStyle(fontSize: 12.5, height: 1.45, color: DarkColors.faint),
                ),
              ),
            if (tracks.any((t) => t.kind == SubtitleKind.text)) ...[
              const SizedBox(height: 26),
              panelSection('Taille des sous-titres', [
                const SizedBox(height: 4),
                Align(
                  alignment: Alignment.centerLeft,
                  child: PanelSegments<double>(
                    value: TracksSidePanel.scales
                        .map((s) => s.$1)
                        .reduce((a, b) => (a - scale).abs() < (b - scale).abs() ? a : b),
                    options: TracksSidePanel.scales,
                    onChanged: onScale,
                  ),
                ),
              ]),
            ],
          ],
        ),
      );
    },
  );

  static String _empty(CastSubtitles? subs) =>
      subs?.problem ?? 'Ce film n’a pas de sous-titres que Bobine peut envoyer à la télé.';
}

// ------------------------------------------------------------ full screen

/// Takes the place of the video while the TV plays it.
class CastRemoteView extends StatelessWidget {
  const CastRemoteView({
    super.key,
    required this.cast,
    required this.image,
    required this.onRetry,
    required this.onStop,
  });
  final CastService cast;
  final String? image;

  /// Tries again, optionally switching through this computer / direct.
  final void Function({bool? viaRelay}) onRetry;
  final VoidCallback onStop;

  /// Switches the way the stream reaches the TV. Direct mode gives the TV
  /// the provider's address: when the account's identifiers are in it, the
  /// user is told what that means and decides.
  Future<void> _switchMode(BuildContext context) async {
    final toDirect = cast.viaRelay;
    final item = cast.item.value;
    if (toDirect && item != null && CastService.directRevealsCredentials(item)) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Diffuser en direct ?'),
          content: SizedBox(
            width: 480,
            child: Text(
              'En direct, la télé va chercher le flux elle-même : elle reçoit l’adresse de ton fournisseur, '
              'identifiant et mot de passe compris. Ils circulent en clair sur ton réseau, et la télé les donne '
              'à tout appareil du réseau qui lui demande ce qu’elle lit.\n\n'
              'À réserver à ton propre réseau. Ce choix vaut pour « ${cast.device?.name ?? 'cette télé'} », '
              'jusqu’à la fermeture de Bobine.',
              style: const TextStyle(height: 1.5),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Annuler')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Diffuser en direct')),
          ],
        ),
      );
      if (ok != true) return;
    }
    onRetry(viaRelay: !toDirect);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: cast,
    builder: (context, _) {
      final device = cast.device;
      final size = MediaQuery.sizeOf(context);
      final nameSize = math.min(size.width * 0.06, size.height * 0.1).clamp(36.0, 88.0);
      final state = cast.status.state;
      final failed = cast.error != null;
      final stopped = !failed && (state == RemoteState.idle || state == RemoteState.ended);
      final busy = cast.loading && !failed;
      final local = isLocalMedia(cast.item.value?.url ?? '');
      return Stack(
        fit: StackFit.expand,
        children: [
          const ColoredBox(color: Colors.black),
          if (image != null)
            Opacity(
              opacity: 0.28,
              child: NetImage(image, fit: BoxFit.cover, placeholder: const SizedBox.shrink()),
            ),
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: RadialGradient(radius: 1.1, colors: [Color(0x99000000), Color(0xF2000000)]),
            ),
          ),
          Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 48),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    failed ? Icons.error_outline_rounded : Icons.cast_connected_rounded,
                    size: 46,
                    color: DarkColors.accent,
                  ),
                  const SizedBox(height: 18),
                  Text(
                    'EN DIFFUSION SUR',
                    style: darkLabel(color: DarkColors.accent, size: 13).copyWith(letterSpacing: 13 * 0.18),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    (device?.name ?? 'la télé').toUpperCase(),
                    textAlign: TextAlign.center,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: darkPoster(nameSize),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (busy) ...[
                        const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2, color: DarkColors.textSoft),
                        ),
                        const SizedBox(width: 10),
                      ],
                      Flexible(
                        child: Text(
                          castStateLabel(cast),
                          textAlign: TextAlign.center,
                          maxLines: 3,
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w500,
                            height: 1.35,
                            color: failed ? DarkColors.text : DarkColors.textSoft,
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (!failed && !stopped && castSubtitleLabel(cast) != null) ...[
                    const SizedBox(height: 10),
                    Text(
                      castSubtitleLabel(cast)!,
                      textAlign: TextAlign.center,
                      maxLines: 3,
                      style: const TextStyle(fontSize: 13.5, height: 1.4, color: DarkColors.muted),
                    ),
                  ],
                  if (!failed && !stopped && castMirrorHint(cast) != null) ...[
                    const SizedBox(height: 10),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 520),
                      child: Text(
                        castMirrorHint(cast)!,
                        textAlign: TextAlign.center,
                        style: const TextStyle(fontSize: 13.5, height: 1.4, color: DarkColors.muted),
                      ),
                    ),
                  ],
                  if (cast.waitingForSubtitles && !failed) ...[
                    const SizedBox(height: 22),
                    OutlinedButton(onPressed: cast.skipSubtitles, child: const Text('Lancer sans sous-titres')),
                  ],
                  if (failed || stopped) ...[
                    const SizedBox(height: 22),
                    Wrap(
                      alignment: WrapAlignment.center,
                      spacing: 10,
                      runSpacing: 10,
                      children: [
                        FilledButton.icon(
                          onPressed: () => onRetry(),
                          icon: const Icon(Icons.refresh_rounded),
                          label: Text(failed ? 'Réessayer' : 'Relancer'),
                        ),
                        if (failed && !local)
                          OutlinedButton(
                            onPressed: () => _switchMode(context),
                            child: Text(cast.viaRelay ? 'Essayer en direct' : 'Essayer via cet ordinateur'),
                          ),
                      ],
                    ),
                    if (failed && device?.protocol == CastProtocol.chromecast && _tsLive(cast)) ...[
                      const SizedBox(height: 14),
                      const Text(
                        'Chromecast ne lit pas les flux MPEG-TS : essaie une télé DLNA, ou le format HLS dans '
                        'les options avancées de la source.',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 13, height: 1.45, color: DarkColors.faint),
                      ),
                    ],
                  ],
                  const SizedBox(height: 26),
                  TextButton.icon(
                    onPressed: onStop,
                    style: TextButton.styleFrom(foregroundColor: DarkColors.textSoft),
                    icon: const Icon(Icons.laptop_rounded, size: 18),
                    label: const Text('Arrêter et regarder sur cet ordinateur'),
                  ),
                  if (cast.viaRelay && !failed) ...[
                    const SizedBox(height: 6),
                    const Text(
                      'Le flux passe par cet ordinateur : garde Bobine ouvert pendant la diffusion.',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 12.5, color: DarkColors.faint),
                    ),
                  ],
                  if (!cast.viaRelay && !failed && !local && _revealing(cast)) ...[
                    const SizedBox(height: 6),
                    const Text(
                      'En direct : la télé reçoit l’adresse de ton fournisseur, identifiants compris.',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 12.5, color: DarkColors.faint),
                    ),
                  ],
                  // The TV may refuse the stream while reporting that it
                  // plays: the other way to send it stays at hand.
                  if (!failed && !local && device != null) ...[
                    const SizedBox(height: 4),
                    TextButton(
                      onPressed: () => _switchMode(context),
                      style: TextButton.styleFrom(
                        foregroundColor: DarkColors.faint,
                        textStyle: const TextStyle(fontSize: 12.5, decoration: TextDecoration.underline),
                      ),
                      child: Text(
                        cast.viaRelay
                            ? 'La télé n’affiche pas la vidéo ? Essayer en direct'
                            : 'La télé n’affiche pas la vidéo ? Essayer via cet ordinateur',
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      );
    },
  );

  /// The TV is being given an address that holds the account's identifiers.
  static bool _revealing(CastService c) {
    final item = c.item.value;
    return item != null && CastService.directRevealsCredentials(item);
  }

  static bool _tsLive(CastService c) {
    final it = c.item.value;
    if (it == null || !it.isLive) return false;
    return !isHlsUrl(castUrl(it.url, CastProtocol.chromecast));
  }
}

// ------------------------------------------------------------ mini-player

/// Mini-player content while casting: artwork and where it plays.
class CastMiniView extends StatelessWidget {
  const CastMiniView({super.key, required this.cast, required this.image});
  final CastService cast;
  final String? image;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: cast,
    builder: (context, _) => Stack(
      fit: StackFit.expand,
      children: [
        const ColoredBox(color: Colors.black),
        if (image != null)
          Opacity(
            opacity: 0.35,
            child: NetImage(image, fit: BoxFit.cover, decodeWidth: 448, placeholder: const SizedBox.shrink()),
          ),
        Positioned(
          left: 14,
          // Leaves room for the buttons of the mini-player.
          right: 130,
          top: 16,
          child: Row(
            children: [
              const Icon(Icons.cast_connected_rounded, size: 16, color: DarkColors.accent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  cast.device?.name ?? 'Télé',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: darkMono(12, color: DarkColors.accent, height: 1),
                ),
              ),
            ],
          ),
        ),
        if (cast.error != null)
          Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Text(
                cast.error!,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 12.5, color: DarkColors.textSoft),
              ),
            ),
          ),
      ],
    ),
  );
}

/// Cast button of the player's top bar (vermilion while casting).
class CastButton extends StatelessWidget {
  const CastButton({super.key, required this.cast, required this.onTap});
  final CastService cast;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: cast,
    builder: (context, _) {
      final on = cast.active;
      return Tooltip(
        message: on ? 'En diffusion sur ${cast.device!.name} (T)' : 'Caster sur la télé (T)',
        child: IconButton(
          onPressed: onTap,
          iconSize: 22,
          style: IconButton.styleFrom(
            foregroundColor: on ? DarkColors.accent : DarkColors.text,
            fixedSize: const Size(44, 44),
            minimumSize: const Size(44, 44),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          ).copyWith(overlayColor: const WidgetStatePropertyAll(Color(0x24FFFFFF))),
          icon: Icon(on ? Icons.cast_connected_rounded : Icons.cast_rounded),
        ),
      );
    },
  );
}
