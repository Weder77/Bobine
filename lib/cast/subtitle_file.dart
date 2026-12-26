import 'dart:typed_data';

import 'mkv_subtitles.dart';
import 'mp4_subtitles.dart';
import 'range_reader.dart';
import 'subtitle_text.dart';

enum SubtitleKind {
  /// Lines of text: can be sent to the TV.
  text,

  /// Pictures (Blu-ray, DVD, DVB).
  image,

  /// Text in a format Bobine does not read.
  other,
}

/// A subtitle track of a film.
class SubtitleTrackInfo {
  const SubtitleTrackInfo({required this.index, required this.kind, this.language, this.title, this.isDefault = false});

  /// Rank among the subtitle tracks of the file, in its order: the same as
  /// the local player's (mpv numbers them from 1).
  final int index;
  final SubtitleKind kind;
  final String? language;
  final String? title;
  final bool isDefault;
}

/// Where a line is in the file, and when it shows.
class SubtitleEntry {
  const SubtitleEntry({required this.start, required this.offset, this.within = 0, this.length = 0, this.duration});
  final Duration start;
  final Duration? duration;

  /// Place of the line, as the format of the file counts it.
  final int offset;
  final int within;
  final int length;
}

/// The subtitles of a film, read without reading the film: its index says
/// where each line is.
abstract class SubtitleFile {
  const SubtitleFile();

  /// Limits of what a file is believed about.
  static const maxTracks = 128;
  static const maxLines = 20000;
  static const maxLineBytes = 256 * 1024;

  /// Of all the lines of a track together: a film has some 100 KB.
  static const maxTextLength = 4 * 1024 * 1024;
  static const maxIndexBytes = 16 * 1024 * 1024;

  List<SubtitleTrackInfo> get tracks;

  /// Lines of [track], by time.
  Future<List<SubtitleEntry>> entries(int track);

  /// Text of a line; null when it shows nothing or cannot be understood.
  Future<SubtitleCue?> line(int track, SubtitleEntry entry, Duration end);

  /// Reads the header of a film. A file of another kind has no tracks.
  static Future<SubtitleFile> open(RangeReader reader) async {
    final ahead = ReadAhead(reader);
    final head = await ahead.read(0, 12);
    try {
      if (head.length >= 12) {
        final word = ByteData.sublistView(head);
        if (word.getUint32(0) == 0x1A45DFA3) return await MkvSubtitles.open(reader, ahead);
        if (word.getUint32(4) == 0x66747970) return await Mp4Subtitles.open(reader, ahead);
      }
    } on FormatException {
      throw const SubtitleException(SubtitleException.broken);
    } on RangeError {
      throw const SubtitleException(SubtitleException.broken);
    }
    return const _NoSubtitles();
  }

  /// All the lines of [track], those from [from] on first: the film may be
  /// playing already. [onFirstPart] gets the lines of the next [firstPart]
  /// as soon as they are read, when more are to come.
  ///
  /// [known] keeps the lines already read, for the next time. Null when
  /// [wanted] says to stop.
  Future<List<SubtitleCue>?> readAll(
    int track, {
    Duration from = Duration.zero,
    Duration firstPart = const Duration(minutes: 10),
    required Map<int, SubtitleCue?> known,
    required bool Function() wanted,
    void Function(int done, int total)? onProgress,
    void Function(List<SubtitleCue> cues)? onFirstPart,
  }) async {
    final List<SubtitleEntry> all;
    try {
      all = await entries(track);
    } on FormatException {
      throw const SubtitleException(SubtitleException.broken);
    } on RangeError {
      throw const SubtitleException(SubtitleException.broken);
    }
    if (all.isEmpty) throw const SubtitleException(SubtitleException.noIndex);
    // A line that began a little earlier may still be on screen.
    var first = all.indexWhere((e) => e.start >= from - const Duration(seconds: 10));
    if (first < 0) first = 0;
    final until = from + firstPart;
    var part = 0;
    while (first + part < all.length && all[first + part].start < until) {
      part++;
    }
    final cues = <SubtitleCue>[];
    var length = 0;
    for (var n = 0; n < all.length; n++) {
      if (!wanted()) return null;
      final i = (first + n) % all.length;
      final SubtitleCue? cue;
      if (known.containsKey(i)) {
        cue = known[i];
      } else {
        cue = await _line(track, all[i], _end(all, i));
        known[i] = cue;
      }
      if (cue != null) {
        cues.add(cue);
        length += cue.text.length;
        if (length > maxTextLength) throw const SubtitleException(SubtitleException.broken);
      }
      onProgress?.call(n + 1, all.length);
      if (n + 1 == part && part < all.length && cues.isNotEmpty) onFirstPart?.call(List.of(cues));
    }
    if (!wanted()) return null;
    if (cues.isEmpty) throw const SubtitleException(SubtitleException.broken);
    return cues;
  }

  Future<SubtitleCue?> _line(int track, SubtitleEntry e, Duration end) async {
    try {
      return await line(track, e, end);
    } on FormatException {
      return null;
    } on RangeError {
      return null;
    }
  }

  /// When a line leaves the screen: as the file says, else with the next one
  /// (4 s at most).
  static Duration _end(List<SubtitleEntry> all, int i) {
    final e = all[i];
    final d = e.duration;
    if (d != null && d > Duration.zero) return e.start + d;
    final most = e.start + const Duration(seconds: 4);
    final next = i + 1 < all.length ? all[i + 1].start : most;
    return next > e.start && next < most ? next : most;
  }
}

class _NoSubtitles extends SubtitleFile {
  const _NoSubtitles();
  @override
  List<SubtitleTrackInfo> get tracks => const [];
  @override
  Future<List<SubtitleEntry>> entries(int track) async => const [];
  @override
  Future<SubtitleCue?> line(int track, SubtitleEntry entry, Duration end) async => null;
}
