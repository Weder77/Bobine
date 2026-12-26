import '../core/text_decoding.dart';

/// Why the subtitles of a film cannot be sent to the TV, in the words shown
/// to the user. Never stops the film.
class SubtitleException implements Exception {
  const SubtitleException(this.message);
  final String message;

  static const image = 'Ces sous-titres sont des images : Chromecast ne peut pas les afficher.';
  static const format = 'Bobine ne sait pas envoyer ce format de sous-titres à la télé.';
  static const noIndex = 'Ce fichier n’a pas d’index de sous-titres : impossible de les envoyer à la télé.';
  static const noRange = 'Le fournisseur ne permet pas de lire les sous-titres à part.';
  static const network = 'Les sous-titres n’ont pas pu être lus chez le fournisseur.';
  static const broken = 'Les sous-titres de ce fichier sont illisibles.';
  static const cut =
      'Le fournisseur a coupé : les sous-titres s’arrêteront en route. Choisis-les à nouveau pour réessayer.';
  static const refused = 'La télé a refusé les sous-titres.';

  @override
  String toString() => message;
}

/// One line of subtitles. [text] is WebVTT text, already escaped.
class SubtitleCue {
  const SubtitleCue(this.start, this.end, this.text, {this.top = false});
  final Duration start;
  final Duration end;
  final String text;

  /// Shown at the top of the picture (something is written at the bottom).
  final bool top;

  @override
  String toString() => 'SubtitleCue($start → $end, $text)';
}

/// Text of a subtitle block, whatever its encoding.
String subtitleString(List<int> bytes) => chooseDecoder(bytes).convert(bytes);

/// Whether a line asks for the top of the picture (`{\an8}`).
bool isTopPlaced(String raw) => RegExp(r'\{[^}]*\\an[789]').hasMatch(raw);

/// WebVTT text of a SubRip line; null when nothing is left to show.
String? srtToVtt(String raw) => _toVtt(raw);

/// WebVTT text of an ASS / SSA event as Matroska stores it
/// ("ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text");
/// null for a drawing or an empty line.
String? assToVtt(String event) {
  var at = -1;
  for (var i = 0; i < 8; i++) {
    at = event.indexOf(',', at + 1);
    if (at < 0) return null;
  }
  final text = event.substring(at + 1);
  if (RegExp(r'\{[^}]*\\p[1-9]').hasMatch(text)) return null;
  return _toVtt(
    text
        // Notes of the translator between braces are never shown.
        .replaceAll(RegExp(r'\{[^}\\]*\}'), '')
        .replaceAll(RegExp(r'\\[Nn]'), '\n')
        .replaceAll(r'\h', ' '),
  );
}

final _override = RegExp(r'\{\\[^}]*\}');
final _overrideStyle = RegExp(r'\\([ibu])([01])(?![0-9])');
final _tag = RegExp(r'<\s*(/?)\s*(i|b|u|em|strong|s|strike|font|span|br)\b[^<>]*>', caseSensitive: false);

String? _toVtt(String raw) {
  final styled = raw
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .replaceAll('\u0000', '')
      .replaceAllMapped(
        _override,
        (m) => [for (final s in _overrideStyle.allMatches(m[0]!)) s[2] == '1' ? '<${s[1]}>' : '</${s[1]}>'].join(),
      );
  final out = StringBuffer();
  var last = 0;
  for (final m in _tag.allMatches(styled)) {
    out.write(_escape(styled.substring(last, m.start)));
    last = m.end;
    switch (m[2]!.toLowerCase()) {
      case 'i' || 'em':
        out.write('<${m[1]}i>');
      case 'b' || 'strong':
        out.write('<${m[1]}b>');
      case 'u':
        out.write('<${m[1]}u>');
      case 'br':
        out.write('\n');
    }
  }
  out.write(_escape(styled.substring(last)));
  // An empty line would end the cue.
  final lines = [
    for (final l in out.toString().split('\n'))
      if (l.trim().isNotEmpty) l.trim(),
  ];
  final text = lines.join('\n');
  return text.replaceAll(RegExp('</?[ibu]>'), '').trim().isEmpty ? null : text;
}

String _escape(String s) => s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');

/// A WebVTT file with [cues], in order and without repeats (ASS files draw
/// the same line several times for its outline).
String webVtt(Iterable<SubtitleCue> cues) {
  final sorted = cues.toList()..sort((a, b) => a.start.compareTo(b.start));
  final seen = <(Duration, Duration, String)>{};
  final out = StringBuffer('WEBVTT\n');
  for (final c in sorted) {
    if (!seen.add((c.start, c.end, c.text))) continue;
    out
      ..write('\n${_time(c.start)} --> ${_time(c.end)}${c.top ? ' line:0' : ''}\n')
      ..write('${c.text}\n');
  }
  return out.toString();
}

String _time(Duration d) {
  final ms = d.isNegative ? 0 : d.inMilliseconds;
  String pad(int v, [int n = 2]) => v.toString().padLeft(n, '0');
  return '${pad(ms ~/ 3600000)}:${pad(ms ~/ 60000 % 60)}:${pad(ms ~/ 1000 % 60)}.${pad(ms % 1000, 3)}';
}
