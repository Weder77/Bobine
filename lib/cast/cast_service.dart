import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../core/language.dart';
import '../core/text.dart';
import '../player/player_service.dart';
import 'cast_device.dart';
import 'cast_media.dart';
import 'cast_session.dart';
import 'cast_subtitles.dart';
import 'chromecast.dart';
import 'dlna.dart';
import 'mdns.dart';
import 'range_reader.dart';
import 'relay.dart';
import 'ssdp.dart';
import 'subtitle_file.dart';
import 'subtitle_text.dart';

/// Sends what is playing to a TV of the local network (Chromecast or DLNA)
/// and keeps the remote playback in sync for the player's controls.
///
/// One device at a time. While casting, the local player is stopped (the
/// IPTV account often allows a single connection) and the TV reads the
/// stream, through this computer by default (see [CastRelay]).
class CastService extends ChangeNotifier {
  CastService({
    this.describe,
    CastRelay? relay,
    this.sessionFactory,
    this.browsers,
    this.loadTimeout = const Duration(seconds: 45),
    this.spareConnection,
    this.subtitleLanguages,
    this.subtitleScale,
    this.readerFor,
  }) : _relay = relay ?? CastRelay();

  /// Whether the provider lets a film be read while the TV plays it (some
  /// accounts allow a single connection). Yes when not told.
  final bool Function(PlayItem item)? spareConnection;

  /// Preferred languages of the subtitles ("fr,en") and their size.
  final String Function()? subtitleLanguages;
  final double Function()? subtitleScale;

  /// Tests: how the subtitles of a film are read.
  final RangeReader Function(PlayItem item)? readerFor;

  /// A stream the TV has not started after this long is an error.
  final Duration loadTimeout;

  /// Title and subtitle the TV shows for an item (clean channel name, programme).
  final (String, String?) Function(PlayItem item)? describe;

  /// Tests: fake devices instead of the network.
  final CastSession Function(CastDevice device)? sessionFactory;
  final List<Future<void> Function(Duration timeout, void Function(CastDevice) onDevice)>? browsers;

  final CastRelay _relay;

  // ------------------------------------------------------------ discovery

  /// Devices found by the last search (the connected one always included).
  final ValueNotifier<List<CastDevice>> devices = ValueNotifier(const []);
  final ValueNotifier<bool> scanning = ValueNotifier(false);
  DateTime? _lastScan;

  /// Looks for devices on the network for [timeout]; the list fills as they answer.
  Future<void> scan({Duration timeout = const Duration(seconds: 4)}) async {
    if (scanning.value) return;
    scanning.value = true;
    final found = <String, CastDevice>{};
    final current = _device;
    if (current != null) found[current.key] = current;
    final shown = <String, CastDevice>{for (final d in devices.value) d.key: d, ...found};
    void add(CastDevice d) {
      // Another answer under the same name, from another host, does not
      // take the place of the device found first (a device of the network
      // could pass itself off as the TV, and inherit its choices).
      final known = found[d.key];
      if (known != null && (known.host != d.host || known.port != d.port)) return;
      found[d.key] = d;
      shown[d.key] = d;
      devices.value = _sorted(shown.values);
    }

    final search =
        browsers ??
        [
          (t, f) => ChromecastBrowser().browse(timeout: t, onDevice: f),
          (t, f) => DlnaBrowser().browse(timeout: t, onDevice: f),
        ];
    try {
      await Future.wait([
        for (final b in search) b(timeout, add).catchError((Object e) => debugPrint('Recherche des appareils : $e')),
      ]);
    } finally {
      devices.value = _sorted(found.values);
      scanning.value = false;
      _lastScan = DateTime.now();
    }
  }

  /// Searches again when the last search is old (the panel opens).
  void scanIfStale() {
    final last = _lastScan;
    if (last == null || DateTime.now().difference(last).inSeconds > 30) unawaited(scan());
  }

  static List<CastDevice> _sorted(Iterable<CastDevice> list) => list.toList()
    ..sort((a, b) {
      final n = a.name.toLowerCase().compareTo(b.name.toLowerCase());
      return n != 0 ? n : a.protocol.index.compareTo(b.protocol.index);
    });

  // -------------------------------------------------------------- session

  CastSession? _session;
  CastDevice? _device;

  /// What the TV plays; null when not casting.
  final ValueNotifier<PlayItem?> item = ValueNotifier(null);
  RemoteStatus _status = RemoteStatus();
  bool _connecting = false;
  String? _error;
  Timer? _poll;
  bool _polling = false;
  int _pollErrors = 0;
  StreamSubscription<RemoteStatus>? _updates;
  int _generation = 0;
  int _loadSeq = 0;
  DateTime _loadedAt = DateTime.now();

  /// Requests the relay had received when the last stream was sent.
  int _hitsAtLoad = 0;
  bool _unreachedLogged = false;
  Duration? _lastStart;
  bool _lastPaused = false;

  /// The TV has played what was last sent (its position can be trusted).
  bool _started = false;
  DateTime _holdUntil = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _volumeTimer;
  int _ended = 0;
  final _messages = StreamController<String>.broadcast();

  /// TVs given the provider's address instead of a stream that goes
  /// through this computer (the default; local files always do).
  ///
  /// In direct mode the TV receives the address as it is, with the account's
  /// identifiers in it: they travel in clear on the local network and the TV
  /// tells them to any device that asks what it is playing. So it is a
  /// choice made for one TV, not for the next one met, and it is forgotten
  /// when the app closes.
  final Set<String> _direct = {};
  bool _viaRelay = false;

  /// Whether streams reach [d] through this computer.
  bool relayFor(CastDevice d) => !_direct.contains(_directKey(d));

  /// Direct mode is chosen for this TV at this address: another device
  /// announcing the same name elsewhere does not get the identifiers.
  static String _directKey(CastDevice d) => '${d.key}@${d.host}:${d.port}';

  /// Sends streams to [d] directly ([direct]) or through this computer.
  void setDirect(CastDevice d, bool direct) => direct ? _direct.add(_directKey(d)) : _direct.remove(_directKey(d));

  /// Whether direct mode hands the TV the account's identifiers for [it]
  /// (they are part of the provider's address).
  static bool directRevealsCredentials(PlayItem it) => !isLocalMedia(it.url) && redactCredentials(it.url) != it.url;

  bool get active => _device != null;
  CastDevice? get device => _device;
  bool get connecting => _connecting;
  bool get viaRelay => _viaRelay;
  RemoteStatus get status => _status;

  /// What went wrong, shown with "Réessayer".
  String? get error => _error ?? (_status.state == RemoteState.error ? (_status.error ?? 'Erreur de lecture.') : null);
  bool get playing => _status.state == RemoteState.playing;
  bool get loading => _connecting || _status.state == RemoteState.loading || _status.state == RemoteState.buffering;
  Duration? get duration => _status.duration;
  double get volume => _status.volume ?? 1;

  /// Bumped each time the TV reaches the end of a film or episode.
  int get endedCount => _ended;

  /// Short messages for the player (an action the TV refused).
  Stream<String> get messages => _messages.stream;

  /// Position on the TV, moving on between two status updates.
  Duration get position {
    final s = _status;
    var p = s.position;
    if (s.state == RemoteState.playing) p += DateTime.now().difference(s.at);
    final d = s.duration;
    if (d != null && p > d) p = d;
    return p.isNegative ? Duration.zero : p;
  }

  CastSession _create(CastDevice d) => switch (d.protocol) {
    CastProtocol.chromecast => ChromecastSession(d),
    CastProtocol.dlna => DlnaSession(d),
  };

  /// Connects to [d] and plays [it] there from [start], with [subtitle] (by
  /// default those already chosen on the TV, else [SubtitleAuto]).
  Future<void> start(CastDevice d, PlayItem it, {Duration? start, SubtitleChoice? subtitle}) {
    if (subtitle != null || _device == null) {
      _choice = subtitle ?? const SubtitleAuto();
      _choiceUrl = it.url;
    }
    return _start(d, it, start: start);
  }

  Future<void> _start(CastDevice d, PlayItem it, {Duration? start}) async {
    // Same device again: the old connection must be gone before the new one
    // starts the player on the TV.
    if (_device != null) await _disconnect(stopRemote: _device != d, wait: _device == d);
    final gen = ++_generation;
    _device = d;
    _connecting = true;
    _error = null;
    _status = RemoteStatus(state: RemoteState.loading);
    item.value = it;
    notifyListeners();
    final session = (sessionFactory ?? _create)(d);
    _session = session;
    _sent = false;
    try {
      await session.connect();
      if (gen != _generation) {
        unawaited(session.close().catchError((Object _) {}));
        return;
      }
      _updates = session.updates.listen((s) {
        if (gen == _generation) _setStatus(s);
      });
      _connecting = false;
      _startPolling(gen);
      // Zapped while connecting: the last channel asked is the one to play.
      final (what, from) = _pending ?? (it, start);
      _pending = null;
      final seq = ++_loadSeq;
      try {
        await _load(what, from, gen, seq);
      } catch (e) {
        if (gen == _generation && seq == _loadSeq) _fail(e);
      }
    } catch (e) {
      if (gen != _generation) return;
      _connecting = false;
      _pending = null;
      _fail(e);
    }
  }

  /// Asked with [load] while the connection was being made.
  (PlayItem, Duration?)? _pending;

  /// Plays [it] on the connected TV (zapping, next episode).
  Future<void> load(PlayItem it, {Duration? start}) => _send(it, start);

  /// [paused]: on the picture of [start], as it was.
  Future<void> _send(PlayItem it, Duration? start, {bool paused = false}) async {
    if (_session == null) return;
    if (_connecting) {
      // Played as soon as the TV is connected (see [start]).
      _pending = (it, start);
      item.value = it;
      notifyListeners();
      return;
    }
    final gen = _generation;
    final seq = ++_loadSeq;
    try {
      await _load(it, start, gen, seq, paused: paused);
    } catch (e) {
      if (gen == _generation && seq == _loadSeq) _fail(e);
    }
  }

  Future<void> _load(PlayItem it, Duration? start, int gen, int seq, {bool paused = false}) async {
    final session = _session!;
    final d = _device!;
    _endWaiting();
    _preparing = false;
    if (!it.canOpen) throw CastException(PlayerService.refusedMessage);
    bool current() => gen == _generation && seq == _loadSeq;
    item.value = it;
    _lastStart = start;
    _lastPaused = paused;
    _started = false;
    _error = null;
    _loadedAt = DateTime.now();
    _status = RemoteStatus(state: RemoteState.loading, volume: _status.volume, position: start ?? Duration.zero);
    notifyListeners();

    final address = castUrl(it.url, d.protocol);
    _viaRelay = isLocalMedia(address) || relayFor(d);
    if (_viaRelay && session.localAddress == null) {
      throw CastException('Adresse de cet ordinateur introuvable sur le réseau de la télé.');
    }
    try {
      await _prepareSubtitles(session, it, start, current);
      await _sendTo(session, d, it, address, start, current, paused: paused);
    } finally {
      if (current()) _preparing = false;
    }
  }

  Future<void> _sendTo(
    CastSession session,
    CastDevice d,
    PlayItem it,
    String address,
    Duration? start,
    bool Function() current, {
    required bool paused,
  }) async {
    if (!current()) return;
    final host = session.localAddress;
    final (title, subtitle) = describe?.call(it) ?? (it.title, it.subtitle);
    // A TV that answers "Illegal MIME-type" (714) gets the other spellings
    // of the same format it may know.
    final types = session.contentTypesFor(address, live: it.isLive);
    for (final (i, contentType) in types.indexed) {
      // A newer load took over: its relay address must not be cleared.
      if (!current()) return;
      var url = address;
      if (_viaRelay) {
        _relay.clear();
        url = await _relay.publish(address, host: host!, userAgent: it.userAgent, contentType: contentType);
        _hitsAtLoad = _relay.hits;
        _unreachedLogged = false;
      }
      final texts = _viaRelay ? await _publishSubtitles(host!) : const <CastTextTrack>[];
      if (!current()) return;
      CastMedia media(List<CastTextTrack> texts) => CastMedia(
        url: url,
        contentType: contentType,
        live: it.isLive,
        title: title,
        subtitle: subtitle,
        image: it.image,
        textTracks: texts,
        activeText: texts.isEmpty ? null : _subs?.readyId,
        textScale: subtitleScale?.call() ?? 1,
        paused: paused,
      );
      final via = _viaRelay ? ' (relais ${Uri.parse(url).authority})' : '';
      debugPrint('Cast : ${d.kindLabel} « ${d.name} » ← ${redactCredentials(address)}$via');
      final from = it.isLive ? null : start;
      _sent = true;
      _shownText = texts.isEmpty ? null : _subs?.readyId;
      // From now on, what the TV says is about this film.
      _preparing = false;
      try {
        await session.load(media(texts), start: from);
        return;
      } on CastException catch (e) {
        // Subtitles never keep a film from playing: once more without them.
        if (texts.isNotEmpty && e.detail == 'LOAD_FAILED' && current()) {
          debugPrint('Cast : film refusé avec des sous-titres, essai sans');
          _shownText = null;
          await session.load(media(const []), start: from);
          _subs
            ?..choose(null)
            ..notice = SubtitleException.refused;
          notifyListeners();
          return;
        }
        if (e.code != 714 || i == types.length - 1) rethrow;
        debugPrint('Cast : type $contentType refusé, essai avec ${types[i + 1]}');
      }
    }
  }

  // ------------------------------------------------------------ subtitles

  CastSubtitles? _subs;

  /// Subtitles of the film on the TV; null when they cannot be sent: live
  /// channels, DLNA TVs, direct mode.
  CastSubtitles? get subtitles => _subs;
  SubtitleChoice _choice = const SubtitleAuto();

  /// Film [_choice] was made for.
  String? _choiceUrl;

  /// The film is not sent yet: its header, then its subtitles, are being
  /// read. What the TV says is about the one before.
  bool _preparing = false;
  Completer<void>? _skip;

  /// Something was sent to the TV on this connection.
  bool _sent = false;

  /// Track of subtitles the TV was told to show.
  int? _shownText;

  /// The film waits for its subtitles (see [skipSubtitles]).
  bool get waitingForSubtitles => _skip != null;

  /// Reads which subtitles [it] has, and those chosen: along with the film,
  /// or before it when the provider allows a single connection.
  Future<void> _prepareSubtitles(CastSession session, PlayItem it, Duration? start, bool Function() current) async {
    if (session is! CastTextSession || !_viaRelay || it.isLive || it.isReplay || isHlsUrl(it.url)) {
      return _dropSubtitles();
    }
    if (_subs?.url != it.url) _dropSubtitles();
    final subs = _subs ??= _subtitlesOf(it);
    final spare = spareConnection?.call(it) ?? true;
    _preparing = true;
    try {
      // The TV still reads the film before. While it opens one, it cannot be
      // told to stop: the relay lets go of the provider for it.
      if (!spare && _sent) {
        await session.stop().timeout(const Duration(seconds: 4)).catchError((Object _) {});
        if (!current()) return;
        _relay.cut();
      }
      await subs.open(timeout: const Duration(seconds: 8));
      if (!current()) return;
      subs.choose(_pick(subs));
      if (subs.problem != null && _choice is SubtitlePick) subs.notice = subs.problem;
      if (subs.notice != null) debugPrint('Cast : ${subs.notice}');
      if (subs.complete) return;
      final reading = subs.read(start ?? Duration.zero);
      if (spare) return unawaited(reading);
      final skip = _skip = Completer<void>();
      notifyListeners();
      await Future.any([reading, skip.future]);
    } finally {
      if (current()) {
        _skip = null;
        _loadedAt = DateTime.now();
        notifyListeners();
      }
    }
  }

  CastSubtitles _subtitlesOf(PlayItem it) {
    late final CastSubtitles subs;
    return subs = CastSubtitles(it.url, readerFor?.call(it) ?? RangeReader.open(it.url, userAgent: it.userAgent), () {
      if (!identical(subs, _subs)) return;
      notifyListeners();
      unawaited(_syncText());
    });
  }

  int? _pick(CastSubtitles subs) {
    switch (_choice) {
      case SubtitleOff(:final asked) when asked || _choiceUrl == subs.url:
        return null;
      case SubtitlePick(:final index, :final language) when _choiceUrl == subs.url:
        // The film knows the language when the player did not.
        if (language == null) _choice = SubtitlePick(index, language: subs.tracks.elementAtOrNull(index)?.language);
        return index;
      case SubtitlePick(:final index, :final language):
        // Another film (the next episode): the same language.
        final same = subs.find([language], near: index);
        if (same != null) {
          _choice = SubtitlePick(same, language: language);
          _choiceUrl = subs.url;
        }
        return same;
      case SubtitleOff() || SubtitleAuto():
        return subs.find((subtitleLanguages?.call() ?? '').split(',')) ??
            subs.tracks.where((t) => t.isDefault).firstOrNull?.index;
    }
  }

  Future<List<CastTextTrack>> _publishSubtitles(InternetAddress host) async {
    final subs = _subs;
    if (subs == null) return const [];
    return [
      for (final t in subs.tracks)
        if (t.kind == SubtitleKind.text)
          for (final id in [CastSubtitles.partId(t.index), CastSubtitles.wholeId(t.index)])
            CastTextTrack(
              id: id,
              url: await _relay.publishText(() => subs.text(id), host: host),
              name: subs.name(t.index),
              language: languageTag(t.language) ?? 'und',
            ),
    ];
  }

  /// Tells the TV what to show, once it plays, when that changed.
  Future<void> _syncText({bool force = false}) async {
    final session = _session;
    final subs = _subs;
    if (session is! CastTextSession || subs == null || !_started || _preparing) return;
    final want = subs.readyId;
    if (want == _shownText && !(force && want != null)) return;
    final before = _shownText;
    _shownText = want;
    try {
      await (session as CastTextSession).showText(want, scale: subtitleScale?.call() ?? 1);
    } catch (e) {
      if (!identical(subs, _subs) || _shownText != want) return;
      debugPrint('Cast : sous-titres refusés : ${redactCredentials('$e')}');
      _shownText = before;
      if (want != null) {
        subs
          ..choose(null)
          ..notice = SubtitleException.refused;
      }
      notifyListeners();
    }
  }

  /// Shows the track of rank [track] on the TV; null for none.
  Future<void> selectSubtitle(int? track) async {
    final subs = _subs;
    final it = item.value;
    if (subs == null || it == null) return;
    if (track == null) {
      _choice = const SubtitleOff();
    } else {
      _choice = SubtitlePick(track, language: subs.tracks.elementAtOrNull(track)?.language);
      _choiceUrl = it.url;
    }
    subs.choose(track);
    notifyListeners();
    // Nothing to wait for any more, or something else.
    if (waitingForSubtitles) return subs.complete ? _endWaiting() : _send(it, _lastStart, paused: _lastPaused);
    await _syncText();
    if (subs.complete || !identical(subs, _subs)) return;
    final from = _resumeAt;
    if (spareConnection?.call(it) ?? true) return subs.read(from ?? Duration.zero);
    // A single connection: the film gives it back while they are read, then
    // goes on from where it was.
    await _send(it, from, paused: _status.state == RemoteState.paused);
  }

  /// Reads again which subtitles the film has, after a failure. The TV only
  /// learns of them with the film: it is sent again, at the same place.
  Future<void> reopenSubtitles() async {
    final it = item.value;
    if (it == null || _subs == null) return;
    await _send(it, _resumeAt, paused: _status.state == RemoteState.paused);
  }

  /// Starts the film without waiting for its subtitles.
  void skipSubtitles() {
    if (!waitingForSubtitles) return;
    _choice = const SubtitleOff();
    _subs?.choose(null);
    _endWaiting();
  }

  /// The size of the subtitles changed in the settings.
  void subtitleScaleChanged() => unawaited(_syncText(force: true));

  void _endWaiting() {
    final skip = _skip;
    _skip = null;
    if (skip != null && !skip.isCompleted) skip.complete();
  }

  void _dropSubtitles() {
    _subs?.close();
    _subs = null;
    _shownText = null;
  }

  /// Where to send the film again from: a TV that never started reports 0.
  Duration? get _resumeAt => position > const Duration(seconds: 5) ? position : _lastStart;

  /// Tries again after an error; [viaRelay] switches the way the TV gets the stream.
  Future<void> retry({bool? viaRelay}) async {
    final d = _device;
    final it = item.value;
    if (d == null || it == null) return;
    if (viaRelay != null) setDirect(d, !viaRelay);
    Duration? from;
    if (!it.isLive) from = _resumeAt;
    await _disconnect(stopRemote: false, wait: true);
    await _start(d, it, start: from);
  }

  /// Stops casting; returns where the film or episode was on the TV.
  Future<Duration?> stop() async {
    if (_device == null) return null;
    final it = item.value;
    Duration? pos;
    if (it != null && !it.isLive) {
      // A TV that never started (still loading, or refused the stream)
      // reports 0: the film goes on from where it was sent, not from the
      // beginning (which would also overwrite its "Reprendre" position).
      pos = _started ? position : _lastStart;
      if (pos == Duration.zero) pos = null;
    }
    _dropSubtitles();
    await _disconnect(stopRemote: true);
    return pos;
  }

  Future<void> _disconnect({required bool stopRemote, bool wait = false}) async {
    _generation++;
    _endWaiting();
    _preparing = false;
    _subs?.stop();
    _poll?.cancel();
    _poll = null;
    _volumeTimer?.cancel();
    await _updates?.cancel();
    _updates = null;
    final s = _session;
    _session = null;
    _device = null;
    _connecting = false;
    _error = null;
    _status = RemoteStatus();
    item.value = null;
    unawaited(_relay.stopServing());
    notifyListeners();
    if (s == null) return;
    final closing = () async {
      if (stopRemote) {
        try {
          await s.stop().timeout(const Duration(seconds: 4));
        } catch (_) {}
      }
      try {
        await s.close().timeout(const Duration(seconds: 5));
      } catch (_) {}
    }();
    if (wait) await closing;
  }

  void _startPolling(int gen) {
    _poll?.cancel();
    _pollErrors = 0;
    _poll = Timer.periodic(const Duration(seconds: 1), (_) async {
      final session = _session;
      if (_polling || gen != _generation || session == null) return;
      // A stream the TV never starts.
      if (!_preparing && _status.state == RemoteState.loading && DateTime.now().difference(_loadedAt) > loadTimeout) {
        _fail(CastException(_unreached ?? "La télé n'arrive pas à lire ce flux."));
        return;
      }
      _polling = true;
      try {
        final st = await session.poll();
        if (gen == _generation) {
          _pollErrors = 0;
          _setStatus(st);
        }
      } catch (e) {
        if (gen == _generation && ++_pollErrors >= 5) _fail(e);
      } finally {
        _polling = false;
      }
    });
  }

  /// Why the TV may have failed when it never asked the relay for the
  /// stream: it cannot reach this computer (firewall, other network).
  String? get _unreached {
    if (!_viaRelay || _relay.hits != _hitsAtLoad) return null;
    if (!_unreachedLogged) debugPrint('Cast : la télé n’a rien demandé au relais');
    _unreachedLogged = true;
    return "La télé n'a pas pu joindre cet ordinateur. Sous Windows, autorise Bobine dans le pare-feu "
        '(réseaux privés et publics), puis réessaie.';
  }

  void _setStatus(RemoteStatus s) {
    if (_preparing) {
      // Still about the film before, but for the connection itself. A player
      // that left the screen of the TV is opened again with the film.
      if (s.state != RemoteState.error || !_isLost(s)) return;
      s = RemoteStatus(state: s.state, error: s.error, volume: s.volume, position: _status.position);
    }
    // The TV gave up opening the stream without ever asking for it.
    if (s.state == RemoteState.error && _error == null && _status.state == RemoteState.loading && !_isLost(s)) {
      final why = _unreached;
      if (why != null) s = s.copyWith(error: why);
    }
    if (_error != null && s.state != RemoteState.playing) return;
    // Just after a seek, the TV may still report the old position.
    if (DateTime.now().isBefore(_holdUntil) && s.state != RemoteState.error) s = s.copyWith(position: position);
    final before = _status.state;
    final starts = !_started && s.state == RemoteState.playing;
    _status = s;
    if (s.state == RemoteState.playing) {
      _error = null;
      _started = true;
    }
    if (s.state == RemoteState.ended && before != RemoteState.ended) _ended++;
    notifyListeners();
    if (starts || s.state == RemoteState.playing && before != RemoteState.playing) unawaited(_syncText());
  }

  static bool _isLost(RemoteStatus s) => (s.error ?? '').startsWith('Connexion perdue');

  void _fail(Object e) {
    final message = e is CastException ? e.message : "La diffusion a échoué.";
    debugPrint('Cast : ${redactCredentials('$e')}');
    _error = message;
    _status = _status.copyWith(state: RemoteState.error, error: message);
    notifyListeners();
  }

  Future<void> _guard(Future<void> Function(CastSession s) action) async {
    final s = _session;
    if (s == null) return;
    try {
      await action(s);
    } on CastException catch (e) {
      if (!_messages.isClosed) _messages.add(e.message);
    } catch (e) {
      debugPrint('Cast : ${redactCredentials('$e')}');
    }
  }

  // ------------------------------------------------------------- controls

  // Nothing to act on while the film is not sent (see [_preparing]).

  Future<void> play() async {
    if (_preparing) return;
    _status = _status.copyWith(state: RemoteState.playing, position: position);
    notifyListeners();
    await _guard((s) => s.play());
  }

  Future<void> pause() async {
    if (_preparing) return;
    _status = _status.copyWith(state: RemoteState.paused, position: position);
    notifyListeners();
    await _guard((s) => s.pause());
  }

  Future<void> togglePlay() =>
      (_status.state == RemoteState.playing || _status.state == RemoteState.buffering) ? pause() : play();

  Future<void> seekTo(Duration to) async {
    final it = item.value;
    if (it == null || it.isLive || _preparing) return;
    var target = to.isNegative ? Duration.zero : to;
    final d = duration;
    if (d != null && target > d) target = d;
    _status = _status.copyWith(position: target);
    _holdUntil = DateTime.now().add(const Duration(milliseconds: 2500));
    notifyListeners();
    await _guard((s) => s.seek(target));
  }

  Future<void> seekBy(Duration delta) => seekTo(position + delta);

  /// [level] from 0 to 1 (slider moves are grouped).
  void setVolume(double level) {
    final v = level.clamp(0.0, 1.0);
    _status = _status.copyWith(volume: v);
    notifyListeners();
    _volumeTimer?.cancel();
    _volumeTimer = Timer(const Duration(milliseconds: 150), () => _guard((s) => s.setVolume(v)));
  }
}
