import 'package:media_kit/media_kit.dart';

import '../cast/cast_subtitles.dart';
import '../core/format.dart';
import '../core/language.dart';

/// Main line of an audio track: "Français (VF)".
String audioTrackTitle(AudioTrack t, int index) =>
    trackTitle(language: t.language, title: t.title, otherwise: 'Piste ${index + 1}');

/// Second line of an audio track: "E-AC3 · 5.1".
String audioTrackDetail(AudioTrack t) => [
  if (t.codec != null) codecLabel(t.codec!),
  if (t.channelscount != null) channelLayoutLabel(t.channelscount!),
].join(' · ');

String subtitleTrackTitle(SubtitleTrack t, int index) =>
    trackTitle(language: t.language, title: t.title, otherwise: 'Sous-titres ${index + 1}');

String subtitleTrackDetail(SubtitleTrack t) => t.codec == null ? '' : codecLabel(t.codec!);

/// One-line labels (used by the on-screen messages).
String audioTrackLabel(AudioTrack t, int index) {
  final d = audioTrackDetail(t);
  return d.isEmpty ? audioTrackTitle(t, index) : '${audioTrackTitle(t, index)} · $d';
}

String subtitleTrackLabel(SubtitleTrack t, int index) {
  if (t.id == 'no') return 'Désactivés';
  final d = subtitleTrackDetail(t);
  return d.isEmpty ? subtitleTrackTitle(t, index) : '${subtitleTrackTitle(t, index)} · $d';
}

/// What the TV is asked to show when the film goes from here to there: the
/// track [selected] by mpv among [tracks] (its id, empty or "no" for none).
/// [turnedOff]: the user wanted none, rather than mpv finding none to show.
SubtitleChoice subtitleChoiceOf(List<SubtitleTrack> tracks, String selected, {bool turnedOff = false}) {
  final subs = tracks.where((t) => t.id != 'auto' && t.id != 'no').toList();
  // Nothing opened here yet, or a film without subtitles: nothing was chosen.
  if (subs.isEmpty) return const SubtitleAuto();
  final i = subs.indexWhere((t) => t.id == selected);
  return i < 0 ? SubtitleOff(asked: turnedOff) : SubtitlePick(i, language: subs[i].language);
}
