import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'cast_media.dart';
import 'subtitle_text.dart';

/// Reads a film piece by piece, one request at a time: a few bytes here and
/// there, never the whole file.
abstract class RangeReader {
  factory RangeReader.open(String target, {String? userAgent}) =>
      isLocalMedia(target) ? FileRangeReader(target) : HttpRangeReader(target, userAgent: userAgent);

  /// [length] bytes from [offset]; fewer only at the end of the file.
  Future<Uint8List> read(int offset, int length);

  /// Ends the read in progress, if any, and lets go of the connection kept
  /// open between two reads: the provider may allow a single one. The next
  /// read opens another.
  void release();

  /// Ends the reads, the one in progress included.
  void close();
}

/// A recording, or another file of this computer.
class FileRangeReader implements RangeReader {
  FileRangeReader(String path)
    : _file = path.toLowerCase().startsWith('file://') ? File.fromUri(Uri.parse(path)) : File(path);
  final File _file;
  bool _closed = false;

  @override
  Future<Uint8List> read(int offset, int length) async {
    if (_closed) throw const SubtitleException(SubtitleException.network);
    try {
      final f = await _file.open();
      try {
        await f.setPosition(offset);
        return await f.read(length);
      } finally {
        await f.close();
      }
    } on FileSystemException {
      throw const SubtitleException(SubtitleException.broken);
    }
  }

  @override
  void release() {}

  @override
  void close() => _closed = true;
}

/// A film at the provider, read with HTTP ranges.
class HttpRangeReader implements RangeReader {
  HttpRangeReader(
    String url, {
    String? userAgent,
    this.timeout = const Duration(seconds: 15),
    this.pauses = const [Duration(milliseconds: 500), Duration(milliseconds: 1500)],
  }) : _uri = Uri.parse(url),
       _agent = (userAgent == null || userAgent.isEmpty) ? 'libmpv' : userAgent;

  final Uri _uri;
  final String _agent;
  final Duration timeout;

  /// Waits before each new attempt: the provider may still count the
  /// connection that has just been closed.
  final List<Duration> pauses;

  HttpClient? _client;
  bool _closed = false;
  int _releases = 0;

  /// Where the provider redirected to, asked directly from then on.
  Uri? _final;

  HttpClient _open() => _client ??= HttpClient()
    ..connectionTimeout = timeout
    ..idleTimeout = const Duration(seconds: 15)
    ..autoUncompress = false
    ..maxConnectionsPerHost = 1
    // As the relay, which sends the same address to the TV.
    ..badCertificateCallback = (_, _, _) => true;

  @override
  Future<Uint8List> read(int offset, int length) async {
    final releases = _releases;
    for (var attempt = 0; ; attempt++) {
      if (_closed || releases != _releases) throw const SubtitleException(SubtitleException.network);
      try {
        return await _fetch(offset, length);
      } on SubtitleException {
        rethrow;
      } catch (_) {
        // An address given for a moment only: asked again from the start.
        _final = null;
        final over = _closed || releases != _releases || attempt >= pauses.length;
        if (over) throw const SubtitleException(SubtitleException.network);
        await Future<void>.delayed(pauses[attempt]);
      }
    }
  }

  Future<Uint8List> _fetch(int offset, int length) async {
    final from = _final ?? _uri;
    final req = await _open().getUrl(from).timeout(timeout);
    final HttpClientResponse res;
    try {
      req
        ..followRedirects = true
        ..maxRedirects = 8;
      req.headers
        ..set(HttpHeaders.userAgentHeader, _agent)
        ..set(HttpHeaders.acceptEncodingHeader, 'identity')
        ..set(HttpHeaders.acceptHeader, '*/*')
        ..set(HttpHeaders.rangeHeader, 'bytes=$offset-${offset + length - 1}');
      res = await req.close().timeout(timeout);
    } catch (_) {
      req.abort();
      rethrow;
    }
    void hangUp() => unawaited(res.listen(null).cancel().catchError((Object _) {}));
    if (res.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
      hangUp();
      return Uint8List(0);
    }
    if (res.statusCode == HttpStatus.ok) {
      // The whole film is coming.
      hangUp();
      throw const SubtitleException(SubtitleException.noRange);
    }
    if (res.statusCode != HttpStatus.partialContent) {
      hangUp();
      throw HttpException('${res.statusCode}');
    }
    final start = RegExp(r'bytes\s+(\d+)-').firstMatch(res.headers.value(HttpHeaders.contentRangeHeader) ?? '');
    if (start == null || int.tryParse(start[1]!) != offset) {
      hangUp();
      throw const SubtitleException(SubtitleException.noRange);
    }
    var to = from;
    for (final r in res.redirects) {
      to = to.resolveUri(r.location);
    }
    final out = BytesBuilder(copy: false);
    await for (final chunk in res.timeout(timeout)) {
      out.add(chunk);
      // More than asked: the rest is not waited for.
      if (out.length > length) break;
    }
    _final = to;
    final bytes = out.takeBytes();
    return bytes.length > length ? Uint8List.sublistView(bytes, 0, length) : bytes;
  }

  @override
  void release() {
    _releases++;
    _client?.close(force: true);
    _client = null;
  }

  @override
  void close() {
    _closed = true;
    release();
  }
}

/// Reads ahead, for the small neighbouring pieces of a file's header.
class ReadAhead {
  ReadAhead(this._reader, {this.block = 64 * 1024});
  final RangeReader _reader;
  final int block;
  Uint8List _bytes = Uint8List(0);
  int _at = 0;

  /// [length] bytes from [offset], fewer at the end of the file.
  Future<Uint8List> read(int offset, int length) async {
    final o = offset - _at;
    if (o < 0 || o + length > _bytes.length) {
      _bytes = await _reader.read(offset, max(length, block));
      _at = offset;
      return Uint8List.sublistView(_bytes, 0, min(length, _bytes.length));
    }
    return Uint8List.sublistView(_bytes, o, o + length);
  }
}
