import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'range_reader.dart';
import 'subtitle_file.dart';
import 'subtitle_text.dart';

/// Subtitles of an MP4 file ("mov_text"): the tables of each track say where
/// its lines are.
class Mp4Subtitles extends SubtitleFile {
  Mp4Subtitles._(this._reader, this._tracks);
  final RangeReader _reader;
  final List<(SubtitleTrackInfo, List<SubtitleEntry>)> _tracks;

  @override
  late final List<SubtitleTrackInfo> tracks = [for (final t in _tracks) t.$1];

  static Future<Mp4Subtitles> open(RangeReader reader, ReadAhead ahead) async {
    final moov = await _find(ahead, 0, null, 'moov');
    if (moov == null) throw const FormatException('moov');
    var movieScale = 1000;
    final parts = <_Box>[];
    await for (final b in _boxes(ahead, moov.start, moov.end)) {
      if (b.type == 'mvhd') {
        final d = await ahead.read(b.start, 24);
        movieScale = max(1, d[0] == 1 ? _u32(d, 20) : _u32(d, 12));
      } else if (b.type == 'trak') {
        parts.add(b);
      }
      if (parts.length > SubtitleFile.maxTracks) break;
    }

    // What each track holds; only those of subtitles are read whole (the
    // tables of the picture are megabytes long).
    final chapters = <int>{};
    final subs = <(int, _Box)>[];
    for (final p in parts) {
      var id = 0;
      var kind = '';
      await for (final b in _boxes(ahead, p.start, p.end)) {
        Future<Uint8List> read(int most) => ahead.read(b.start, min(b.end - b.start, most));
        switch (b.type) {
          case 'tkhd':
            final d = await read(24);
            id = _u32(d, d[0] == 1 ? 20 : 12);
          case 'tref':
            final d = await read(1024);
            final chap = _child(d, 0, d.length, 'chap');
            for (var o = chap?.start ?? 0; o + 4 <= min(chap?.end ?? 0, d.length); o += 4) {
              chapters.add(_u32(d, o));
            }
          case 'mdia':
            final hdlr = await _find(ahead, b.start, b.end, 'hdlr');
            if (hdlr == null || hdlr.end - hdlr.start < 12) continue;
            kind = _type(await ahead.read(hdlr.start, 12), 8);
        }
      }
      if (const {'sbtl', 'subt', 'text', 'subp', 'clcp'}.contains(kind)) subs.add((id, p));
    }
    final out = <(SubtitleTrackInfo, List<SubtitleEntry>)>[];
    for (final (id, p) in subs) {
      if (chapters.contains(id)) continue;
      final size = p.end - p.start;
      if (size > SubtitleFile.maxIndexBytes) throw const FormatException('size');
      out.add(_readTrack(await ahead.read(p.start, size), out.length, movieScale));
    }
    return Mp4Subtitles._(reader, out);
  }

  static (SubtitleTrackInfo, List<SubtitleEntry>) _readTrack(Uint8List d, int index, int movieScale) {
    _Box need(_Box parent, String type) =>
        _child(d, parent.start, parent.end, type) ?? (throw FormatException('no $type'));
    final all = _Box('trak', 0, d.length);
    final tkhd = need(all, 'tkhd');
    final mdia = need(all, 'mdia');
    final mdhd = need(mdia, 'mdhd');
    final long = d[mdhd.start] == 1;
    final scale = max(1, _u32(d, mdhd.start + (long ? 20 : 12)));
    final lang = _u16(d, mdhd.start + (long ? 32 : 20));
    final language = lang < 0x400 || lang == 0x7FFF
        ? null
        : String.fromCharCodes([
            for (final s in const [10, 5, 0]) (lang >> s & 0x1F) + 0x60,
          ]);
    final stbl = need(need(mdia, 'minf'), 'stbl');
    final stsd = need(stbl, 'stsd');
    final format = stsd.end - stsd.start >= 16 ? _type(d, stsd.start + 12) : '';
    final kind = switch (format) {
      'tx3g' || 'text' => SubtitleKind.text,
      'mp4s' => SubtitleKind.image,
      _ => SubtitleKind.other,
    };
    final info = SubtitleTrackInfo(index: index, kind: kind, language: language, isDefault: d[tkhd.start + 3] & 1 != 0);
    if (kind != SubtitleKind.text) return (info, const []);

    // An edit list moves the whole track in time.
    var shift = 0.0;
    final edts = _child(d, 0, d.length, 'edts');
    final elst = edts == null ? null : _child(d, edts.start, edts.end, 'elst');
    if (elst != null) {
      final wide = d[elst.start] == 1;
      final each = wide ? 20 : 12;
      for (var i = 0, o = elst.start + 8; i < min(_u32(d, elst.start + 4), 8) && o + each <= elst.end; i++, o += each) {
        final length = wide ? _u64(d, o) : _u32(d, o);
        final from = wide ? ByteData.sublistView(d).getInt64(o + 8) : ByteData.sublistView(d).getInt32(o + 4);
        if (from >= 0) {
          shift -= from / scale;
          break;
        }
        shift += length / movieScale;
      }
    }

    final stsz = need(stbl, 'stsz');
    final stsc = need(stbl, 'stsc');
    final stts = need(stbl, 'stts');
    final co = _child(d, stbl.start, stbl.end, 'stco');
    final co64 = _child(d, stbl.start, stbl.end, 'co64');
    final chunks = co ?? co64 ?? (throw const FormatException('chunks'));
    final fixed = _u32(d, stsz.start + 4);
    final count = min(_u32(d, stsz.start + 8), SubtitleFile.maxLines * 2);
    final chunkCount = _u32(d, chunks.start + 4);
    final runs = _u32(d, stsc.start + 4);
    final times = _u32(d, stts.start + 4);

    final lines = <SubtitleEntry>[];
    var run = 0, timeRun = 0, timeLeft = times == 0 ? 0 : _u32(d, stts.start + 8);
    var clock = 0, sample = 0;
    for (var chunk = 1; chunk <= chunkCount && sample < count; chunk++) {
      while (run + 1 < runs && _u32(d, stsc.start + 8 + (run + 1) * 12) <= chunk) {
        run++;
      }
      final inChunk = _u32(d, stsc.start + 8 + run * 12 + 4);
      var at = co != null ? _u32(d, chunks.start + 8 + (chunk - 1) * 4) : _u64(d, chunks.start + 8 + (chunk - 1) * 8);
      for (var i = 0; i < inChunk && sample < count; i++, sample++) {
        final size = fixed != 0 ? fixed : _u32(d, stsz.start + 12 + sample * 4);
        while (timeLeft == 0 && timeRun + 1 < times) {
          timeRun++;
          timeLeft = _u32(d, stts.start + 8 + timeRun * 8);
        }
        final step = timeRun < times ? _u32(d, stts.start + 12 + timeRun * 8) : 0;
        if (timeLeft > 0) timeLeft--;
        final start = clock / scale + shift;
        // Two bytes: an empty line, between two others.
        if (size > 2 && size <= SubtitleFile.maxLineBytes && lines.length < SubtitleFile.maxLines) {
          lines.add(SubtitleEntry(start: _seconds(start), duration: _seconds(step / scale), offset: at, length: size));
        }
        at += size;
        clock += step;
      }
    }
    lines.sort((a, b) => a.start.compareTo(b.start));
    return (info, lines);
  }

  static Duration _seconds(double s) => Duration(microseconds: (s * 1e6).clamp(0, 1e15).round());

  @override
  Future<List<SubtitleEntry>> entries(int track) async => _tracks[track].$2;

  @override
  Future<SubtitleCue?> line(int track, SubtitleEntry entry, Duration end) async {
    final d = await _reader.read(entry.offset, entry.length);
    if (d.length < 2) return null;
    final n = _u16(d, 0);
    if (n == 0 || n > d.length - 2) return null;
    final bytes = Uint8List.sublistView(d, 2, 2 + n);
    final String raw;
    if (n >= 2 && (bytes[0] == 0xFE && bytes[1] == 0xFF || bytes[0] == 0xFF && bytes[1] == 0xFE)) {
      final big = bytes[0] == 0xFE;
      raw = String.fromCharCodes([
        for (var i = 2; i + 1 < n; i += 2) big ? bytes[i] << 8 | bytes[i + 1] : bytes[i + 1] << 8 | bytes[i],
      ]);
    } else {
      raw = subtitleString(bytes);
    }
    final text = srtToVtt(raw);
    return text == null ? null : SubtitleCue(entry.start, end, text, top: isTopPlaced(raw));
  }
}

// ------------------------------------------------------------------ boxes

class _Box {
  const _Box(this.type, this.start, this.end);
  final String type;

  /// Its content.
  final int start;
  final int end;
}

int _u16(Uint8List d, int o) => ByteData.sublistView(d).getUint16(o);
int _u32(Uint8List d, int o) => ByteData.sublistView(d).getUint32(o);
int _u64(Uint8List d, int o) {
  final v = ByteData.sublistView(d).getUint64(o);
  if (v < 0) throw const FormatException('number');
  return v;
}

String _type(Uint8List d, int o) => latin1.decode(Uint8List.sublistView(d, o, o + 4));

/// Header of a box at [o] in [d], which starts at [base] in the file; [end]
/// is that of its parent (null: the end of the file, unknown).
_Box? _header(Uint8List d, int o, int base, int? end) {
  if (o + 8 > d.length) return null;
  final type = _type(d, o + 4);
  var size = _u32(d, o);
  var head = 8;
  if (size == 1) {
    if (o + 16 > d.length) return null;
    size = _u64(d, o + 8);
    head = 16;
  } else if (size == 0) {
    if (end == null) return null;
    size = end - base - o;
  }
  if (size < head) throw const FormatException('box');
  final at = base + o;
  return _Box(type, at + head, end == null ? at + size : min(end, at + size));
}

/// First box of [type] between [start] and [end] of [d], cut at [end] when
/// only the beginning of the parent was read.
_Box? _child(Uint8List d, int start, int end, String type) {
  var o = start;
  while (o < end) {
    final b = _header(d, o, 0, end);
    if (b == null) return null;
    if (b.type == type) return b;
    o = b.end;
  }
  return null;
}

/// Boxes of the file between [start] and [end], reading only their headers.
Stream<_Box> _boxes(ReadAhead ahead, int start, int? end) async* {
  var o = start;
  for (var n = 0; n < 4096 && (end == null || o < end); n++) {
    final d = await ahead.read(o, 16);
    final b = _header(d, 0, o, end);
    if (b == null) return;
    yield b;
    o = b.end;
  }
}

Future<_Box?> _find(ReadAhead ahead, int start, int? end, String type) async {
  await for (final b in _boxes(ahead, start, end)) {
    if (b.type == type) return b;
  }
  return null;
}
