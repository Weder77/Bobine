const Map<String, String> _languages = {
  'fr': 'Français',
  'fre': 'Français',
  'fra': 'Français',
  'en': 'Anglais',
  'eng': 'Anglais',
  'es': 'Espagnol',
  'spa': 'Espagnol',
  'de': 'Allemand',
  'ger': 'Allemand',
  'deu': 'Allemand',
  'it': 'Italien',
  'ita': 'Italien',
  'pt': 'Portugais',
  'por': 'Portugais',
  'ar': 'Arabe',
  'ara': 'Arabe',
  'tr': 'Turc',
  'tur': 'Turc',
  'nl': 'Néerlandais',
  'dut': 'Néerlandais',
  'nld': 'Néerlandais',
  'ja': 'Japonais',
  'jpn': 'Japonais',
  'ko': 'Coréen',
  'kor': 'Coréen',
  'zh': 'Chinois',
  'chi': 'Chinois',
  'zho': 'Chinois',
  'ru': 'Russe',
  'rus': 'Russe',
  'pl': 'Polonais',
  'pol': 'Polonais',
  'und': 'Indéterminée',
  'qaa': 'VO',
  'mul': 'Multiple',
};

/// French name of a language code of a film ("fre", "fr", "fr-CA").
String languageName(String? code) {
  if (code == null || code.isEmpty) return '';
  final c = code.toLowerCase();
  return _languages[c] ?? _languages[c.split('-').first] ?? code.toUpperCase();
}

/// The two-letter code of [code] when there is one: "fre", "fra" and "fr-CA"
/// are the same language, "fr". Null when the film does not tell.
String? languageTag(String? code) {
  final c = (code ?? '').trim().toLowerCase().split(RegExp('[-_]')).first;
  if (c.isEmpty || c == 'und' || c == 'mul' || c == 'qaa') return null;
  final name = _languages[c];
  if (name == null) return c;
  return _languages.entries.firstWhere((e) => e.value == name).key;
}

/// Name of an audio or subtitle track: "Français (SDH)".
String trackTitle({required String? language, required String? title, required String otherwise}) {
  final lang = languageName(language);
  final name = title?.trim() ?? '';
  if (lang.isNotEmpty && name.isNotEmpty && name.toLowerCase() != lang.toLowerCase()) return '$lang ($name)';
  if (lang.isNotEmpty) return lang;
  return name.isNotEmpty ? name : otherwise;
}
