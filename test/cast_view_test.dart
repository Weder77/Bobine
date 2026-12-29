import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:bobine/cast/cast_device.dart';
import 'package:bobine/cast/cast_service.dart';
import 'package:bobine/cast/cast_session.dart';
import 'package:bobine/cast/cast_subtitles.dart';
import 'package:bobine/cast/range_reader.dart';
import 'package:bobine/cast/subtitle_text.dart';
import 'package:bobine/core/language.dart';
import 'package:bobine/data/models.dart';
import 'package:bobine/player/cast_view.dart';
import 'package:bobine/player/player_service.dart';
import 'package:bobine/player/player_widgets.dart';
import 'package:bobine/player/seek_preview.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' show SubtitleTrack;

/// A TV that refuses whatever it is sent.
class RefusingTv implements CastSession {
  RefusingTv(this.device);

  @override
  final CastDevice device;
  final loaded = <CastMedia>[];

  @override
  InternetAddress? get localAddress => InternetAddress.loopbackIPv4;
  @override
  Stream<RemoteStatus> get updates => const Stream.empty();
  @override
  Future<void> connect() async {}
  @override
  List<String> contentTypesFor(String url, {required bool live}) => ['video/x-matroska'];
  @override
  Future<void> load(CastMedia media, {Duration? start}) async {
    loaded.add(media);
    throw CastException("La télé n'a pas pu lire ce flux.");
  }

  @override
  Future<void> play() async {}
  @override
  Future<void> pause() async {}
  @override
  Future<void> seek(Duration position) async {}
  @override
  Future<void> setVolume(double level) async {}
  @override
  Future<void> stop() async {}
  @override
  Future<RemoteStatus> poll() async => RemoteStatus();
  @override
  Future<void> close() async {}
}

/// A DLNA TV that plays whatever it is sent: it takes a film, not subtitles.
class PlainTv extends RefusingTv {
  PlainTv(super.device);
  @override
  Future<void> load(CastMedia media, {Duration? start}) async => loaded.add(media);
  @override
  Future<RemoteStatus> poll() async => RemoteStatus(state: RemoteState.playing);
}

/// A Chromecast that plays whatever it is sent.
class PlayingTv implements CastSession, CastTextSession {
  PlayingTv(this.device);
  @override
  final CastDevice device;
  final _updates = StreamController<RemoteStatus>.broadcast();
  final shown = <int?>[];
  int loads = 0;
  RemoteStatus _status = RemoteStatus();

  @override
  InternetAddress? get localAddress => InternetAddress.loopbackIPv4;
  @override
  Stream<RemoteStatus> get updates => _updates.stream;
  @override
  Future<void> connect() async {}
  @override
  List<String> contentTypesFor(String url, {required bool live}) => ['video/mp4'];
  @override
  Future<void> load(CastMedia media, {Duration? start}) async {
    loads++;
    _updates.add(_status = RemoteStatus(state: RemoteState.playing));
  }

  @override
  Future<void> showText(int? id, {required double scale}) async => shown.add(id);
  @override
  Future<void> play() async {}
  @override
  Future<void> pause() async {}
  @override
  Future<void> seek(Duration position) async {}
  @override
  Future<void> setVolume(double level) async {}
  @override
  Future<void> stop() async {}
  @override
  Future<RemoteStatus> poll() async => _status;
  @override
  Future<void> close() async {}
}

/// A file read only when told.
class HeldReader implements RangeReader {
  HeldReader(String path, this.free) : _file = FileRangeReader(path);
  final FileRangeReader _file;
  final gate = Completer<void>();

  /// Reads allowed before [gate] opens.
  int free;

  @override
  Future<Uint8List> read(int offset, int length) async {
    if (free-- <= 0) await gate.future;
    return _file.read(offset, length);
  }

  @override
  void release() {}
  @override
  void close() => _file.close();
}

/// Unreachable as long as [broken] says so.
class _Broken implements RangeReader {
  _Broken(this.broken);
  final bool Function() broken;
  final _file = FileRangeReader('test/fixtures/subs_mkvmerge.mkv');
  @override
  Future<Uint8List> read(int offset, int length) {
    if (broken()) throw const SubtitleException(SubtitleException.network);
    return _file.read(offset, length);
  }

  @override
  void release() {}
  @override
  void close() {}
}

const _chromecast = CastDevice(
  id: 'cc',
  name: 'Salon',
  protocol: CastProtocol.chromecast,
  host: '127.0.0.1',
  port: 8009,
);
const _tv = CastDevice(id: 'lg', name: 'Chambre', protocol: CastProtocol.dlna, host: '127.0.0.1', port: 1400);

PlayItem _film(String url) =>
    PlayItem(kind: ContentKind.movie, sourceId: 1, extId: '9', url: url, title: 'Le film', subtitle: '2024');

void main() {
  testWidgets('direct mode is confirmed before the TV is given the identifiers', (tester) async {
    late RefusingTv tv;
    final cast = CastService(sessionFactory: (d) => tv = RefusingTv(d));
    final asked = <bool?>[];
    Future<void> show(PlayItem item) async {
      await tester.runAsync(() => cast.start(_tv, item));
      await tester.pumpWidget(
        MaterialApp(
          home: Material(
            child: CastRemoteView(
              cast: cast,
              image: null,
              onRetry: ({bool? viaRelay}) => asked.add(viaRelay),
              onStop: () {},
            ),
          ),
        ),
      );
      await tester.pump();
    }

    // An Xtream film: the address holds the login and the password.
    await show(_film('http://host:8080/movie/jean/s3cret/9.mkv'));
    // Through this computer by default: the TV was not given them.
    expect(tv.loaded.single.url, isNot(contains('s3cret')));
    await tester.tap(find.text('Essayer en direct'));
    await tester.pumpAndSettle();
    expect(find.text('Diffuser en direct ?'), findsOneWidget);
    expect(find.textContaining('identifiant et mot de passe compris'), findsOneWidget);
    expect(find.textContaining('« Chambre »'), findsOneWidget);
    await tester.tap(find.text('Annuler'));
    await tester.pumpAndSettle();
    expect(asked, isEmpty, reason: 'nothing changes without a yes');

    await tester.tap(find.text('Essayer en direct'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Diffuser en direct'));
    await tester.pumpAndSettle();
    expect(asked, [false]);

    // A public address has nothing to give away: no question.
    asked.clear();
    await show(_film('https://cdn.example/film.mp4'));
    await tester.tap(find.text('Essayer en direct'));
    await tester.pumpAndSettle();
    expect(find.text('Diffuser en direct ?'), findsNothing);
    expect(asked, [false]);

    // Once in direct mode, the screen keeps saying what the TV was given.
    cast.setDirect(_tv, true);
    await show(_film('http://host:8080/movie/jean/s3cret/9.mkv'));
    expect(tv.loaded.single.url, contains('s3cret'));

    await tester.runAsync(cast.stop);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a DLNA TV: the screen says how to keep the subtitles and the language', (tester) async {
    Future<CastService> show(CastDevice device, PlayItem item, CastSession Function(CastDevice) session) async {
      final cast = CastService(sessionFactory: session);
      await tester.runAsync(() => cast.start(device, item));
      await tester.pumpWidget(
        MaterialApp(
          home: Material(
            child: CastRemoteView(cast: cast, image: null, onRetry: ({bool? viaRelay}) {}, onStop: () {}),
          ),
        ),
      );
      await tester.pump();
      return cast;
    }

    final hint = find.textContaining('ne suivent pas sur une télé DLNA');
    const url = 'https://cdn.example/film.mkv';

    final cast = await show(_tv, _film(url), PlainTv.new);
    expect(hint, findsOneWidget);
    expect(castNoSubtitles(cast), 'Bobine n’envoie pas les sous-titres à une télé DLNA');
    expect(castMirrorHint(cast, windows: true), contains('Windows + K'));
    expect(castMirrorHint(cast, windows: false), isNot(contains('Windows')));
    await tester.runAsync(cast.stop);

    // A film that does not play has a more pressing problem.
    final refused = await show(_tv, _film(url), RefusingTv.new);
    expect(hint, findsNothing);
    await tester.runAsync(refused.stop);

    // A channel has no subtitles chosen here to lose.
    final live = await show(
      _tv,
      PlayItem(kind: ContentKind.live, sourceId: 1, extId: '3', url: 'https://cdn.example/3.ts', title: 'Une chaîne'),
      PlainTv.new,
    );
    expect(hint, findsNothing);
    await tester.runAsync(live.stop);

    // A Chromecast gets them.
    final google = await show(_chromecast, _film(url), PlayingTv.new);
    expect(hint, findsNothing);
    expect(castNoSubtitles(google), contains('Chromecast'));
    await tester.runAsync(google.stop);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a small window: what does not fit is scrolled to', (tester) async {
    tester.view.physicalSize = const Size(800, 420);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final cast = CastService(sessionFactory: PlainTv.new);
    await tester.runAsync(() => cast.start(_tv, _film('https://cdn.example/film.mkv')));
    var stopped = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: CastRemoteView(cast: cast, image: null, onRetry: ({bool? viaRelay}) {}, onStop: () => stopped = true),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    final stop = find.text('Arrêter et regarder sur cet ordinateur');
    await tester.ensureVisible(stop);
    await tester.tap(stop);
    expect(stopped, isTrue);
    await tester.runAsync(cast.stop);
    await tester.pumpWidget(const SizedBox());
  });

  group('subtitles', () {
    // Lets the TV answer and, with [cast], the reading of the file end: a read
    // asked by a tap goes on only from one frame to the next.
    Future<void> settle(WidgetTester tester, [CastService? cast]) async {
      for (var i = 0; i < 200; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump();
        if (i > 10 && cast?.subtitles?.progress == null) return tester.pump();
      }
      fail('the reading never ended');
    }

    testWidgets('the panel chooses the language on the TV; pictures cannot be chosen', (tester) async {
      late PlayingTv tv;
      final cast = CastService(
        sessionFactory: (d) => tv = PlayingTv(d),
        readerFor: (_) => FileRangeReader('test/fixtures/subs_mkvmerge.mkv'),
      );
      var closed = false;
      double? scale;
      await tester.runAsync(
        () => cast.start(_chromecast, _film('http://h/movie/u/p/9.mkv'), subtitle: const SubtitlePick(1)),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Material(
            child: Stack(
              children: [
                CastRemoteView(cast: cast, image: null, onRetry: ({bool? viaRelay}) {}, onStop: () {}),
                CastSubtitlesPanel(cast: cast, scale: 1, onScale: (v) => scale = v, onClose: () => closed = true),
              ],
            ),
          ),
        ),
      );
      await settle(tester, cast);
      expect(find.text('Sous-titres : Français'), findsOneWidget);
      expect(tv.shown, [CastSubtitles.wholeId(1)]);

      await tester.tap(find.text('Anglais').last);
      await settle(tester, cast);
      expect(find.text('Sous-titres : Anglais'), findsOneWidget);
      expect(tv.shown.last, CastSubtitles.wholeId(2));

      // The first "Anglais" is a track of pictures.
      expect(find.text('Images'), findsOneWidget);
      expect(find.text('Les sous-titres en images ne s’affichent pas sur Chromecast.'), findsOneWidget);
      await tester.tap(find.text('Anglais').first);
      await settle(tester, cast);
      expect(cast.subtitles!.chosen, 2);

      await tester.tap(find.text('Désactivés'));
      await settle(tester, cast);
      expect(tv.shown.last, isNull);
      expect(find.textContaining('Sous-titres :'), findsNothing);
      await tester.tap(find.text('Grande'));
      expect(scale, 1.35);
      expect(closed, isFalse);
      expect(tv.loads, 1);
      await tester.runAsync(cast.stop);
    });

    testWidgets('a single connection: the wait is shown, and can be skipped', (tester) async {
      late PlayingTv tv;
      final cast = CastService(
        sessionFactory: (d) => tv = PlayingTv(d),
        spareConnection: (_) => false,
        readerFor: (_) => HeldReader('test/fixtures/subs_mkvmerge.mkv', 6),
      );
      late Future<void> started;
      await tester.runAsync(() async {
        started = cast.start(_chromecast, _film('http://h/movie/u/p/9.mkv'), subtitle: const SubtitlePick(1));
        await Future<void>.delayed(const Duration(milliseconds: 80));
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Material(
            child: CastRemoteView(cast: cast, image: null, onRetry: ({bool? viaRelay}) {}, onStop: () {}),
          ),
        ),
      );
      expect(find.textContaining(RegExp(r'^Préparation des sous-titres… \d+ %$')), findsOneWidget);
      expect(tv.loads, 0);
      await tester.tap(find.text('Lancer sans sous-titres'));
      await tester.runAsync(() => started);
      await settle(tester);
      expect(tv.loads, 1);
      expect(find.text('Lancer sans sous-titres'), findsNothing);
      expect(find.text('Lecture sur la télé'), findsOneWidget);
      await tester.runAsync(cast.stop);
    });

    testWidgets('the next minutes first: the rest is announced; a failed reading can be tried again', (tester) async {
      late PlayingTv tv;
      late HeldReader reader;
      var broken = false;
      final cast = CastService(
        sessionFactory: (d) => tv = PlayingTv(d),
        readerFor: (_) => broken ? _Broken(() => broken) : reader = HeldReader('test/fixtures/subs_mkvmerge.mkv', 12),
      );
      // From 20 s: the lines before come last.
      await tester.runAsync(
        () => cast.start(
          _chromecast,
          _film('http://h/movie/u/p/9.mkv'),
          start: const Duration(seconds: 20),
          subtitle: const SubtitlePick(1),
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Material(
            child: Stack(
              children: [
                CastRemoteView(cast: cast, image: null, onRetry: ({bool? viaRelay}) {}, onStop: () {}),
                CastSubtitlesPanel(cast: cast, scale: 1, onScale: (_) {}, onClose: () {}),
              ],
            ),
          ),
        ),
      );
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await tester.pump();
      expect(tv.shown, [CastSubtitles.partId(1)]);
      expect(find.textContaining(RegExp(r'^Sous-titres : Français \(la suite arrive… \d+ %\)$')), findsOneWidget);
      reader.gate.complete();
      await settle(tester, cast);
      expect(find.text('Sous-titres : Français'), findsOneWidget);
      expect(find.text('Réessayer'), findsNothing);

      broken = true;
      await tester.runAsync(() => cast.load(_film('http://h/movie/u/p/10.mkv')));
      await settle(tester, cast);
      expect(find.text('Réessayer'), findsOneWidget);
      broken = false;
      final loads = tv.loads;
      await tester.tap(find.text('Réessayer'));
      await settle(tester, cast);
      expect(tv.loads, loads + 1);
      expect(find.text('Réessayer'), findsNothing);
      await tester.runAsync(cast.stop);
    });

    test('what is shown here goes along to the TV', () {
      const tracks = [
        SubtitleTrack('auto', null, null),
        SubtitleTrack('no', null, null),
        SubtitleTrack('1', null, 'fre'),
        SubtitleTrack('2', 'SDH', 'eng'),
      ];
      expect(
        subtitleChoiceOf(tracks, '2'),
        isA<SubtitlePick>().having((p) => p.index, 'index', 1).having((p) => p.language, 'language', 'eng'),
      );
      expect(subtitleChoiceOf(tracks, 'no'), isA<SubtitleOff>().having((o) => o.asked, 'asked', isFalse));
      expect(
        subtitleChoiceOf(tracks, 'no', turnedOff: true),
        isA<SubtitleOff>().having((o) => o.asked, 'asked', isTrue),
      );
      expect(subtitleChoiceOf(tracks, ''), isA<SubtitleOff>());
      expect(subtitleChoiceOf(tracks.sublist(0, 2), ''), isA<SubtitleAuto>());
    });

    test('languages: one code for the TV, one name for the user', () {
      expect(['fre', 'fra', 'fr', 'fr-CA', 'FR'].map(languageTag).toSet(), {'fr'});
      expect(languageTag('swe'), 'swe');
      expect(['und', '', null].map(languageTag), everyElement(isNull));
      expect(languageName('fr-CA'), 'Français');
      expect(trackTitle(language: 'eng', title: 'SDH', otherwise: 'x'), 'Anglais (SDH)');
      expect(trackTitle(language: '', title: null, otherwise: 'Sous-titres 1'), 'Sous-titres 1');
    });

    test('a second connection: only when the account has one left', () {
      expect(spareConnection(local: false, maxConnections: 1), isFalse);
      expect(spareConnection(local: false, maxConnections: 2), isTrue);
      expect(spareConnection(local: false, maxConnections: 2, inUse: 2), isFalse);
      expect(spareConnection(local: false), isTrue);
      expect(spareConnection(local: true, maxConnections: 1), isTrue);
    });
  });
}
