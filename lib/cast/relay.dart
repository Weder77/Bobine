import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../core/text.dart';
import 'cast_device.dart';
import 'cast_log.dart';
import 'cast_media.dart';

/// Small HTTP server that hands streams to the TV through this computer.
///
/// The TV then gets what the local player gets: the source's User-Agent,
/// redirects already followed, plain HTTP instead of HTTPS with a doubtful
/// certificate, CORS headers (Chromecast needs them for HLS), DLNA headers
/// (some Samsung / LG sets want them) and files of this computer
/// (recordings). HLS playlists are rewritten so that segments go through
/// the relay as well.
///
/// Only addresses published with [publish] are served, under a random token.
/// The addresses of a rewritten playlist are served under short ids the
/// relay hands out itself: the TV never sees them (they hold the account's
/// identifiers), and the token, which the TV tells to any device that asks
/// what it plays, cannot be used to fetch any other address.
class CastRelay {
  CastRelay({HttpClient? client, this.onRequest})
    : _client =
          client ??
          (HttpClient()
            ..connectionTimeout = const Duration(seconds: 15)
            ..idleTimeout = const Duration(seconds: 20)
            ..autoUncompress = false
            ..maxConnectionsPerHost = 8
            ..badCertificateCallback = (_, _, _) => true);

  final HttpClient _client;

  /// One server per local address it is reached at (the one facing the
  /// TV), not on every interface of the computer.
  final Map<String, HttpServer> _servers = {};
  HttpServer? _server;
  final _routes = <String, _Route>{};
  final _random = Random.secure();

  int? get port => _server?.port;

  /// Requests received on published addresses (to tell whether the TV
  /// reaches this computer at all).
  int hits = 0;

  /// Bytes sent to the TV so far.
  int sent = 0;

  /// Each request of the TV on a main address, with its headers (test tool).
  final void Function(RelayRequest request)? onRequest;

  /// Address the device at the other end of [host] (this computer's address
  /// on the TV's network) can open to get [target]: an http(s) address,
  /// fetched with [userAgent], or a local file.
  ///
  /// [contentType] is the type announced to the TV; the main address is
  /// served with it.
  Future<String> publish(String target, {required InternetAddress host, String? userAgent, String? contentType}) async {
    final (token, origin) = await _place(host);
    final file = isLocalMedia(target);
    _routes[token] = _Route(
      target: target,
      file: file,
      origin: origin,
      userAgent: (userAgent == null || userAgent.isEmpty) ? 'libmpv' : userAgent,
      contentType: contentType,
    );
    return '$origin/c/$token/m/${linkName(target)}';
  }

  /// Address of subtitles for the device: [text] gives the WebVTT file when
  /// the device asks for it, null when there is none (yet).
  Future<String> publishText(Future<String?> Function() text, {required InternetAddress host}) async {
    final (token, origin) = await _place(host);
    _routes[token] = _Route(target: '', file: false, origin: origin, userAgent: '', text: text);
    return '$origin/c/$token/t/sous-titres.vtt';
  }

  /// A new secret address on [host].
  Future<(String, String)> _place(InternetAddress host) async {
    final server = _servers[host.address] ??= await _start(host);
    _server = server;
    final token = List.generate(16, (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    return (token, 'http://${host.address}:${server.port}');
  }

  /// Forgets every published address (requests already running finish).
  void clear() => _routes.clear();

  /// Forgets every address and ends the requests running: the provider is
  /// let go at once, even by a TV that has not heard it should stop.
  void cut() {
    clear();
    _cuts++;
    for (final end in _running.toList()) {
      end();
    }
  }

  int _cuts = 0;
  final _running = <void Function()>{};

  /// The cast ended: nothing is served any more until the next one (the
  /// servers stayed open until the app closed).
  Future<void> stopServing() async {
    _routes.clear();
    final servers = _servers.values.toList();
    _servers.clear();
    _server = null;
    for (final s in servers) {
      await s.close();
    }
  }

  Future<HttpServer> _start(InternetAddress host) async {
    final server = await HttpServer.bind(host, 0);
    server.idleTimeout = const Duration(seconds: 30);
    server.listen((req) {
      _handle(req).catchError((Object e) {
        castLog('Relais cast : ${redactCredentials('$e')}');
        try {
          req.response.statusCode = HttpStatus.badGateway;
          req.response.close();
        } catch (_) {}
      });
    });
    return server;
  }

  Future<void> close() async {
    _routes.clear();
    for (final s in _servers.values) {
      await s.close(force: true);
    }
    _servers.clear();
    _server = null;
    _client.close(force: true);
  }

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    _cors(res.headers, req.headers.value('origin'));
    if (req.method == 'OPTIONS') {
      res.statusCode = HttpStatus.noContent;
      return res.close();
    }
    final seg = req.uri.pathSegments;
    final route = seg.length >= 3 && seg[0] == 'c' ? _routes[seg[1]] : null;
    if (route?.text != null && (req.method == 'GET' || req.method == 'HEAD')) return _serveText(req, route!);
    String? target;
    if (route != null && seg[2] == 'm') {
      target = route.target;
    } else if (route != null && seg[2] == 'u' && seg.length >= 4 && !route.file) {
      target = route.links[seg[3]];
    }
    if (route != null) hits++;
    if (route == null || target == null || (req.method != 'GET' && req.method != 'HEAD')) {
      if (seg.length >= 3 && seg[2] == 'm') castLog('Relais : télé ${req.method} sur une adresse expirée → 404');
      res.statusCode = HttpStatus.notFound;
      return res.close();
    }
    if (route.file && seg[2] == 'm') return _serveFile(req, route);
    final uri = Uri.tryParse(target);
    if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https')) {
      res.statusCode = HttpStatus.notFound;
      return res.close();
    }
    return _proxy(req, route, uri, token: seg[1], main: seg[2] == 'm');
  }

  Future<void> _serveText(HttpRequest req, _Route route) async {
    final res = req.response;
    final text = await route.text!();
    castLog('Relais : télé ${req.method} sous-titres → ${text == null ? 404 : 200}');
    if (text == null) {
      res.statusCode = HttpStatus.notFound;
      return res.close();
    }
    final body = utf8.encode(text);
    res.headers
      ..set(HttpHeaders.contentTypeHeader, 'text/vtt; charset=utf-8')
      ..set(HttpHeaders.cacheControlHeader, 'no-cache');
    res.contentLength = body.length;
    if (req.method != 'HEAD') res.add(body);
    return res.close();
  }

  Future<HttpClientResponse> _open(Uri uri, _Route route, String method, String? range) async {
    final up = await _client.openUrl(method, uri).timeout(const Duration(seconds: 20));
    up.followRedirects = true;
    up.maxRedirects = 8;
    up.headers
      ..set(HttpHeaders.userAgentHeader, route.userAgent)
      ..set(HttpHeaders.acceptEncodingHeader, 'identity')
      ..set(HttpHeaders.acceptHeader, '*/*');
    if (range != null) up.headers.set(HttpHeaders.rangeHeader, range);
    return up.close().timeout(const Duration(seconds: 25));
  }

  Future<void> _proxy(HttpRequest req, _Route route, Uri uri, {required String token, required bool main}) async {
    final res = req.response;
    final cuts = _cuts;
    final head = req.method == 'HEAD';
    final range = req.headers.value(HttpHeaders.rangeHeader);
    var upRes = await _open(uri, route, head ? 'HEAD' : 'GET', range);
    // Many IPTV servers answer HEAD badly (error, empty length): the first
    // byte asked with GET gives the same headers and the total length.
    var headByGet = false;
    if (head && (upRes.statusCode >= 400 || upRes.contentLength == 0)) {
      unawaited(upRes.drain<void>().catchError((_) {}));
      upRes = await _open(uri, route, 'GET', 'bytes=0-0');
      headByGet = true;
    }
    var finalUri = uri;
    for (final r in upRes.redirects) {
      finalUri = finalUri.resolveUri(r.location);
    }
    final type = upRes.headers.contentType?.mimeType.toLowerCase() ?? '';
    if (upRes.statusCode >= 400) {
      res.statusCode = upRes.statusCode;
      unawaited(upRes.listen(null).cancel().catchError((_) {}));
      if (main) _log(req, 'le fournisseur a répondu ${upRes.statusCode}');
      return res.close();
    }
    final playlist = type.contains('mpegurl') || isHlsUrl(finalUri.toString());
    if (playlist && !head) {
      final text = await _readText(upRes);
      if (text.trimLeft().startsWith('#EXTM3U')) {
        final body = utf8.encode(
          rewritePlaylist(
            text,
            finalUri,
            (abs) => '${route.origin}/c/$token/u/${route.link(abs)}/${linkName(abs.toString())}',
          ),
        );
        res.statusCode = HttpStatus.ok;
        res.headers
          ..set(HttpHeaders.contentTypeHeader, 'application/vnd.apple.mpegurl')
          ..set(HttpHeaders.cacheControlHeader, 'no-cache');
        res.contentLength = body.length;
        res.add(body);
        if (main) _log(req, '200 playlist HLS');
        return res.close();
      }
      // Not a playlist after all: send it as it came.
      final bytes = utf8.encode(text);
      res.statusCode = upRes.statusCode;
      res.contentLength = bytes.length;
      res.add(bytes);
      return res.close();
    }
    // The main address is sent with the type announced to the TV: some
    // refuse a file whose HTTP type differs from the one they were given.
    final announced = main && !playlist ? route.contentType : null;
    final mime =
        announced ??
        ((type.isEmpty || type == 'application/octet-stream' || type == 'text/plain')
            ? castContentType(finalUri.toString(), live: upRes.contentLength < 0, protocol: _relayProtocol)
            : upRes.headers.value(HttpHeaders.contentTypeHeader)!);
    res.headers.set(HttpHeaders.contentTypeHeader, mime);
    var length = upRes.contentLength;
    if (headByGet) {
      // "bytes 0-0/1234567": the whole length.
      final total = RegExp(r'/(\d+)\s*$').firstMatch(upRes.headers.value(HttpHeaders.contentRangeHeader) ?? '');
      length = upRes.statusCode == HttpStatus.partialContent ? int.tryParse(total?.group(1) ?? '') ?? -1 : length;
      if (upRes.statusCode == HttpStatus.partialContent) res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      res.statusCode = HttpStatus.ok;
    } else {
      res.statusCode = upRes.statusCode;
      for (final h in const [HttpHeaders.contentRangeHeader, HttpHeaders.acceptRangesHeader]) {
        final v = upRes.headers.value(h);
        if (v != null) res.headers.set(h, v);
      }
    }
    final modified = upRes.headers.value(HttpHeaders.lastModifiedHeader);
    if (modified != null) res.headers.set(HttpHeaders.lastModifiedHeader, modified);
    final encoding = upRes.headers.value(HttpHeaders.contentEncodingHeader);
    if (encoding != null) res.headers.set(HttpHeaders.contentEncodingHeader, encoding);
    _dlna(res.headers, seekable: length >= 0);
    if (length >= 0) res.contentLength = length;
    if (main) _log(req, '${res.statusCode} $mime${length >= 0 ? ', ${_size(length)}' : ''}');
    if (head) {
      // Lets go of the provider (a GET of the first byte may still be open).
      unawaited(upRes.listen(null).cancel().catchError((_) {}));
      return res.close();
    }
    await _pipe(upRes, res, cuts: cuts);
  }

  /// One line per request of the TV on the main address, for the diagnostic
  /// page: what it asked and what it got.
  void _log(HttpRequest req, String result) {
    final range = req.headers.value(HttpHeaders.rangeHeader);
    final agent = req.headers.value(HttpHeaders.userAgentHeader) ?? '';
    final who = agent.isEmpty ? '' : ' [${agent.length > 48 ? agent.substring(0, 48) : agent}]';
    castLog('Relais : télé ${req.method}${range == null ? '' : ' $range'}$who → $result');
    if (onRequest != null) {
      final headers = <String, String>{};
      req.headers.forEach((k, v) => headers[k] = v.join(', '));
      onRequest!(RelayRequest(req.method, req.uri.pathSegments.last, headers, result));
    }
  }

  static String _size(int bytes) {
    if (bytes >= 1 << 30) return '${(bytes / (1 << 30)).toStringAsFixed(2).replaceAll('.', ',')} Go';
    if (bytes >= 1 << 20) return '${(bytes / (1 << 20)).toStringAsFixed(1).replaceAll('.', ',')} Mo';
    return '$bytes o';
  }

  /// Sends the headers set on [res], then copies [from] to the TV at the
  /// pace the TV reads it. The provider is let go as soon as the TV hangs up
  /// (zapping, stop): the raw socket tells it, the HTTP response does not.
  Future<void> _pipe(Stream<List<int>> from, HttpResponse res, {int? cuts}) async {
    final sub = from.listen(null)..pause();
    res.headers
      ..chunkedTransferEncoding = false
      ..persistentConnection = false;
    final Socket socket;
    try {
      socket = await res.detachSocket();
    } catch (_) {
      await sub.cancel();
      return;
    }
    final finished = Completer<void>();
    var gone = false;
    void end() {
      if (!finished.isCompleted) finished.complete();
    }

    void hangUp() {
      gone = true;
      unawaited(sub.cancel().catchError((_) {}));
      end();
    }

    // Cut while the provider was answering.
    if (cuts != null && cuts != _cuts) hangUp();
    _running.add(hangUp);
    socket.listen((_) {}, onDone: hangUp, onError: (Object _) => hangUp(), cancelOnError: true);
    sub
      ..onData((chunk) {
        if (gone) return;
        sent += chunk.length;
        socket.add(chunk);
        // Waits until the TV took it: no memory build-up on fast providers.
        sub.pause(socket.flush().then((_) {}, onError: (_) => hangUp()));
      })
      ..onError((Object _) => hangUp())
      ..onDone(end)
      ..resume();
    await finished.future;
    _running.remove(hangUp);
    if (gone) {
      socket.destroy();
      return;
    }
    try {
      await socket.close().timeout(const Duration(seconds: 10));
    } catch (_) {}
    socket.destroy();
  }

  Future<void> _serveFile(HttpRequest req, _Route route) async {
    final res = req.response;
    final path = route.target;
    final file = File(path);
    if (!await file.exists()) {
      res.statusCode = HttpStatus.notFound;
      return res.close();
    }
    final length = await file.length();
    res.headers
      ..set(
        HttpHeaders.contentTypeHeader,
        route.contentType ?? castContentType(path, live: false, protocol: _relayProtocol),
      )
      ..set(HttpHeaders.acceptRangesHeader, 'bytes');
    _dlna(res.headers, seekable: true);
    final range = parseByteRange(req.headers.value(HttpHeaders.rangeHeader), length);
    var start = 0, end = length - 1;
    if (range == badRange) {
      res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      res.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
      return res.close();
    }
    if (range != null) {
      (start, end) = range;
      res.statusCode = HttpStatus.partialContent;
      res.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$length');
    }
    res.contentLength = length == 0 ? 0 : end - start + 1;
    _log(req, '${res.statusCode} fichier local, ${_size(length)}');
    if (req.method == 'HEAD' || length == 0) return res.close();
    await _pipe(file.openRead(start, end + 1), res);
  }

  static Future<String> _readText(Stream<List<int>> s) async {
    final b = BytesBuilder(copy: false);
    await for (final chunk in s) {
      b.add(chunk);
      if (b.length > 8 << 20) throw const HttpException('Playlist trop grande');
    }
    return const Utf8Decoder(allowMalformed: true).convert(b.takeBytes());
  }

  /// The player of a Chromecast is a web page: with subtitles, Google wants
  /// its [origin] named rather than "*".
  static void _cors(HttpHeaders h, String? origin) {
    h
      ..set('Access-Control-Allow-Origin', origin ?? '*')
      ..set('Vary', 'Origin')
      ..set('Access-Control-Allow-Methods', 'GET, HEAD, OPTIONS')
      ..set('Access-Control-Allow-Headers', 'Content-Type, Accept-Encoding, Range, *')
      ..set('Access-Control-Expose-Headers', 'Content-Length, Content-Range, Accept-Ranges, Content-Type');
  }

  static void _dlna(HttpHeaders h, {required bool seekable}) {
    h
      ..set('transferMode.dlna.org', 'Streaming')
      ..set(
        'contentFeatures.dlna.org',
        'DLNA.ORG_OP=${seekable ? '01' : '00'};DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000',
      );
  }
}

// Content types the relay announces are those of DLNA renderers (the real
// types); a Chromecast gets its own in the LOAD message anyway.
const _relayProtocol = CastProtocol.dlna;

/// A request of the TV to the relay, for the test tool's report.
class RelayRequest {
  RelayRequest(this.method, this.name, this.headers, this.result);
  final String method;
  final String name;
  final Map<String, String> headers;
  final String result;
}

class _Route {
  _Route({
    required this.target,
    required this.file,
    required this.origin,
    required this.userAgent,
    this.contentType,
    this.text,
  });
  final String target;
  final bool file;
  final String origin;
  final String userAgent;
  final String? contentType;

  /// Subtitles made by Bobine, instead of a [target].
  final Future<String?> Function()? text;

  /// Addresses of the playlists rewritten for this route, by id.
  final links = <String, String>{};
  final _ids = <String, String>{};
  var _next = 0;

  /// Most addresses kept: a live playlist names new segments every few
  /// seconds, the oldest ones are long played.
  static const maxLinks = 4096;

  /// The id [address] is served under.
  String link(Uri address) {
    final key = address.toString();
    final known = _ids[key];
    if (known != null) return known;
    final id = (_next++).toRadixString(36);
    _ids[key] = id;
    links[id] = key;
    while (links.length > maxLinks) {
      _ids.remove(links.remove(links.keys.first));
    }
    return id;
  }
}

/// Rewrites the addresses of an HLS playlist with [link] (absolute address
/// → relayed address): variants, segments, keys, maps and renditions.
String rewritePlaylist(String text, Uri base, String Function(Uri absolute) link) {
  String one(String ref) {
    try {
      return link(base.resolve(ref.trim()));
    } on FormatException {
      return ref;
    }
  }

  final out = StringBuffer();
  for (final raw in const LineSplitter().convert(text)) {
    final line = raw.trim();
    if (line.isEmpty) {
      out.write('\n');
    } else if (line.startsWith('#')) {
      out
        ..write(line.replaceAllMapped(RegExp(r'URI="([^"]*)"'), (m) => 'URI="${one(m[1]!)}"'))
        ..write('\n');
    } else {
      out
        ..write(one(line))
        ..write('\n');
    }
  }
  return out.toString();
}

/// Last part of the address ("1234.ts"), kept so devices see the extension.
String linkName(String target) {
  final path = isLocalMedia(target) ? target.replaceAll('\\', '/') : (Uri.tryParse(target)?.path ?? '');
  var name = path.split('/').lastWhere((s) => s.isNotEmpty, orElse: () => 'media');
  name = name.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
  if (name.length > 60) name = name.substring(name.length - 60);
  return name.isEmpty ? 'media' : name;
}

/// Marker returned by [parseByteRange] for a range outside the file.
const badRange = (-1, -1);

/// Reads a "Range: bytes=…" header for a file of [length] bytes: the first
/// and last byte, null when absent (whole file), [badRange] when outside.
(int, int)? parseByteRange(String? header, int length) {
  if (header == null) return null;
  final m = RegExp(r'^\s*bytes\s*=\s*(\d*)\s*-\s*(\d*)\s*(?:,.*)?$').firstMatch(header);
  if (m == null) return null;
  final a = m.group(1)!, b = m.group(2)!;
  if (a.isEmpty && b.isEmpty) return null;
  if (a.isEmpty) {
    final suffix = int.parse(b);
    if (suffix == 0) return badRange;
    return (max(0, length - suffix), length - 1);
  }
  final start = int.parse(a);
  if (start >= length) return badRange;
  final end = b.isEmpty ? length - 1 : min(int.parse(b), length - 1);
  if (end < start) return badRange;
  return (start, end);
}
