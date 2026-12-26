import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'range_reader.dart';
import 'subtitle_file.dart';
import 'subtitle_text.dart';

/// Subtitles of a Matroska file. Its index (Cues) says where each line is:
/// mkvmerge and FFmpeg list every line of text tracks there.
class MkvSubtitles extends SubtitleFile {
  MkvSubtitles._(this._reader, this._segment, this._scale, this._tracks, this._cuesAt);

  final RangeReader _reader;

  /// Where the content of the segment starts: positions count from there.
  final int _segment;

  /// Nanoseconds per unit of time.
  final int _scale;
  final List<_Track> _tracks;
  final int? _cuesAt;
  Map<int, List<SubtitleEntry>>? _cues;

  /// Length of the header of clusters, the same all along a file as a rule.
  int _clusterHeader = 12;

  /// Read for each line: most fit, with the unknown part of the header.
  static const _lineBytes = 1024;

  @override
  late final List<SubtitleTrackInfo> tracks = [for (final t in _tracks) t.info];

  static Future<MkvSubtitles> open(RangeReader reader, ReadAhead ahead) async {
    final top = await ahead.read(0, 64);
    final ebml = _element(top, 0, top.length);
    final at = ebml.end;
    final seg = _element(await ahead.read(at, 12), 0, 12, header: true);
    if (seg.id != _Id.segment) throw const FormatException('segment');
    final segment = at + seg.start;

    int? tracksAt, infoAt, cuesAt, moreAt;
    void seekHead(Uint8List d) {
      for (final s in _children(d, 0, d.length)) {
        if (s.id != _Id.seek) continue;
        int? id, pos;
        for (final e in _children(d, s.start, s.end)) {
          if (e.id == _Id.seekId) id = _uint(d, e);
          if (e.id == _Id.seekPosition) pos = _uint(d, e);
        }
        if (id == null || pos == null || pos < 0) continue;
        switch (id) {
          case _Id.tracks:
            tracksAt ??= segment + pos;
          case _Id.info:
            infoAt ??= segment + pos;
          case _Id.cues:
            cuesAt ??= segment + pos;
          case _Id.seekHead:
            moreAt ??= segment + pos;
        }
      }
    }

    // The elements before the pictures: they name where the others are.
    var o = segment;
    for (var n = 0; n < 64; n++) {
      final head = await ahead.read(o, 12);
      if (head.length < 2) break;
      final e = _element(head, 0, head.length, header: true);
      if (e.id == _Id.cluster || e.size < 0) break;
      switch (e.id) {
        case _Id.seekHead:
          seekHead(await _content(ahead, o, e, 1 << 20));
        case _Id.tracks:
          tracksAt = o;
        case _Id.info:
          infoAt = o;
        case _Id.cues:
          cuesAt = o;
      }
      if (tracksAt != null && infoAt != null && cuesAt != null) break;
      o += e.start + e.size;
    }
    Future<Uint8List?> at_(int? where, int id, int most) async {
      if (where == null) return null;
      final head = await ahead.read(where, 12);
      final e = _element(head, 0, head.length, header: true);
      return e.id == id ? _content(ahead, where, e, most) : null;
    }

    if ((tracksAt == null || cuesAt == null) && moreAt != null) {
      final more = await at_(moreAt, _Id.seekHead, 1 << 20);
      if (more != null) seekHead(more);
    }
    var scale = 1000000;
    final info = await at_(infoAt, _Id.info, 1 << 20);
    if (info != null) {
      for (final e in _children(info, 0, info.length)) {
        if (e.id == _Id.timestampScale) scale = _uint(info, e).clamp(1, 1000000000);
      }
    }
    final t = await at_(tracksAt, _Id.tracks, SubtitleFile.maxIndexBytes);
    if (t == null) throw const FormatException('tracks');
    return MkvSubtitles._(reader, segment, scale, _readTracks(t), cuesAt);
  }

  static Future<Uint8List> _content(ReadAhead ahead, int at, _Element e, int most) async {
    if (e.size < 0 || e.size > most) throw const FormatException('size');
    final d = await ahead.read(at + e.start, e.size);
    if (d.length < e.size) throw const FormatException('cut');
    return d;
  }

  static List<_Track> _readTracks(Uint8List d) {
    final out = <_Track>[];
    for (final t in _children(d, 0, d.length)) {
      if (t.id != _Id.trackEntry) continue;
      int number = 0, type = 0;
      // What the format says when the file does not.
      String language = 'eng', codec = '';
      String? tag, title;
      var isDefault = true, readable = true, zlib = false;
      var prefix = Uint8List(0);
      for (final e in _children(d, t.start, t.end)) {
        switch (e.id) {
          case _Id.trackNumber:
            number = _uint(d, e);
          case _Id.trackType:
            type = _uint(d, e);
          case _Id.codecId:
            codec = _string(d, e);
          case _Id.language:
            language = _string(d, e);
          case _Id.languageTag:
            tag = _string(d, e);
          case _Id.name:
            title = _string(d, e);
          case _Id.flagDefault:
            isDefault = _uint(d, e) != 0;
          case _Id.contentEncodings:
            final found = _children(d, e.start, e.end).where((x) => x.id == _Id.contentEncoding).toList();
            if (found.length > 1) readable = false;
            for (final x in found) {
              var scope = 1, kind = 0, algo = 0;
              for (final y in _children(d, x.start, x.end)) {
                if (y.id == _Id.encodingScope) scope = _uint(d, y);
                if (y.id == _Id.encodingType) kind = _uint(d, y);
                if (y.id != _Id.compression) continue;
                for (final z in _children(d, y.start, y.end)) {
                  if (z.id == _Id.compressionAlgo) algo = _uint(d, z);
                  if (z.id == _Id.compressionSettings) prefix = Uint8List.sublistView(d, z.start, z.end);
                }
              }
              if (scope & 1 == 0) continue;
              if (kind != 0 || (algo != 0 && algo != 3)) readable = false;
              zlib = algo == 0;
              if (algo == 0) prefix = Uint8List(0);
            }
        }
      }
      if (type != 17) continue;
      if (out.length >= SubtitleFile.maxTracks) break;
      final ass = const {'S_TEXT/ASS', 'S_TEXT/SSA', 'S_ASS', 'S_SSA'}.contains(codec);
      final text = ass || const {'S_TEXT/UTF8', 'S_TEXT/ASCII', 'S_TEXT/WEBVTT'}.contains(codec);
      final image = const {'S_HDMV/PGS', 'S_VOBSUB', 'S_DVBSUB', 'S_IMAGE/BMP'}.contains(codec);
      out.add(
        _Track(
          number: number,
          ass: ass,
          zlib: zlib,
          prefix: prefix,
          info: SubtitleTrackInfo(
            index: out.length,
            kind: image
                ? SubtitleKind.image
                : (text && readable)
                ? SubtitleKind.text
                : SubtitleKind.other,
            language: (tag == null || tag.isEmpty) ? language : tag,
            title: title,
            isDefault: isDefault,
          ),
        ),
      );
    }
    return out;
  }

  @override
  Future<List<SubtitleEntry>> entries(int track) async =>
      (_cues ??= await _readCues())[_tracks[track].number] ?? const [];

  Future<Map<int, List<SubtitleEntry>>> _readCues() async {
    final at = _cuesAt;
    if (at == null) return const {};
    final ahead = ReadAhead(_reader);
    final head = await ahead.read(at, 12);
    final e = _element(head, 0, head.length, header: true);
    if (e.id != _Id.cues) return const {};
    final d = await _content(ahead, at, e, SubtitleFile.maxIndexBytes);
    final out = {for (final t in _tracks) t.number: <SubtitleEntry>[]};
    for (final p in _children(d, 0, d.length)) {
      if (p.id != _Id.cuePoint) continue;
      var time = 0;
      for (final x in _children(d, p.start, p.end)) {
        if (x.id == _Id.cueTime) time = _uint(d, x);
        if (x.id != _Id.cuePositions) continue;
        int? number, cluster, within, duration;
        for (final y in _children(d, x.start, x.end)) {
          switch (y.id) {
            case _Id.cueTrack:
              number = _uint(d, y);
            case _Id.cueCluster:
              cluster = _uint(d, y);
            case _Id.cueRelative:
              within = _uint(d, y);
            case _Id.cueDuration:
              duration = _uint(d, y);
          }
        }
        final lines = out[number];
        // Without its place in the cluster, finding a line means reading
        // megabytes of pictures.
        if (lines == null || cluster == null || within == null || cluster < 0 || within < 0) continue;
        if (lines.length >= SubtitleFile.maxLines) continue;
        lines.add(
          SubtitleEntry(
            start: _duration(time),
            duration: duration == null ? null : _duration(duration),
            offset: _segment + cluster,
            within: within,
          ),
        );
      }
    }
    for (final l in out.values) {
      l.sort((a, b) => a.start.compareTo(b.start));
    }
    return out;
  }

  /// [units] of the file's clock.
  Duration _duration(int units) =>
      Duration(microseconds: (units.clamp(0, 1 << 40) * (_scale / 1000)).clamp(0, 1e15).round());

  @override
  Future<SubtitleCue?> line(int track, SubtitleEntry entry, Duration end) async {
    final t = _tracks[track];
    // The position counts from the end of the cluster's header, 5 to 12
    // bytes long: read from the shortest, so that one request is enough.
    final from = entry.offset + entry.within + 5;
    var d = await _reader.read(from, _lineBytes);
    var block = _block(d, _clusterHeader - 5, t.number);
    if (block == null) {
      final h = await _reader.read(entry.offset, 12);
      final c = _element(h, 0, h.length, header: true);
      if (c.id != _Id.cluster) return null;
      _clusterHeader = c.start;
      block = _block(d, _clusterHeader - 5, t.number);
      if (block == null) return null;
    }
    if (block.end > d.length) {
      if (block.end > SubtitleFile.maxLineBytes) return null;
      d = await _reader.read(from, block.end);
      block = _block(d, _clusterHeader - 5, t.number);
      if (block == null || block.end > d.length) return null;
    }
    var bytes = Uint8List.sublistView(d, block.start, block.dataEnd);
    if (t.zlib) {
      bytes = _inflate(bytes);
    } else if (t.prefix.isNotEmpty) {
      bytes = Uint8List.fromList([...t.prefix, ...bytes]);
    }
    final raw = subtitleString(bytes);
    final text = t.ass ? assToVtt(raw) : srtToVtt(raw);
    if (text == null) return null;
    final units = block.duration;
    final until = entry.duration == null && units != null && units > 0 ? entry.start + _duration(units) : end;
    return SubtitleCue(entry.start, until, text, top: isTopPlaced(raw));
  }

  /// The block of track [number] at [at] in [d]; null when there is none.
  /// When it goes past the end of [d], only its [_Block.end] counts.
  static _Block? _block(Uint8List d, int at, int number) {
    if (at < 0 || at + 2 > d.length) return null;
    final _Element e;
    try {
      e = _element(d, at, d.length, header: true);
    } on FormatException {
      return null;
    }
    if ((e.id != _Id.blockGroup && e.id != _Id.simpleBlock) || e.size < 4) return null;
    final end = e.start + e.size;
    if (end > d.length) return _Block(e.start, e.start, end, null);
    _Element? data = e.id == _Id.simpleBlock ? _Element(e.id, e.start, e.size) : null;
    int? duration;
    if (data == null) {
      for (final x in _children(d, e.start, end)) {
        if (x.id == _Id.block) data = x;
        if (x.id == _Id.blockDuration) duration = _uint(d, x);
      }
    }
    if (data == null) return null;
    final (track, after) = _vint(d, data.start, data.end);
    // Time (2 bytes) and flags; several lines in one block are not used for text.
    if (track != number || after + 3 > data.end || d[after + 2] & 0x06 != 0) return null;
    return _Block(after + 3, data.end, end, duration);
  }

  static Uint8List _inflate(Uint8List bytes) {
    final out = _Bounded(SubtitleFile.maxLineBytes);
    ZLibDecoder().startChunkedConversion(out)
      ..add(bytes)
      ..close();
    return out.take();
  }
}

/// Collects what is decompressed, up to a limit.
class _Bounded implements Sink<List<int>> {
  _Bounded(this.most);
  final int most;
  final _bytes = BytesBuilder();

  @override
  void add(List<int> data) {
    if (_bytes.length + data.length > most) throw const FormatException('size');
    _bytes.add(data);
  }

  @override
  void close() {}

  Uint8List take() => _bytes.takeBytes();
}

class _Track {
  _Track({required this.number, required this.ass, required this.zlib, required this.prefix, required this.info});
  final int number;
  final bool ass;
  final bool zlib;

  /// Bytes every line starts with, left out of the file.
  final Uint8List prefix;
  final SubtitleTrackInfo info;
}

class _Block {
  _Block(this.start, this.dataEnd, this.end, this.duration);

  /// The text.
  final int start;
  final int dataEnd;

  /// End of the whole element.
  final int end;
  final int? duration;
}

// ------------------------------------------------------------------- EBML

class _Id {
  static const segment = 0x18538067, seekHead = 0x114D9B74, seek = 0x4DBB, seekId = 0x53AB, seekPosition = 0x53AC;
  static const info = 0x1549A966, timestampScale = 0x2AD7B1, cluster = 0x1F43B675;
  static const tracks = 0x1654AE6B, trackEntry = 0xAE, trackNumber = 0xD7, trackType = 0x83, codecId = 0x86;
  static const language = 0x22B59C, languageTag = 0x22B59D, name = 0x536E, flagDefault = 0x88;
  static const contentEncodings = 0x6D80, contentEncoding = 0x6240, encodingScope = 0x5032, encodingType = 0x5033;
  static const compression = 0x5034, compressionAlgo = 0x4254, compressionSettings = 0x4255;
  static const cues = 0x1C53BB6B, cuePoint = 0xBB, cueTime = 0xB3, cuePositions = 0xB7, cueTrack = 0xF7;
  static const cueCluster = 0xF1, cueRelative = 0xF0, cueDuration = 0xB2;
  static const blockGroup = 0xA0, block = 0xA1, blockDuration = 0x9B, simpleBlock = 0xA3;
}

/// An element: [start] of its content and its [size] (-1 when the file does
/// not say, as in a live recording).
class _Element {
  const _Element(this.id, this.start, this.size);
  final int id;
  final int start;
  final int size;
  int get end => start + size;
}

/// Variable-length number at [o]: its value, without the length mark unless
/// [keep], and what follows.
(int, int) _vint(Uint8List d, int o, int end, {bool keep = false, int most = 8}) {
  if (o >= end) throw const FormatException('end');
  final b = d[o];
  var n = 1;
  while (n <= most && b & (0x80 >> (n - 1)) == 0) {
    n++;
  }
  if (n > most || o + n > end) throw const FormatException('number');
  var v = keep ? b : b & (0xFF >> n);
  var ones = !keep && v == (0xFF >> n);
  for (var i = 1; i < n; i++) {
    v = v << 8 | d[o + i];
    ones = ones && d[o + i] == 0xFF;
  }
  return (ones ? -1 : v, o + n);
}

/// The element at [o]. Its content must be within [end], unless only its
/// [header] is there.
_Element _element(Uint8List d, int o, int end, {bool header = false}) {
  final (id, a) = _vint(d, o, end, keep: true, most: 4);
  final (size, b) = _vint(d, a, end);
  if (!header && (size < 0 || size > end - b)) throw const FormatException('size');
  return _Element(id, b, size);
}

Iterable<_Element> _children(Uint8List d, int start, int end) sync* {
  var o = start;
  while (o < end) {
    final e = _element(d, o, end);
    yield e;
    o = e.end;
  }
}

int _uint(Uint8List d, _Element e) {
  if (e.size > 8) throw const FormatException('integer');
  var v = 0;
  for (var i = e.start; i < e.end; i++) {
    v = v << 8 | d[i];
  }
  return v;
}

String _string(Uint8List d, _Element e) =>
    subtitleString(Uint8List.sublistView(d, e.start, min(e.end, e.start + 512))).replaceAll('\u0000', '').trim();
