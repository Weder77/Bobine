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

// A line comes from the film as it is, up to 256 KB: each is read in one
// pass, whatever it holds. A pattern that starts again at every "{" or "<"
// would freeze the app for minutes on a line made of them.

/// Whether a line asks for the top of the picture (`{\an8}`).
bool isTopPlaced(String raw) => _braces(raw).any(RegExp(r'\\an[789]').hasMatch);

/// The parts of [s] between braces.
Iterable<String> _braces(String s) sync* {
  var at = 0;
  while (true) {
    final open = s.indexOf('{', at);
    final close = open < 0 ? -1 : s.indexOf('}', open);
    if (close < 0) return;
    yield s.substring(open, close);
    at = close + 1;
  }
}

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
  if (_braces(text).any(RegExp(r'\\p[1-9]').hasMatch)) return null;
  // Whatever stands between braces is an order or a note, never shown.
  return _toVtt(_styled(text, '{').replaceAll(RegExp(r'\\[Nn]'), '\n').replaceAll(r'\h', ' '));
}

final _overrideStyle = RegExp(r'\\([ibu])([01])(?![0-9])');
final _tagName = RegExp(r'^(i|b|u|em|strong|s|strike|font|span|br)\b', caseSensitive: false);

/// [s] with its parts between braces, those that begin with [opening],
/// replaced by the italics, bold and underline they ask for.
String _styled(String s, String opening) {
  final out = StringBuffer();
  var at = 0;
  while (true) {
    final open = s.indexOf(opening, at);
    final close = open < 0 ? -1 : s.indexOf('}', open);
    if (close < 0) break;
    out.write(s.substring(at, open));
    for (final m in _overrideStyle.allMatches(s.substring(open, close))) {
      out.write(m[2] == '1' ? '<${m[1]}>' : '</${m[1]}>');
    }
    at = close + 1;
  }
  out.write(s.substring(at));
  return out.toString();
}

String? _toVtt(String raw) {
  final styled = _styled(raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n').replaceAll('\u0000', ''), r'{\');
  final out = StringBuffer();
  var last = 0;
  var open = styled.indexOf('<');
  while (open >= 0) {
    // Up to the next "<" or ">": only the latter makes it a tag.
    final next = styled.indexOf(RegExp('[<>]'), open + 1);
    if (next < 0) break;
    if (styled[next] == '<') {
      open = next;
      continue;
    }
    var name = styled.substring(open + 1, next).trimLeft();
    final slash = name.startsWith('/') ? '/' : '';
    if (slash.isNotEmpty) name = name.substring(1).trimLeft();
    final tag = _tagName.firstMatch(name)?[1]!.toLowerCase();
    if (tag != null) {
      out
        ..write(_escape(styled.substring(last, open)))
        ..write(switch (tag) {
          'i' || 'em' => '<${slash}i>',
          'b' || 'strong' => '<${slash}b>',
          'u' => '<${slash}u>',
          'br' => '\n',
          _ => '',
        });
      last = next + 1;
    }
    open = styled.indexOf('<', next + 1);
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
