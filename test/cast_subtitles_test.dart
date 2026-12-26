import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:bobine/cast/range_reader.dart';
import 'package:bobine/cast/subtitle_file.dart';
import 'package:bobine/cast/subtitle_text.dart';
import 'package:flutter_test/flutter_test.dart';

/// Bytes in memory, counting what is asked.
class _Memory implements RangeReader {
  _Memory(this.bytes);
  final Uint8List bytes;
  int reads = 0;
  final offsets = <int>[];

  @override
  Future<Uint8List> read(int offset, int length) async {
    reads++;
    offsets.add(offset);
    expect(length, lessThanOrEqualTo(SubtitleFile.maxIndexBytes));
    if (offset < 0 || offset >= bytes.length) return Uint8List(0);
    return Uint8List.sublistView(bytes, offset, min(bytes.length, offset + length));
  }

  @override
  void release() {}
  @override
  void close() {}
}

_Memory _fixture(String name) => _Memory(File('test/fixtures/$name').readAsBytesSync());

Matcher _fails(String message) => throwsA(isA<SubtitleException>().having((e) => e.message, 'message', message));

/// The French lines of the test films, as the TV gets them.
const _french = [
  'Bonjour.',
  '<i>Où est-il ?</i>',
  'Tom &amp; Léa &lt; 3',
  '- Oui.\n- Non.',
  'En haut',
  'Sixième',
  'Septième',
  'Huitième',
  'Neuvième',
  'Dixième',
  'Onzième',
  'Dernière réplique',
];

Future<List<SubtitleCue>> _all(SubtitleFile f, int track, {Duration from = Duration.zero}) async =>
    (await f.readAll(track, from: from, known: {}, wanted: () => true))!;

/// A file whose lines all hold [text].
class _Lines extends SubtitleFile {
  _Lines(this.text);
  final String text;
  int read = 0;
  @override
  List<SubtitleTrackInfo> get tracks => const [SubtitleTrackInfo(index: 0, kind: SubtitleKind.text)];
  @override
  Future<List<SubtitleEntry>> entries(int track) async => [
    for (var i = 0; i < SubtitleFile.maxLines; i++)
      SubtitleEntry(
        start: Duration(seconds: i),
        offset: i,
      ),
  ];
  @override
  Future<SubtitleCue?> line(int track, SubtitleEntry e, Duration end) async {
    read++;
    return SubtitleCue(e.start, end, text);
  }
}

void main() {
  group('text', () {
    test('braces and tags left open, or made to be slow, are read in one pass', () {
      expect(srtToVtt(r'{\an8}Haut {note} {\i1}oui{\i0} {\i1 non'), r'Haut {note} <i>oui</i> {\i1 non');
      expect(srtToVtt('1 < 2 <i>oui</i> < / b >non< i'), '1 &lt; 2 <i>oui</i> </b>non&lt; i');
      expect(assToVtt(r'0,0,D,,0,0,0,,{note \i1}oui{*\i0} {non'), '<i>oui</i> {non');
      expect(isTopPlaced(r'{\fs20\an8}x'), isTrue);
      expect(isTopPlaced(r'{\an2}x \an8'), isFalse);

      final clock = Stopwatch()..start();
      const n = 20000;
      for (final raw in ['{' * n, r'{\' * n, '<' * n, '<${' ' * n}', '</${' ' * n}i', '<i${' ' * n}']) {
        srtToVtt(raw);
        assToVtt('0,0,D,,0,0,0,,$raw');
        isTopPlaced(raw);
      }
      expect(clock.elapsedMilliseconds, lessThan(1000));
    });

    test('SubRip: italics kept, colours removed, the rest escaped', () {
      expect(srtToVtt('<i>oui</i> & <font color="red">non</font> <3'), '<i>oui</i> &amp; non &lt;3');
      expect(srtToVtt('a --> b'), 'a --&gt; b');
      expect(srtToVtt(r'{\an8}Haut'), 'Haut');
      expect(isTopPlaced(r'{\an8}Haut'), isTrue);
      expect(isTopPlaced(r'{\an2}Bas'), isFalse);
      // An empty line would end the line on the TV.
      expect(srtToVtt('un\r\n\r\ndeux\n'), 'un\ndeux');
      expect(srtToVtt('<i> </i>'), isNull);
    });

    test('ASS: fields, line breaks and styles; no drawings nor notes', () {
      expect(assToVtt(r'0,0,Default,,0,0,0,,Salut, toi\N{\i1}ici{\i0}'), 'Salut, toi\n<i>ici</i>');
      expect(assToVtt(r'0,0,Default,,0,0,0,,{\pos(10,20)\fs30}Titre{note du traducteur}'), 'Titre');
      expect(assToVtt(r'0,0,Default,,0,0,0,,{\p1}m 0 0 l 1 1{\p0}'), isNull);
      expect(assToVtt('pas un événement'), isNull);
    });

    test('WebVTT: in order, repeats removed, top of the picture', () {
      const s = Duration(seconds: 1);
      final vtt = webVtt([
        const SubtitleCue(Duration(hours: 1, minutes: 2, seconds: 3, milliseconds: 4), Duration(hours: 2), 'B'),
        SubtitleCue(s, s * 2, 'A', top: true),
        SubtitleCue(s, s * 2, 'A', top: true),
      ]);
      expect(vtt, 'WEBVTT\n\n00:00:01.000 --> 00:00:02.000 line:0\nA\n\n01:02:03.004 --> 02:00:00.000\nB\n');
    });
  });

  group('films', () {
    for (final name in ['subs_ffmpeg.mkv', 'subs_start.mp4', 'subs_end.mp4']) {
      test('$name: every line, at its time', () async {
        final f = await SubtitleFile.open(_fixture(name));
        expect(f.tracks.map((t) => t.language), ['fre', 'eng']);
        expect(f.tracks.map((t) => t.kind), everyElement(SubtitleKind.text));
        final fr = await _all(f, 0);
        // mov_text has no italics in its text: they are kept apart.
        final expected = name.endsWith('.mp4') ? [for (final l in _french) l.replaceAll(RegExp('</?i>'), '')] : _french;
        expect(fr.map((c) => c.text), expected);
        // FFmpeg moved the whole film, picture included, by the 128 ms its
        // sound starts early.
        final late_ = name == 'subs_ffmpeg.mkv' ? 128 : 0;
        for (final (i, c) in fr.indexed) {
          expect(c.start.inMilliseconds, closeTo(1500 + late_ + i * 2400, 2), reason: '$c');
          expect(c.end.inMilliseconds, closeTo(3200 + late_ + i * 2400, 2), reason: '$c');
        }
        final en = await _all(f, 1);
        expect(en.map((c) => c.text), [for (var i = 1; i <= 12; i++) 'English line $i']);
        expect(en.last.start.inMilliseconds, closeTo(1000 + late_ + 11 * 2400, 2));
      });
    }

    test('mkvmerge: pictures counted among the tracks, compressed text read', () async {
      final f = await SubtitleFile.open(_fixture('subs_mkvmerge.mkv'));
      expect(f.tracks.map((t) => (t.index, t.kind, t.language)), [
        (0, SubtitleKind.image, 'en'),
        (1, SubtitleKind.text, 'fr'),
        (2, SubtitleKind.text, 'en'),
      ]);
      final fr = await _all(f, 1);
      expect(fr.map((c) => c.text), _french);
      expect(fr[4].top, isTrue);
      expect(fr.first.end.inMilliseconds, closeTo(3200, 2));
      expect((await _all(f, 2)).map((c) => c.text), [for (var i = 1; i <= 12; i++) 'English line $i']);
    });

    test('titles and the default track are read', () async {
      final f = await SubtitleFile.open(_fixture('subs_ffmpeg.mkv'));
      expect(f.tracks.map((t) => t.isDefault), [false, true]);
      expect(f.tracks.last.title, 'SDH');
    });

    test('one small request for each line, from where the film is', () async {
      final r = _fixture('subs_ffmpeg.mkv');
      final f = await SubtitleFile.open(r);
      final all = await f.entries(0);
      r
        ..reads = 0
        ..offsets.clear();
      final parts = <List<SubtitleCue>>[];
      final steps = <int>[];
      final known = <int, SubtitleCue?>{};
      final cues = await f.readAll(
        0,
        from: const Duration(seconds: 20),
        firstPart: const Duration(seconds: 6),
        known: known,
        wanted: () => true,
        onFirstPart: parts.add,
        onProgress: (done, total) => steps.add(done * 100 ~/ total),
      );
      expect(cues, hasLength(12));
      // The first one may ask for the header of its cluster as well.
      expect(r.reads, lessThanOrEqualTo(13));
      // From 10 s before the picture on screen.
      expect(r.offsets.first, greaterThan(all[2].offset));
      expect(parts.single.first.start, greaterThanOrEqualTo(const Duration(seconds: 10)));
      expect(parts.single.last.start, lessThan(const Duration(seconds: 26)));
      expect(steps.last, 100);

      // Already read: nothing is asked again.
      r.reads = 0;
      expect(await f.readAll(0, known: known, wanted: () => true), hasLength(12));
      expect(r.reads, 0);
    });

    test('stops when it is no longer wanted', () async {
      final r = _fixture('subs_ffmpeg.mkv');
      final f = await SubtitleFile.open(r);
      var left = 3;
      expect(await f.readAll(0, known: {}, wanted: () => left-- > 0), isNull);
      expect(r.reads, lessThan(8));
    });

    test('no index: said, and the film is not read through', () async {
      final r = _fixture('subs_noindex.mkv');
      final f = await SubtitleFile.open(r);
      expect(f.tracks.single.kind, SubtitleKind.text);
      await expectLater(_all(f, 0), _fails(SubtitleException.noIndex));
      expect(r.reads, lessThan(6));
    });

    test('more text than any film has: given up before the memory fills', () async {
      final file = _Lines('x' * 100000);
      await expectLater(_all(file, 0), _fails(SubtitleException.broken));
      expect(file.read * 100000, lessThanOrEqualTo(SubtitleFile.maxTextLength + 100000));
    });

    test('MP4: chapters are not subtitles, wherever the file says so', () async {
      final f = await SubtitleFile.open(_fixture('subs_chapters.mp4'));
      expect(f.tracks, hasLength(1));
      expect((await _all(f, 0)).map((c) => c.text), isNot(contains(contains('Chapitre'))));
    });

    test('another kind of file has no tracks', () async {
      final ts = Uint8List(4096)..[0] = 0x47;
      expect((await SubtitleFile.open(_Memory(ts))).tracks, isEmpty);
      expect((await SubtitleFile.open(_Memory(Uint8List(3)))).tracks, isEmpty);
    });

    test('damaged files end with an error or fewer lines, never a loop or another exception', () async {
      final random = Random(7);
      for (final name in ['subs_ffmpeg.mkv', 'subs_mkvmerge.mkv', 'subs_start.mp4', 'subs_end.mp4']) {
        final whole = File('test/fixtures/$name').readAsBytesSync();
        for (var n = 0; n < 250; n++) {
          final bytes = Uint8List.fromList(n.isEven ? whole : whole.sublist(0, random.nextInt(whole.length)));
          if (bytes.length < 32) continue;
          // The header, and the index at the end, are what is believed.
          final ends = min(6000, bytes.length);
          for (var k = 0; k < 6; k++) {
            final at = random.nextBool() ? random.nextInt(ends) : bytes.length - 1 - random.nextInt(ends);
            bytes[at] = random.nextBool() ? 0xFF : random.nextInt(256);
          }
          final r = _Memory(bytes);
          try {
            final f = await SubtitleFile.open(r);
            for (final t in f.tracks) {
              if (t.kind == SubtitleKind.text) await _all(f, t.index);
            }
          } on SubtitleException {
            // Said to the user.
          }
          expect(r.reads, lessThan(9000), reason: '$name $n');
        }
      }
    }, timeout: const Timeout(Duration(seconds: 60)));
  });

  group('reading at the provider', () {
    late HttpServer server;
    late Uint8List film;
    final asked = <(String, String?, String?)>[];
    late FutureOr<bool> Function(HttpRequest req) before;

    setUp(() async {
      film = Uint8List.fromList(List.generate(300000, (i) => i * 7 & 0xFF));
      asked.clear();
      before = (_) => false;
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final range = req.headers.value('range');
        asked.add((req.uri.path, range, req.headers.value('user-agent')));
        try {
          if (await before(req)) return;
          final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range!)!;
          final a = int.parse(m[1]!), b = min(int.parse(m[2]!), film.length - 1);
          final res = req.response;
          if (a >= film.length) {
            res.statusCode = 416;
          } else {
            res
              ..statusCode = 206
              ..headers.set('content-range', 'bytes $a-$b/${film.length}')
              ..contentLength = b - a + 1
              ..add(film.sublist(a, b + 1));
          }
          await res.close();
        } catch (_) {}
      });
    });
    tearDown(() => server.close(force: true));

    HttpRangeReader reader({Duration timeout = const Duration(seconds: 5)}) => HttpRangeReader(
      'http://127.0.0.1:${server.port}/movie/u/p/9.mkv',
      userAgent: 'VLC/3.0',
      timeout: timeout,
      pauses: const [Duration(milliseconds: 20), Duration(milliseconds: 20)],
    );

    test('the very bytes asked, with the source User-Agent', () async {
      final r = reader();
      expect(await r.read(1000, 50), film.sublist(1000, 1050));
      expect(await r.read(film.length - 10, 50), film.sublist(film.length - 10));
      expect(await r.read(film.length + 10, 50), isEmpty);
      expect(asked.first, ('/movie/u/p/9.mkv', 'bytes=1000-1049', 'VLC/3.0'));
      r.close();
    });

    test('a redirection is followed once, and asked again when it no longer works', () async {
      var expired = false;
      before = (req) async {
        if (req.uri.path.startsWith('/movie')) {
          await req.response.redirect(Uri.parse('/cdn/film?t=${asked.length}'));
          return true;
        }
        if (!expired) return false;
        expired = false;
        req.response.statusCode = 403;
        await req.response.close();
        return true;
      };
      final r = reader();
      await r.read(0, 10);
      await r.read(10, 10);
      expect(asked.map((a) => a.$1), ['/movie/u/p/9.mkv', '/cdn/film', '/cdn/film']);
      expired = true;
      expect(await r.read(20, 10), film.sublist(20, 30));
      expect(asked.skip(3).map((a) => a.$1), ['/cdn/film', '/movie/u/p/9.mkv', '/cdn/film']);
      r.close();
    });

    test('a provider that ignores ranges is left at once', () async {
      var sent = 0;
      before = (req) async {
        final res = req.response..contentLength = 1 << 30;
        try {
          while (sent < 1 << 30) {
            res.add(Uint8List(65536));
            await res.flush();
            sent += 65536;
          }
        } catch (_) {}
        return true;
      };
      final r = reader();
      await expectLater(r.read(1000, 50), _fails(SubtitleException.noRange));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final then = sent;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(sent, then);
      expect(asked, hasLength(1));
      r.close();
    });

    test('tried again after a cut, then given up', () async {
      var failures = 1;
      before = (req) async {
        if (failures-- <= 0) return false;
        (await req.response.detachSocket(writeHeaders: false)).destroy();
        return true;
      };
      final r = reader();
      expect(await r.read(5, 5), film.sublist(5, 10));
      failures = 100;
      await expectLater(r.read(5, 5), _fails(SubtitleException.network));
      r.close();
    });

    test('closing ends the read in progress; a connection let go is opened again', () async {
      final r = reader(timeout: const Duration(seconds: 30));
      await r.read(0, 5);
      r.release();
      expect(await r.read(5, 5), film.sublist(5, 10));
      before = (_) => Completer<bool>().future;
      final pending = expectLater(r.read(0, 5), _fails(SubtitleException.network));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      r.close();
      await pending.timeout(const Duration(seconds: 2));
      await expectLater(r.read(0, 5), _fails(SubtitleException.network));
    });

    test('a file of this computer', () async {
      final r = RangeReader.open('test/fixtures/subs_ffmpeg.mkv');
      final whole = File('test/fixtures/subs_ffmpeg.mkv').readAsBytesSync();
      expect(await r.read(100, 20), whole.sublist(100, 120));
      expect((await SubtitleFile.open(r)).tracks, hasLength(2));
      r.close();
      await expectLater(RangeReader.open('/nulle/part.mkv').read(0, 5), _fails(SubtitleException.broken));
    });
  });
}
