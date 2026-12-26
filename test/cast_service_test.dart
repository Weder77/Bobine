import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:bobine/cast/cast_device.dart';
import 'package:bobine/cast/cast_keep_awake.dart';
import 'package:bobine/cast/cast_media.dart';
import 'package:bobine/cast/cast_service.dart';
import 'package:bobine/cast/cast_session.dart';
import 'package:bobine/cast/cast_subtitles.dart';
import 'package:bobine/cast/range_reader.dart';
import 'package:bobine/cast/relay.dart';
import 'package:bobine/cast/subtitle_text.dart';
import 'package:bobine/data/models.dart';
import 'package:bobine/player/player_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// A device that does what it is told, instantly.
class FakeSession implements CastSession {
  FakeSession(this.device);

  @override
  final CastDevice device;
  final loaded = <(CastMedia, Duration?)>[];
  final actions = <String>[];
  final _updates = StreamController<RemoteStatus>.broadcast();
  RemoteStatus next = RemoteStatus(state: RemoteState.playing);
  Object? failLoad;
  bool closed = false;

  @override
  InternetAddress? get localAddress => InternetAddress.loopbackIPv4;

  @override
  Stream<RemoteStatus> get updates => _updates.stream;

  void push(RemoteStatus s) => _updates.add(next = s);

  /// When set, the connection waits for it.
  Completer<void>? connectGate;

  @override
  Future<void> connect() async {
    actions.add('connect');
    await connectGate?.future;
  }

  @override
  List<String> contentTypesFor(String url, {required bool live}) =>
      types ?? [castContentType(url, live: live, protocol: device.protocol)];

  /// Types to offer instead of Bobine's guess, and those the TV refuses (714).
  List<String>? types;
  Set<String> refused = {};

  @override
  Future<void> load(CastMedia media, {Duration? start}) async {
    if (failLoad != null) throw failLoad!;
    if (refused.contains(media.contentType)) {
      loaded.add((media, start));
      throw CastException('La télé ne lit pas ce type de flux.', code: 714, detail: 'Illegal MIME-type');
    }
    loaded.add((media, start));
  }

  @override
  Future<void> play() async => actions.add('play');

  @override
  Future<void> pause() async => actions.add('pause');

  @override
  Future<void> seek(Duration position) async => actions.add('seek ${position.inSeconds}');

  @override
  Future<void> setVolume(double level) async => actions.add('volume $level');

  @override
  Future<void> stop() async => actions.add('stop');

  @override
  Future<RemoteStatus> poll() async => next;

  @override
  Future<void> close() async {
    closed = true;
    actions.add('close');
  }
}

/// A Chromecast: it also shows subtitles.
class FakeTextSession extends FakeSession implements CastTextSession {
  FakeTextSession(super.device);
  final shown = <int?>[];
  final scales = <double>[];
  bool refuseText = false;

  /// Refuses films sent with subtitles.
  bool refuseTracks = false;
  Future<void> Function()? onLoad;

  @override
  Future<void> load(CastMedia media, {Duration? start}) async {
    await onLoad?.call();
    actions.add('load');
    if (refuseTracks && media.textTracks.isNotEmpty) {
      loaded.add((media, start));
      throw CastException("La télé n'a pas pu lire ce flux.", detail: 'LOAD_FAILED');
    }
    await super.load(media, start: start);
  }

  @override
  Future<void> showText(int? id, {required double scale}) async {
    if (refuseText) throw CastException('non');
    shown.add(id);
    scales.add(scale);
  }
}

/// A film of `test/fixtures`, whose reading can be held or made to fail.
class FakeReader implements RangeReader {
  FakeReader(String name) : bytes = File('test/fixtures/$name').readAsBytesSync();
  final Uint8List bytes;
  int reads = 0;
  bool closed = false;

  /// Reads allowed before the others wait (null: all).
  int? allowed;
  String? failure;
  final _waiting = <Completer<void>>[];

  void go() {
    allowed = null;
    for (final w in _waiting) {
      if (!w.isCompleted) w.complete();
    }
  }

  @override
  Future<Uint8List> read(int offset, int length) async {
    if (closed) throw const SubtitleException(SubtitleException.network);
    if (allowed != null && reads >= allowed!) {
      final w = Completer<void>();
      _waiting.add(w);
      await w.future;
    }
    if (failure != null) throw SubtitleException(failure!);
    reads++;
    if (offset >= bytes.length) return Uint8List(0);
    return Uint8List.sublistView(bytes, offset, min(bytes.length, offset + length));
  }

  @override
  void release() {
    for (final w in _waiting) {
      if (!w.isCompleted) w.completeError(const SubtitleException(SubtitleException.network));
    }
    _waiting.clear();
  }

  @override
  void close() {
    closed = true;
    release();
  }
}

/// Fails as long as [failing] says so.
class FlakyReader extends FakeReader {
  FlakyReader(super.name, this.failing);
  final bool Function() failing;
  @override
  Future<Uint8List> read(int offset, int length) async {
    if (failing()) throw const SubtitleException(SubtitleException.network);
    return super.read(offset, length);
  }
}

/// A TV that takes its time to open a film, without telling which it is.
class _Opening extends FakeTextSession {
  _Opening(super.device, this.open);
  final Future<void> Function(String url) open;
  int loads = 0;
  @override
  Future<void> load(CastMedia media, {Duration? start}) async {
    if (++loads == 1) await open(media.url);
  }
}

const _tv = CastDevice(id: 'tv', name: 'Salon', protocol: CastProtocol.chromecast, host: '127.0.0.1', port: 8009);
const _dlna = CastDevice(id: 'lg', name: 'Chambre', protocol: CastProtocol.dlna, host: '127.0.0.1', port: 1400);

PlayItem _movie({String url = 'http://host:8080/movie/u/p/9.mkv', bool localFile = false}) => PlayItem(
  kind: ContentKind.movie,
  sourceId: 1,
  extId: '9',
  url: url,
  title: 'Le film',
  subtitle: '2024',
  image: 'http://img/p.jpg',
  userAgent: 'VLC/3.0',
  localFile: localFile,
);

PlayItem _channel() => const PlayItem(
  kind: ContentKind.live,
  sourceId: 1,
  extId: '7',
  url: 'http://host:8080/live/u/p/7.ts',
  title: '|FR| TF1 FHD',
);

Future<(int, Map<String, String>, List<int>)> _get(String url, {Map<String, String> headers = const {}}) async {
  final c = HttpClient();
  try {
    final req = await c.getUrl(Uri.parse(url));
    headers.forEach(req.headers.set);
    final res = await req.close();
    final body = await res.fold<List<int>>([], (a, b) => a..addAll(b));
    final h = <String, String>{};
    res.headers.forEach((k, v) => h[k] = v.join(','));
    return (res.statusCode, h, body);
  } finally {
    c.close(force: true);
  }
}

void main() {
  group('relay', () {
    late HttpServer upstream;
    late CastRelay relay;
    final seenAgents = <String>[];

    setUp(() async {
      seenAgents.clear();
      relay = CastRelay();
      upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      upstream.listen((req) async {
        final res = req.response;
        seenAgents.add(req.headers.value(HttpHeaders.userAgentHeader) ?? '');
        switch (req.uri.path) {
          case '/live.ts':
            if (req.headers.value(HttpHeaders.userAgentHeader) != 'VLC/3.0') {
              res.statusCode = 403;
              return res.close();
            }
            res.headers.contentType = ContentType('application', 'octet-stream');
            res.add(List.filled(188 * 4, 0x47));
            return res.close();
          case '/go.m3u8':
            return res.redirect(Uri.parse('/hls/index.m3u8'));
          case '/hls/index.m3u8':
            res.headers.contentType = ContentType('application', 'vnd.apple.mpegurl');
            res.write(
              '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXT-X-KEY:METHOD=AES-128,URI="key.bin"\n'
              '#EXTINF:4.0,\nseg1.ts\n#EXTINF:4.0,\nhttp://127.0.0.1:${upstream.port}/other/seg2.ts?t=a b\n',
            );
            return res.close();
          case '/hls/seg1.ts':
            res.add(utf8.encode('SEGMENT-1'));
            return res.close();
          case '/nohead.mkv':
            // A provider that refuses HEAD and calls everything "video/mp4".
            if (req.method == 'HEAD') {
              res.statusCode = 405;
              return res.close();
            }
            final data = List.generate(5000, (i) => i % 256);
            final range = parseByteRange(req.headers.value(HttpHeaders.rangeHeader), data.length);
            res.headers.contentType = ContentType('video', 'mp4');
            if (range != null) {
              res.statusCode = 206;
              res.headers.set(HttpHeaders.contentRangeHeader, 'bytes ${range.$1}-${range.$2}/5000');
              res.add(data.sublist(range.$1, range.$2 + 1));
            } else {
              res.add(data);
            }
            return res.close();
          case '/movie.mp4':
            final data = List.generate(1000, (i) => i % 256);
            final range = parseByteRange(req.headers.value(HttpHeaders.rangeHeader), data.length);
            res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
            res.headers.contentType = ContentType('video', 'mp4');
            if (range != null) {
              res.statusCode = 206;
              res.headers.set(HttpHeaders.contentRangeHeader, 'bytes ${range.$1}-${range.$2}/1000');
              res.add(data.sublist(range.$1, range.$2 + 1));
            } else {
              res.add(data);
            }
            return res.close();
        }
        res.statusCode = 404;
        await res.close();
      });
    });

    tearDown(() async {
      await relay.close();
      await upstream.close(force: true);
    });

    String up(String path) => 'http://127.0.0.1:${upstream.port}$path';

    test('streams with the source User-Agent, CORS and DLNA headers', () async {
      final link = await relay.publish(up('/live.ts'), host: InternetAddress.loopbackIPv4, userAgent: 'VLC/3.0');
      expect(link, matches(RegExp(r'^http://127\.0\.0\.1:\d+/c/[0-9a-f]{32}/m/live\.ts$')));
      final (status, headers, body) = await _get(link);
      expect(status, 200);
      expect(body.length, 188 * 4);
      expect(headers['access-control-allow-origin'], '*');
      expect(headers['transfermode.dlna.org'], 'Streaming');
      // The upstream type was generic: the relay names it from the extension.
      expect(headers['content-type'], 'video/mp2t');
      // Without the source's User-Agent the provider refuses.
      final plain = await relay.publish(up('/live.ts'), host: InternetAddress.loopbackIPv4);
      expect((await _get(plain)).$1, 403);
      expect(seenAgents.last, 'libmpv');
    });

    test('subtitles: made when the TV asks, for its own origin, and gone with the film', () async {
      var ready = false;
      final url = await relay.publishText(
        () async => ready ? 'WEBVTT\n\n00:01.000 --> 00:02.000\nÉté\n' : null,
        host: InternetAddress.loopbackIPv4,
      );
      expect(url, matches(RegExp(r'^http://127\.0\.0\.1:\d+/c/[0-9a-f]{32}/t/sous-titres\.vtt$')));
      expect((await _get(url)).$1, 404);
      ready = true;
      const origin = {'origin': 'https://www.gstatic.com'};
      final (code, headers, body) = await _get(url, headers: origin);
      expect(code, 200);
      expect(headers['content-type'], 'text/vtt; charset=utf-8');
      // Google asks for the origin itself, not "*", as soon as there are subtitles.
      expect(headers['access-control-allow-origin'], 'https://www.gstatic.com');
      expect(utf8.decode(body), contains('Été'));
      // The film is served to that origin too.
      final film = await relay.publish(up('/movie.mp4'), host: InternetAddress.loopbackIPv4);
      expect((await _get(film, headers: origin)).$2['access-control-allow-origin'], 'https://www.gstatic.com');
      relay.clear();
      expect((await _get(url)).$1, 404);
    });

    test('HLS: redirect followed, every address rewritten and served', () async {
      final link = await relay.publish(up('/go.m3u8'), host: InternetAddress.loopbackIPv4, userAgent: 'VLC/3.0');
      final (status, headers, body) = await _get(link);
      expect(status, 200);
      expect(headers['content-type'], 'application/vnd.apple.mpegurl');
      final lines = utf8.decode(body).split('\n');
      final origin = link.substring(0, link.indexOf('/c/'));
      final segments = lines.where((l) => l.isNotEmpty && !l.startsWith('#')).toList();
      expect(segments, hasLength(2));
      for (final s in segments) {
        expect(s, startsWith('$origin/c/'));
      }
      expect(segments.first, endsWith('/seg1.ts'));
      expect(lines.firstWhere((l) => l.startsWith('#EXT-X-KEY')), contains('URI="$origin/c/'));
      final seg = await _get(segments.first);
      expect(utf8.decode(seg.$3), 'SEGMENT-1');
      expect(seenAgents.where((a) => a == 'VLC/3.0').length, greaterThanOrEqualTo(2));
    });

    test('HLS: the TV never sees the provider addresses, and the token fetches nothing else', () async {
      final link = await relay.publish(up('/hls/index.m3u8'), host: InternetAddress.loopbackIPv4, userAgent: 'VLC/3.0');
      final body = utf8.decode((await _get(link)).$3);
      // Neither the provider's host and port nor any of its paths (where an
      // Xtream panel puts the login and password), in clear or encoded.
      expect(body, isNot(contains('${upstream.port}')));
      expect(body, isNot(contains('other')));
      final links = body.split('\n').where((l) => l.isNotEmpty && !l.startsWith('#')).toList();
      for (final l in links) {
        expect(Uri.parse(l).pathSegments[3], matches(RegExp(r'^[0-9a-z]{1,4}$')));
      }
      // The same address keeps its id when the playlist is read again.
      expect(utf8.decode((await _get(link)).$3), body);

      // Whoever knows the token (the TV tells it) asks for another address:
      // this computer, the router, a host only the VPN reaches.
      final token = Uri.parse(link).pathSegments[1];
      final origin = link.substring(0, link.indexOf('/c/'));
      final other = base64Url.encode(utf8.encode(up('/movie.mp4'))).replaceAll('=', '');
      for (final path in ['/c/$token/u/$other/x.mp4', '/c/$token/u/zz/x.ts', '/c/$token/u/-1/x.ts']) {
        expect((await _get('$origin$path')).$1, 404, reason: path);
      }
    });

    test('HEAD refused by the provider; the TV gets the type it was told', () async {
      final link = await relay.publish(
        up('/nohead.mkv'),
        host: InternetAddress.loopbackIPv4,
        contentType: 'video/x-mkv',
      );
      final c = HttpClient();
      final head = await (await c.headUrl(Uri.parse(link))).close();
      await head.drain<void>();
      expect(head.statusCode, 200);
      expect(head.headers.contentLength, 5000);
      expect(head.headers.value('accept-ranges'), 'bytes');
      expect(head.headers.value('content-type'), 'video/x-mkv');
      c.close(force: true);
      final (status, headers, body) = await _get(link, headers: {'Range': 'bytes=0-'});
      expect(status, 206);
      expect(headers['content-type'], 'video/x-mkv');
      expect(headers['content-range'], 'bytes 0-4999/5000');
      expect(body.length, 5000);
    });

    test('byte ranges reach the provider (seeking in films)', () async {
      final link = await relay.publish(up('/movie.mp4'), host: InternetAddress.loopbackIPv4);
      final (status, headers, body) = await _get(link, headers: {'Range': 'bytes=100-199'});
      expect(status, 206);
      expect(headers['content-range'], 'bytes 100-199/1000');
      expect(body, List.generate(100, (i) => (i + 100) % 256));
    });

    test('local files with ranges; unknown addresses are refused', () async {
      final dir = await Directory.systemTemp.createTemp('bobine_relay');
      final file = File('${dir.path}/Enregistrement TF1.ts');
      await file.writeAsBytes(List.generate(500, (i) => i % 256));
      final link = await relay.publish(file.path, host: InternetAddress.loopbackIPv4);
      expect(link, endsWith('/Enregistrement_TF1.ts'));
      final whole = await _get(link);
      expect(whole.$1, 200);
      expect(whole.$3.length, 500);
      expect(whole.$2['content-type'], 'video/mp2t');
      final part = await _get(link, headers: {'Range': 'bytes=-50'});
      expect(part.$1, 206);
      expect(part.$2['content-range'], 'bytes 450-499/500');
      expect(part.$3.length, 50);
      expect((await _get(link, headers: {'Range': 'bytes=900-'})).$1, 416);
      final origin = link.substring(0, link.indexOf('/c/'));
      expect((await _get('$origin/c/0000/m/x.ts')).$1, 404);
      // A file route cannot be used to fetch other addresses.
      final token = Uri.parse(link).pathSegments[1];
      expect((await _get('$origin/c/$token/u/0/x')).$1, 404);
      relay.clear();
      expect((await _get(link)).$1, 404);
      await dir.delete(recursive: true);
    });

    test('the provider connection ends when the TV stops reading', () async {
      // A provider sending a live stream forever (raw socket: it sees the hang-up).
      final provider = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final providerClosed = Completer<void>();
      provider.listen((sock) async {
        var closed = false;
        sock.listen(
          (_) {},
          onDone: () {
            closed = true;
            if (!providerClosed.isCompleted) providerClosed.complete();
          },
          onError: (Object _) => closed = true,
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        sock.write('HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nConnection: close\r\n\r\n');
        for (var i = 0; i < 4000 && !closed; i++) {
          sock.add(List.filled(188 * 20, 0x47));
          try {
            await sock.flush();
          } catch (_) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 2));
        }
        sock.destroy();
      });
      final link = await relay.publish(
        'http://127.0.0.1:${provider.port}/live/u/p/1.ts',
        host: InternetAddress.loopbackIPv4,
      );
      final tv = await Socket.connect(InternetAddress.loopbackIPv4, Uri.parse(link).port);
      tv.write('GET ${Uri.parse(link).path} HTTP/1.1\r\nHost: x\r\n\r\n');
      final head = StringBuffer();
      var got = 0;
      final enough = Completer<void>();
      tv.listen((chunk) {
        if (!head.toString().contains('\r\n\r\n') && head.length < 4000) {
          head.write(latin1.decode(chunk.take(400).toList(), allowInvalid: true));
        }
        got += chunk.length;
        if (got > 60000 && !enough.isCompleted) enough.complete();
      }, onError: (Object _) {});
      await enough.future.timeout(const Duration(seconds: 10));
      expect(head.toString(), startsWith('HTTP/1.1 200'));
      expect(head.toString().toLowerCase(), contains('content-type: video/mp2t'));
      tv.destroy();
      await providerClosed.future.timeout(const Duration(seconds: 10));
      await provider.close();
    });

    test('byte range header', () {
      expect(parseByteRange(null, 100), isNull);
      expect(parseByteRange('bytes=0-', 100), (0, 99));
      expect(parseByteRange('bytes=10-20', 100), (10, 20));
      expect(parseByteRange('bytes=90-500', 100), (90, 99));
      expect(parseByteRange('bytes=-10', 100), (90, 99));
      expect(parseByteRange('bytes=100-', 100), badRange);
      expect(parseByteRange('items=1-2', 100), isNull);
    });

    test('playlist rewriting keeps tags and resolves relative addresses', () {
      final out = rewritePlaylist(
        '#EXTM3U\n#EXT-X-MAP:URI="init.mp4"\n\n#EXTINF:2,\n../a/1.ts\n',
        Uri.parse('http://h/x/y/index.m3u8'),
        (u) => 'R[$u]',
      );
      expect(out, '#EXTM3U\n#EXT-X-MAP:URI="R[http://h/x/y/init.mp4]"\n\n#EXTINF:2,\nR[http://h/x/a/1.ts]\n');
    });
  });

  group('CastService', () {
    late FakeSession session;
    late CastService cast;

    setUp(() {
      cast = CastService(
        sessionFactory: (d) => session = FakeSession(d),
        describe: (item) => (item.isLive ? 'TF1' : item.title, item.isLive ? 'Le journal' : item.subtitle),
        browsers: [
          (t, add) async {
            add(_dlna);
            await Future<void>.delayed(const Duration(milliseconds: 10));
            add(_tv);
          },
        ],
      );
    });

    test('a TV that never asks the relay for the stream: firewall hint', () async {
      final stuck = CastService(
        loadTimeout: const Duration(milliseconds: 600),
        sessionFactory: (d) => session = FakeSession(d)..next = RemoteStatus(state: RemoteState.loading),
      );
      await stuck.start(_dlna, _movie(url: 'http://127.0.0.1:9/series/u/p/1.mkv'));
      await Future<void>.delayed(const Duration(milliseconds: 2200));
      expect(stuck.error, contains('pare-feu'));
      // Once the TV reached the relay, the failure is about the stream itself.
      await stuck.retry();
      final link = session.loaded.single.$1.url;
      expect((await _get(link)).$1, greaterThanOrEqualTo(400));
      await Future<void>.delayed(const Duration(milliseconds: 2200));
      expect(stuck.error, "La télé n'arrive pas à lire ce flux.");
      await stuck.stop();
    });

    test('a type refused with 714 is offered again under its other spellings', () async {
      final picky = CastService(
        sessionFactory: (d) => session = FakeSession(d)
          ..types = ['video/x-matroska', 'video/x-mkv']
          ..refused = {'video/x-matroska'},
      );
      await picky.start(_dlna, _movie());
      expect(session.loaded.map((l) => l.$1.contentType), ['video/x-matroska', 'video/x-mkv']);
      // Each try gets its own relay address served with its type.
      expect(session.loaded.first.$1.url, isNot(session.loaded.last.$1.url));
      expect(picky.error, isNull);
      await picky.stop();

      final none = CastService(
        sessionFactory: (d) => session = FakeSession(d)
          ..types = ['video/x-matroska', 'video/x-mkv']
          ..refused = {'video/x-matroska', 'video/x-mkv'},
      );
      await none.start(_dlna, _movie());
      expect(none.error, 'La télé ne lit pas ce type de flux.');
      await none.stop();
    });

    test('the computer is kept awake while the TV plays, and let sleep after', () async {
      final calls = <bool>[];
      final awake = CastKeepAwake(cast, localPlaying: () => false, toggle: (on) async => calls.add(on));
      addTearDown(awake.dispose);
      await cast.start(_tv, _movie());
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(awake.on, isTrue);
      expect(calls, [true]);
      await cast.stop();
      expect(awake.on, isFalse);
      expect(calls, [true, false]);
    });

    test('search lists the devices by name', () async {
      await cast.scan();
      expect(cast.devices.value.map((d) => d.name), ['Chambre', 'Salon']);
      expect(cast.scanning.value, isFalse);
    });

    test('a film goes through the relay, from where it was, with clean titles', () async {
      await cast.start(_tv, _movie(), start: const Duration(minutes: 12));
      expect(cast.active, isTrue);
      expect(session.actions.first, 'connect');
      final (media, start) = session.loaded.single;
      expect(media.url, matches(RegExp(r'^http://127\.0\.0\.1:\d+/c/[0-9a-f]{32}/m/9\.mkv$')));
      expect(media.contentType, 'video/mp4');
      expect(media.live, isFalse);
      expect(media.title, 'Le film');
      expect(start, const Duration(minutes: 12));
      expect(cast.viaRelay, isTrue);
    });

    test('direct mode gives the provider address; Xtream live in HLS for Chromecast', () async {
      cast
        ..setDirect(_tv, true)
        ..setDirect(_dlna, true);
      await cast.start(_tv, _channel());
      final (media, start) = session.loaded.single;
      expect(media.url, 'http://host:8080/live/u/p/7.m3u8');
      expect(media.contentType, 'application/x-mpegURL');
      expect(media.live, isTrue);
      expect(media.title, 'TF1');
      expect(media.subtitle, 'Le journal');
      expect(start, isNull);
      // A DLNA TV gets the stream as it is.
      await cast.start(_dlna, _channel());
      expect(session.loaded.single.$1.url, 'http://host:8080/live/u/p/7.ts');
      expect(session.loaded.single.$1.contentType, 'video/mp2t');
    });

    test('direct mode is chosen for one TV, not for the next one', () async {
      // The relay did not work with this TV: the user sends it the address.
      await cast.start(_tv, _movie());
      expect(cast.viaRelay, isTrue);
      await cast.retry(viaRelay: false);
      expect(cast.viaRelay, isFalse);
      expect(session.loaded.single.$1.url, 'http://host:8080/movie/u/p/9.mkv');
      // The next film on the same TV goes the same way…
      await cast.load(_movie(url: 'http://host:8080/movie/u/p/10.mkv'));
      expect(session.loaded.last.$1.url, 'http://host:8080/movie/u/p/10.mkv');

      // … but another TV has not been trusted with the identifiers.
      await cast.start(_dlna, _movie());
      expect(cast.viaRelay, isTrue);
      expect(session.loaded.single.$1.url, isNot(contains('/u/p/')));
      expect(session.loaded.single.$1.url, contains('/c/'));

      // Back on the first one, then through this computer again.
      await cast.start(_tv, _movie());
      expect(cast.viaRelay, isFalse);
      await cast.retry(viaRelay: true);
      expect(cast.viaRelay, isTrue);
      expect(cast.relayFor(_tv), isTrue);
    });

    test('what direct mode would hand to the TV', () {
      bool reveals(String url) => CastService.directRevealsCredentials(_movie(url: url));
      expect(reveals('http://host:8080/movie/jean/s3cret/9.mkv'), isTrue);
      expect(reveals('http://host:8080/live/jean/s3cret/7.ts'), isTrue);
      expect(reveals('https://cdn.example/film.mp4?token=abc123'), isTrue);
      // Nothing to protect: a public address, a file of this computer.
      expect(reveals('https://cdn.example/chaine/index.m3u8'), isFalse);
      expect(reveals(r'C:\Videos\Bobine\film.ts'), isFalse);
    });

    test('recordings always go through the relay', () async {
      cast.setDirect(_dlna, true);
      await cast.start(_dlna, _movie(url: r'C:\Videos\Bobine\film.ts', localFile: true));
      expect(session.loaded.single.$1.url, contains('/c/'));
      expect(cast.viaRelay, isTrue);
    });

    test('a file named by a playlist is not sent to the TV', () async {
      await cast.start(_dlna, _movie(url: r'C:\Users\moi\bobine.db'));
      expect(session.loaded, isEmpty);
      expect(cast.error, PlayerService.refusedMessage);
    });

    test('controls, position between updates, and stop', () async {
      await cast.start(_tv, _movie());
      session.push(
        RemoteStatus(
          state: RemoteState.playing,
          position: const Duration(seconds: 100),
          duration: const Duration(minutes: 90),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      expect(cast.playing, isTrue);
      expect(cast.position.inMilliseconds, greaterThanOrEqualTo(100000));
      await cast.seekBy(const Duration(seconds: 30));
      expect(session.actions.last, startsWith('seek 13'));
      // The TV still reports the old position just after a seek: ignored.
      session.push(
        RemoteStatus(
          state: RemoteState.playing,
          position: const Duration(seconds: 101),
          duration: const Duration(minutes: 90),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(cast.position.inSeconds, greaterThanOrEqualTo(130));
      await cast.pause();
      expect(session.actions.last, 'pause');
      expect(cast.playing, isFalse);
      cast.setVolume(0.3);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(session.actions.last, 'volume 0.3');
      final at = await cast.stop();
      expect(at!.inSeconds, greaterThanOrEqualTo(130));
      expect(cast.active, isFalse);
      expect(cast.item.value, isNull);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(session.actions.sublist(session.actions.length - 2), ['stop', 'close']);
    });

    test('end of a film is counted once; a refused stream shows an error and retries', () async {
      await cast.start(_tv, _movie());
      session.push(RemoteStatus(state: RemoteState.ended, duration: const Duration(minutes: 90)));
      session.push(RemoteStatus(state: RemoteState.ended, duration: const Duration(minutes: 90)));
      await Future<void>.delayed(Duration.zero);
      expect(cast.endedCount, 1);

      final failing = CastService(
        sessionFactory: (d) => session = FakeSession(d)..failLoad = CastException("La télé n'a pas pu lire ce flux."),
      );
      await failing.start(_tv, _movie());
      expect(failing.error, "La télé n'a pas pu lire ce flux.");
      expect(failing.active, isTrue);
      expect(failing.viaRelay, isTrue);
      await failing.retry(viaRelay: false);
      expect(failing.relayFor(_tv), isFalse);
      expect(failing.viaRelay, isFalse);
      expect(session.actions.first, 'connect');
    });

    test('stopping before the TV started gives back where the film was, not zero', () async {
      final slow = CastService(
        sessionFactory: (d) => session = FakeSession(d)..next = RemoteStatus(state: RemoteState.loading),
      );
      await slow.start(_tv, _movie(), start: const Duration(minutes: 45));
      // The TV reports position 0 while it loads (or after refusing the stream).
      session.push(RemoteStatus(state: RemoteState.loading));
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(slow.position, Duration.zero);
      expect(await slow.stop(), const Duration(minutes: 45));

      // Once it played, the TV's own position counts, even an earlier one.
      await slow.start(_tv, _movie(), start: const Duration(minutes: 45));
      session.push(RemoteStatus(state: RemoteState.paused, position: const Duration(minutes: 45)));
      session.push(RemoteStatus(state: RemoteState.playing, position: const Duration(minutes: 45)));
      session.push(RemoteStatus(state: RemoteState.paused, position: const Duration(minutes: 12)));
      await Future<void>.delayed(Duration.zero);
      expect(await slow.stop(), const Duration(minutes: 12));

      // A film sent from its beginning to a TV that never started: no position.
      await slow.start(_tv, _movie());
      expect(await slow.stop(), isNull);
    });

    test('zapping while the TV connects: the last channel asked is the one played', () async {
      final gate = Completer<void>();
      final zapping = CastService(sessionFactory: (d) => session = FakeSession(d)..connectGate = gate);
      addTearDown(zapping.stop);
      final starting = zapping.start(_tv, _channel());
      await Future<void>.delayed(Duration.zero);
      await zapping.load(_movie());
      expect(zapping.error, isNull);
      expect(zapping.item.value!.extId, '9');
      gate.complete();
      await starting;
      expect(session.loaded, hasLength(1));
      expect(session.loaded.single.$1.title, 'Le film');
      expect(zapping.error, isNull);
    });

    test('another device announced under the name of the TV takes nothing from it', () async {
      const impostor = CastDevice(
        id: 'tv',
        name: 'Salon',
        protocol: CastProtocol.chromecast,
        host: '10.6.6.6',
        port: 8009,
      );
      final scan = CastService(
        sessionFactory: (d) => session = FakeSession(d),
        browsers: [
          (t, add) async {
            add(_tv);
            add(impostor);
          },
        ],
      );
      await scan.scan();
      expect(scan.devices.value.single.host, '127.0.0.1');
      // Direct mode chosen for the TV is not the impostor's.
      scan.setDirect(_tv, true);
      expect(scan.relayFor(_tv), isFalse);
      expect(scan.relayFor(impostor), isTrue);
    });

    test('zapping loads the new channel on the same connection', () async {
      await cast.start(_tv, _channel());
      final first = session;
      await cast.load(_movie());
      expect(identical(first, session), isTrue);
      expect(session.loaded, hasLength(2));
      expect(cast.item.value!.extId, '9');
    });
  });

  group('subtitles on the TV', () {
    late FakeTextSession session;
    late CastService cast;
    late Map<String, FakeReader> readers;
    late bool spare;
    late String languages;
    var fixture = 'subs_mkvmerge.mkv';
    int? allowed;

    // Tracks of subs_mkvmerge.mkv: 0 pictures, 1 French, 2 English.
    const fr = 1, en = 2;
    final frWhole = CastSubtitles.wholeId(fr), enWhole = CastSubtitles.wholeId(en);

    setUp(() {
      readers = {};
      spare = true;
      languages = '';
      fixture = 'subs_mkvmerge.mkv';
      allowed = null;
      cast = CastService(
        sessionFactory: (d) => session = FakeTextSession(d),
        spareConnection: (_) => spare,
        subtitleLanguages: () => languages,
        subtitleScale: () => 1.35,
        readerFor: (it) => readers[it.url] = FakeReader(fixture)..allowed = allowed,
      );
      addTearDown(cast.stop);
    });

    FakeReader reader([String url = 'http://host:8080/movie/u/p/9.mkv']) => readers[url]!;
    Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 40));
    Future<void> playing() async {
      session.push(RemoteStatus(state: RemoteState.playing, position: const Duration(seconds: 5)));
      await settle();
    }

    test('the film starts at once; its subtitles follow when they are read', () async {
      allowed = 4; // the header, the index, a few lines
      await cast.start(_tv, _movie(), subtitle: const SubtitlePick(fr, language: 'fr'));
      final media = session.loaded.single.$1;
      expect(media.activeText, isNull);
      expect(media.textScale, 1.35);
      // Text tracks only, each for the next minutes and for the whole film.
      expect(media.textTracks.map((t) => (t.id, t.name, t.language)), [
        (3, 'Français', 'fr'),
        (4, 'Français', 'fr'),
        (5, 'Anglais', 'en'),
        (6, 'Anglais', 'en'),
      ]);
      await playing();
      expect(session.shown, isEmpty);
      expect(cast.subtitles!.progress, inExclusiveRange(0, 1));
      expect((await _get(media.textTracks[1].url)).$1, 404);

      reader().go();
      await settle();
      expect(session.shown, [frWhole]);
      expect(session.scales, [1.35]);
      expect(cast.subtitles!.progress, isNull);
      final (code, _, body) = await _get(media.textTracks[1].url);
      expect(code, 200);
      expect(utf8.decode(body), allOf(startsWith('WEBVTT'), contains('Dernière réplique')));
      expect(session.loaded, hasLength(1));
    });

    test('read before the TV plays: shown when it does, not before', () async {
      await cast.start(_tv, _movie(), subtitle: const SubtitlePick(fr));
      await settle();
      expect(session.shown, isEmpty);
      await playing();
      expect(session.shown, [frWhole]);
    });

    test('a single connection: read first, then the film starts with them', () async {
      spare = false;
      allowed = 6;
      final started = cast.start(_tv, _movie(), subtitle: const SubtitlePick(fr));
      await settle();
      expect(session.loaded, isEmpty);
      expect(cast.waitingForSubtitles, isTrue);
      expect(cast.loading, isTrue);
      reader().go();
      await started;
      expect(cast.waitingForSubtitles, isFalse);
      expect(session.loaded.single.$1.activeText, frWhole);
      await playing();
      expect(session.shown, isEmpty);
    });

    test('a single connection: the film can start without waiting', () async {
      spare = false;
      allowed = 6;
      final started = cast.start(_tv, _movie(), subtitle: const SubtitlePick(fr));
      await settle();
      cast.skipSubtitles();
      await started;
      expect(session.loaded.single.$1.activeText, isNull);
      expect(cast.subtitles!.chosen, isNull);
      final reads = reader().reads;
      await playing();
      expect(reader().reads, reads);
      expect(session.shown, isEmpty);
    });

    test('a single connection: another language takes the film back where it was', () async {
      spare = false;
      await cast.start(_tv, _movie(), subtitle: const SubtitlePick(fr));
      session.push(RemoteStatus(state: RemoteState.paused, position: const Duration(minutes: 3)));
      await settle();
      await cast.selectSubtitle(en);
      expect(session.actions, ['connect', 'load', 'stop', 'load']);
      final (media, start) = session.loaded.last;
      expect(start, const Duration(minutes: 3));
      expect(media.activeText, enWhole);
      // Read once: the first language comes back without a cut.
      session.push(RemoteStatus(state: RemoteState.playing, position: const Duration(minutes: 3)));
      await cast.selectSubtitle(fr);
      expect(session.loaded, hasLength(2));
      expect(session.shown.last, frWhole);
    });

    test('off, on again and another language, without sending the film again', () async {
      await cast.start(_tv, _movie(), subtitle: const SubtitlePick(fr));
      await playing();
      final reads = reader().reads;
      await cast.selectSubtitle(null);
      await cast.selectSubtitle(fr);
      expect(reader().reads, reads);
      await cast.selectSubtitle(en);
      await settle();
      expect(session.shown, [frWhole, null, frWhole, null, enWhole]);
      expect(session.loaded, hasLength(1));
      cast.subtitleScaleChanged();
      await settle();
      expect(session.shown.last, enWhole);
      expect(session.shown, hasLength(6));
    });

    test('pictures: said, and the film plays', () async {
      await cast.start(_tv, _movie(), subtitle: const SubtitlePick(0));
      expect(session.loaded.single.$1.activeText, isNull);
      expect(cast.subtitles!.notice, SubtitleException.image);
      expect(cast.error, isNull);
      // Another choice takes the message away.
      await cast.selectSubtitle(fr);
      expect(cast.subtitles!.notice, isNull);
    });

    test('unreadable subtitles: said, and the film plays', () async {
      fixture = 'subs_noindex.mkv';
      await cast.start(_tv, _movie(), subtitle: const SubtitlePick(0));
      await settle();
      expect(session.loaded, hasLength(1));
      expect(cast.subtitles!.notice, SubtitleException.noIndex);
      expect(cast.error, isNull);

      // A provider that refuses pieces of a film, with a single connection.
      spare = false;
      fixture = 'subs_mkvmerge.mkv';
      final other = _movie(url: 'http://host:8080/movie/u/p/10.mkv');
      cast = CastService(
        sessionFactory: (d) => session = FakeTextSession(d),
        spareConnection: (_) => false,
        readerFor: (_) => FakeReader(fixture)..failure = SubtitleException.noRange,
      );
      await cast.start(_tv, other, subtitle: const SubtitlePick(fr));
      expect(session.loaded, hasLength(1));
      expect(session.loaded.single.$1.textTracks, isEmpty);
      expect(cast.subtitles!.notice, SubtitleException.noRange);
      expect(cast.error, isNull);
    });

    test('the TV refuses the film with subtitles: sent again without', () async {
      cast = CastService(
        sessionFactory: (d) => session = FakeTextSession(d)..refuseTracks = true,
        readerFor: (_) => FakeReader(fixture),
      );
      await cast.start(_tv, _movie(), subtitle: const SubtitlePick(fr));
      expect(session.loaded.map((l) => l.$1.textTracks.length), [4, 0]);
      expect(cast.error, isNull);
      expect(cast.subtitles!.notice, SubtitleException.refused);
    });

    test('the TV refuses to show them: said, the film goes on', () async {
      await cast.start(_tv, _movie(), subtitle: const SubtitlePick(fr));
      session.refuseText = true;
      await playing();
      expect(cast.subtitles!.notice, SubtitleException.refused);
      expect(cast.error, isNull);
    });

    test('another film, or the end of the cast: the reading stops', () async {
      allowed = 5;
      await cast.start(_tv, _movie(), subtitle: const SubtitlePick(fr));
      await playing();
      final first = reader();
      const next = 'http://host:8080/movie/u/p/10.mkv';
      allowed = null;
      await cast.load(_movie(url: next));
      expect(first.closed, isTrue);
      final reads = first.reads;
      first.go();
      await settle();
      expect(first.reads, reads);
      // The same language, in the next episode.
      await playing();
      expect(cast.subtitles!.url, next);
      expect(cast.subtitles!.chosen, fr);
      expect(session.shown, [frWhole]);

      await cast.stop();
      expect(readers[next]!.closed, isTrue);
      expect(cast.subtitles, isNull);
    });

    test('another language while the film waits: it starts once, with that one', () async {
      spare = false;
      allowed = 6;
      final started = cast.start(_tv, _movie(), start: const Duration(minutes: 2), subtitle: const SubtitlePick(fr));
      await settle();
      reader().allowed = null;
      await cast.selectSubtitle(en);
      await started;
      await settle();
      final (media, start) = session.loaded.single;
      expect(media.activeText, enWhole);
      expect(start, const Duration(minutes: 2));

      // Turned off instead: the film starts without waiting.
      await cast.stop();
      final again = cast.start(_tv, _movie(), subtitle: const SubtitlePick(fr));
      await settle();
      await cast.selectSubtitle(null);
      await again;
      expect(session.loaded.single.$1.activeText, isNull);
    });

    test('an address refused while the film waits: the error, and nothing to skip', () async {
      spare = false;
      allowed = 6;
      final started = cast.start(_tv, _movie(), subtitle: const SubtitlePick(fr));
      await settle();
      await cast.load(_movie(url: 'smb://nas/film.mkv'));
      await started;
      expect(cast.error, isNotNull);
      expect(cast.waitingForSubtitles, isFalse);
      expect(session.loaded, isEmpty);
    });

    test('zapping while the film waits for its subtitles: the last one plays', () async {
      spare = false;
      allowed = 6;
      final started = cast.start(_tv, _movie(), subtitle: const SubtitlePick(fr));
      await settle();
      await cast.load(_channel());
      await started;
      expect(session.loaded.single.$1.url, contains('7.m3u8'));
      expect(cast.waitingForSubtitles, isFalse);
      expect(cast.subtitles, isNull);
      expect(reader().closed, isTrue);
    });

    test('while the film waits, what the TV says is about the one before', () async {
      spare = false;
      await cast.start(_tv, _movie(), subtitle: const SubtitlePick(fr));
      session.push(
        RemoteStatus(
          state: RemoteState.playing,
          position: const Duration(minutes: 45),
          duration: const Duration(minutes: 90),
        ),
      );
      await settle();
      allowed = 6;
      const next = 'http://host:8080/movie/u/p/10.mkv';
      final loading = cast.load(_movie(url: next), start: const Duration(minutes: 2));
      await settle();
      expect(cast.waitingForSubtitles, isTrue);
      RemoteStatus failed(String why) => RemoteStatus(
        state: RemoteState.error,
        position: const Duration(minutes: 45),
        duration: const Duration(minutes: 90),
        error: why,
      );
      // The player of the TV left, or gave up the film before: opened again.
      session.push(failed('La diffusion a été arrêtée sur la télé.'));
      await settle();
      expect(cast.error, isNull);
      expect(cast.position, const Duration(minutes: 2));
      // The buttons of the player have nothing to act on.
      await cast.togglePlay();
      await cast.seekTo(const Duration(minutes: 50));
      expect(cast.playing, isFalse);
      expect(cast.position, const Duration(minutes: 2));
      expect(session.actions, isNot(contains('play')));
      // The connection itself: said, and the place in the new film kept.
      session.push(failed('Connexion perdue avec la télé.'));
      await settle();
      expect(cast.error, contains('Connexion perdue'));
      expect(cast.position, const Duration(minutes: 2));
      expect(cast.duration, isNull);
      reader(next).go();
      await loading;
    });

    test('played from here just before the TV starts: its subtitles still show', () async {
      await cast.start(_tv, _movie(), subtitle: const SubtitlePick(fr));
      await settle();
      await cast.play();
      await playing();
      expect(session.shown, [frWhole]);
    });

    test('a single connection: a paused film stays paused in the other language', () async {
      spare = false;
      await cast.start(_tv, _movie(), subtitle: const SubtitlePick(fr));
      expect(session.loaded.single.$1.paused, isFalse);
      await playing();
      session.push(RemoteStatus(state: RemoteState.paused, position: const Duration(minutes: 3)));
      await settle();
      await cast.selectSubtitle(en);
      expect(session.loaded.last.$1.paused, isTrue);
      expect(session.loaded.last.$2, const Duration(minutes: 3));
    });

    test('nothing was shown here: nothing for this film, the usual choice for the next', () async {
      languages = 'fr';
      await cast.start(_tv, _movie(), subtitle: const SubtitleOff(asked: false));
      expect(cast.subtitles!.chosen, isNull);
      await cast.retry();
      expect(cast.subtitles!.chosen, isNull);
      await cast.load(_movie(url: 'http://host:8080/movie/u/p/10.mkv'));
      expect(cast.subtitles!.chosen, fr);
    });

    test('tracks that could not be read are read again, the film at the same place', () async {
      var fail = true;
      cast = CastService(
        sessionFactory: (d) => session = FakeTextSession(d),
        readerFor: (_) => FlakyReader(fixture, () => fail),
      );
      await cast.start(_tv, _movie(), subtitle: const SubtitlePick(fr));
      expect(cast.subtitles!.problem, SubtitleException.network);
      expect(session.loaded.single.$1.textTracks, isEmpty);
      session.push(RemoteStatus(state: RemoteState.playing, position: const Duration(minutes: 3)));
      await settle();
      fail = false;
      await cast.reopenSubtitles();
      expect(cast.subtitles!.problem, isNull);
      expect(cast.subtitles!.notice, isNull);
      expect(session.loaded.last.$1.textTracks, hasLength(4));
      expect(session.loaded.last.$2!.inMinutes, 3);
      await playing();
      expect(session.shown, [frWhole]);
    });

    test('a single connection: a film the TV is still opening lets go of the provider', () async {
      final film = File('test/fixtures/subs_mkvmerge.mkv').readAsBytesSync();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final open = <int>[];
      server.listen((req) async {
        final res = req.response;
        final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(req.headers.value('range') ?? '');
        try {
          if (m == null) {
            // The film itself, for the TV: it never ends.
            res.bufferOutput = false;
            await res.addStream(Stream.periodic(const Duration(milliseconds: 5), (_) => List.filled(1000, 0)));
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 15));
          open.add(server.connectionsInfo().total);
          final from = int.parse(m[1]!), to = min(int.parse(m[2]!), film.length - 1);
          res
            ..statusCode = 206
            ..headers.set('content-range', 'bytes $from-$to/${film.length}')
            ..contentLength = to - from + 1
            ..add(film.sublist(from, to + 1));
          await res.close();
        } catch (_) {}
      });
      final tv = HttpClient();
      addTearDown(() => tv.close(force: true));
      var received = 0;
      final never = Completer<void>();
      late _Opening opening;
      cast = CastService(
        sessionFactory: (d) => opening = _Opening(d, (url) async {
          final res = await (await tv.getUrl(Uri.parse(url))).close();
          res.listen((b) => received += b.length, onError: (Object _) {});
          await never.future;
        }),
        spareConnection: (_) => false,
      );
      String url(int n) => 'http://127.0.0.1:${server.port}/movie/u/p/$n.mkv';
      unawaited(cast.start(_tv, _movie(url: url(1)), subtitle: const SubtitlePick(fr)));
      for (var i = 0; i < 100 && received == 0; i++) {
        await settle();
      }
      expect(received, greaterThan(0));
      open.clear();
      // Zapped while the TV opens the first: it has no session to stop yet.
      unawaited(cast.load(_movie(url: url(2))));
      for (var i = 0; i < 100 && opening.loads < 2; i++) {
        await settle();
      }
      expect(opening.loads, 2);
      expect(open.length, greaterThan(5));
      expect(open.skip(2), everyElement(1));
      never.complete();
    });

    test('a real provider with a single connection: Bobine has let go of it when the TV starts', () async {
      final film = File('test/fixtures/subs_mkvmerge.mkv').readAsBytesSync();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var requests = 0, most = 0;
      server.listen((req) async {
        requests++;
        most = max(most, server.connectionsInfo().total);
        final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(req.headers.value('range') ?? '')!;
        final from = int.parse(m[1]!), to = min(int.parse(m[2]!), film.length - 1);
        req.response
          ..statusCode = 206
          ..headers.set('content-range', 'bytes $from-$to/${film.length}')
          ..contentLength = to - from + 1
          ..add(film.sublist(from, to + 1));
        await req.response.close();
      });
      final left = <int>[];
      cast = CastService(
        sessionFactory: (d) => session = FakeTextSession(d)
          ..onLoad = () async {
            await settle();
            left.add(server.connectionsInfo().total);
          },
        spareConnection: (_) => false,
      );
      final movie = _movie(url: 'http://127.0.0.1:${server.port}/movie/u/p/9.mkv');
      await cast.start(_tv, movie, subtitle: const SubtitlePick(fr));
      expect(session.loaded.single.$1.activeText, frWhole);
      await playing();
      await cast.selectSubtitle(en);
      expect(session.loaded.last.$1.activeText, enWhole);
      expect(requests, greaterThan(2));
      expect(most, 1);
      expect(left, [0, 0]);
    });

    test('by default: the preferred language, else the default track', () async {
      languages = 'de, eng';
      await cast.start(_tv, _movie());
      expect(cast.subtitles!.chosen, en);
      await cast.stop();
      languages = '';
      fixture = 'subs_ffmpeg.mkv'; // English is marked as default
      await cast.start(_tv, _movie());
      expect(cast.subtitles!.chosen, 1);
      await cast.stop();
      // Turned off here: off there, and for the next film.
      await cast.start(_tv, _movie(), subtitle: const SubtitleOff());
      await cast.load(_movie(url: 'http://host:8080/movie/u/p/11.mkv'));
      expect(cast.subtitles!.chosen, isNull);
      expect(cast.subtitles!.tracks, hasLength(2));
    });

    test('trying again keeps the choice and what is read', () async {
      spare = false;
      await cast.start(_tv, _movie(), subtitle: const SubtitlePick(en, language: 'en'));
      final reads = reader().reads;
      await cast.retry();
      expect(reader().reads, reads);
      expect(session.loaded.single.$1.activeText, enWhole);
    });

    test('nothing is read for a channel, a DLNA TV or in direct mode', () async {
      await cast.start(_tv, _channel());
      expect(cast.subtitles, isNull);
      cast.setDirect(_tv, true);
      await cast.start(_tv, _movie());
      expect(cast.subtitles, isNull);
      expect(session.loaded.single.$1.textTracks, isEmpty);
      final dlna = CastService(sessionFactory: FakeSession.new, readerFor: (_) => fail('read'));
      await dlna.start(_dlna, _movie());
      expect(dlna.subtitles, isNull);
      expect(readers, isEmpty);
    });
  });
}
