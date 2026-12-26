import 'dart:async';

import '../core/language.dart';
import 'range_reader.dart';
import 'subtitle_file.dart';
import 'subtitle_text.dart';

/// Which subtitles to show on the TV.
sealed class SubtitleChoice {
  const SubtitleChoice();
}

/// As the player of this computer does by itself: the preferred language,
/// else the default track of the film.
class SubtitleAuto extends SubtitleChoice {
  const SubtitleAuto();
}

/// None. Not [asked] for: only true of the film it was seen on, the next one
/// follows [SubtitleAuto].
class SubtitleOff extends SubtitleChoice {
  const SubtitleOff({this.asked = true});
  final bool asked;
}

/// The track of rank [index] of the film; [language] finds it again in the
/// next one.
class SubtitlePick extends SubtitleChoice {
  const SubtitlePick(this.index, {this.language});
  final int index;
  final String? language;
}

/// The subtitles of the film being cast: its tracks, the one chosen, and
/// the reading of its lines.
class CastSubtitles {
  CastSubtitles(this.url, this._reader, this._changed);

  /// Film they belong to.
  final String url;
  final RangeReader _reader;
  final void Function() _changed;

  SubtitleFile? _file;
  List<SubtitleTrackInfo> get tracks => _file?.tracks ?? const [];

  /// Why the tracks of the film are unknown.
  String? problem;

  /// Rank of the track to show; null for none.
  int? chosen;

  /// Why the chosen subtitles do not show, or not to the end.
  String? notice;

  /// How much of [chosen] is read, from 0 to 1; null when not reading.
  double? progress;

  final _known = <int, Map<int, SubtitleCue?>>{};
  final _parts = <int, String>{};
  final _whole = <int, String>{};
  int _job = 0;

  // The TV keeps the subtitles it has loaded, and takes no new track once
  // the film started: each track is announced twice, for the next minutes
  // and for the whole film.
  static int partId(int track) => track * 2 + 1;
  static int wholeId(int track) => track * 2 + 2;

  /// What the TV can show now for [chosen] (see [partId]).
  int? get readyId {
    final i = chosen;
    if (i == null) return null;
    if (_whole.containsKey(i)) return wholeId(i);
    return _parts.containsKey(i) ? partId(i) : null;
  }

  /// Nothing left to read for [chosen].
  bool get complete => chosen == null || _whole.containsKey(chosen);

  /// The WebVTT file of the track announced as [id]; null until it is read.
  Future<String?> text(int id) async {
    final track = (id - 1) ~/ 2;
    return _whole[track] ?? _parts[track];
  }

  String name(int track) =>
      trackTitle(language: tracks[track].language, title: tracks[track].title, otherwise: 'Sous-titres ${track + 1}');

  /// Reads which tracks the film has. Never fails: see [problem].
  Future<void> open({required Duration timeout}) async {
    if (_file != null) return;
    problem = null;
    try {
      _file = await SubtitleFile.open(_reader).timeout(timeout);
    } on SubtitleException catch (e) {
      problem = e.message;
    } on TimeoutException {
      problem = SubtitleException.network;
    } catch (_) {
      problem = SubtitleException.broken;
    } finally {
      _reader.release();
    }
  }

  /// Rank of the track in one of [languages], the first ones preferred: text
  /// rather than pictures, and the one of rank [near] when several fit.
  int? find(Iterable<String?> languages, {int? near}) {
    for (final l in languages) {
      final tag = languageTag(l);
      if (tag == null) continue;
      final same = tracks.where((t) => languageTag(t.language) == tag).toList();
      if (same.isEmpty) continue;
      final text = same.where((t) => t.kind == SubtitleKind.text).toList();
      final best = text.isEmpty ? same : text;
      return (best.where((t) => t.index == near).firstOrNull ?? best.first).index;
    }
    return null;
  }

  /// Chooses [track] (null: none), without reading it yet.
  void choose(int? track) {
    stop();
    chosen = null;
    notice = null;
    if (track == null) return;
    if (track < 0 || track >= tracks.length) {
      notice = problem ?? SubtitleException.broken;
      return;
    }
    switch (tracks[track].kind) {
      case SubtitleKind.text:
        chosen = track;
      case SubtitleKind.image:
        notice = SubtitleException.image;
      case SubtitleKind.other:
        notice = SubtitleException.format;
    }
  }

  /// Reads the chosen track, the lines after [from] first. Never fails: see
  /// [notice].
  Future<void> read(Duration from) async {
    final track = chosen;
    final file = _file;
    if (track == null || file == null || complete) return;
    final job = ++_job;
    bool mine() => job == _job;
    progress = 0;
    notice = null;
    _changed();
    try {
      final cues = await file.readAll(
        track,
        from: from,
        known: _known[track] ??= {},
        wanted: mine,
        onProgress: (done, total) {
          final before = progress ?? 0;
          progress = done / total;
          if (mine() && progress! * 100 ~/ 1 != before * 100 ~/ 1) _changed();
        },
        onFirstPart: (cues) {
          if (!mine()) return;
          _parts.putIfAbsent(track, () => webVtt(cues));
          _changed();
        },
      );
      if (cues != null && mine()) _whole[track] = webVtt(cues);
    } catch (e) {
      if (!mine()) return;
      if (_parts.containsKey(track)) {
        notice = SubtitleException.cut;
      } else {
        chosen = null;
        notice = e is SubtitleException ? e.message : SubtitleException.broken;
      }
    }
    if (!mine()) return;
    progress = null;
    _reader.release();
    _changed();
  }

  /// Stops reading; what is read is kept for the next time.
  void stop() {
    _job++;
    progress = null;
    _reader.release();
  }

  void close() {
    _job++;
    progress = null;
    _reader.close();
  }
}
