# Sous-titres sur Chromecast : plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** le sous-titre choisi dans Bobine s'affiche sur le Chromecast pour les films et séries MKV / MP4.

**Architecture:** un lecteur par morceaux (`RangeReader`) lit l'index du fichier puis chaque réplique ; les répliques deviennent un WebVTT servi par `CastRelay` ; `ChromecastSession` déclare les pistes dans `LOAD` et les active par `EDIT_TRACKS_INFO`. `CastService` décide quand lire (pendant ou avant le film) et l'interface montre l'état.

**Tech Stack:** Dart pur pour `lib/cast/`, Flutter pour l'interface, aucune dépendance nouvelle.

**Spec:** `docs/superpowers/specs/2026-12-26-cast-sous-titres-design.md`

## Global Constraints

- Aucune erreur de sous-titres n'empêche le film de partir.
- Une requête à la fois chez le fournisseur ; requêtes de 1 Kio par réplique.
- Bornes : index ≤ 16 Mio, réplique ≤ 256 Kio, ≤ 20 000 répliques et ≤ 128 pistes par fichier.
- Textes de l'interface en français, tutoiement ; commentaires du code en anglais, comme le reste.
- `lib/cast/*` sauf `cast_service.dart` n'importe pas Flutter.

## Review Focus

1. Film changé ou cast arrêté pendant la lecture des sous-titres : la lecture s'arrête, rien n'arrive sur le film suivant (tâche 7).
2. Fournisseur qui ignore `Range` ou coupe en route : le film continue, un message l'explique (tâches 2 et 7).
3. Fichier sans index de sous-titres, ou pistes compressées en zlib (tâche 3).
4. Pistes image et texte mélangées : le numéro de piste du lecteur local tombe sur la bonne (tâches 3 et 7).
5. Fichier abîmé ou hostile (tailles absurdes) : erreur nette, ni blocage ni mémoire qui gonfle (tâches 3 et 4).

---

### Task 1: texte → WebVTT

**Files:** Create `lib/cast/subtitle_text.dart` ; Test `test/cast_subtitles_test.dart`

**Produces:**
- `class SubtitleCue { const SubtitleCue(Duration start, Duration end, String text, {bool top = false}); }`
- `String? srtToVtt(String raw)`, `String? assToVtt(String event)` : texte WebVTT échappé, null si rien à afficher
- `bool isTopPlaced(String raw)` : `{\an7}`, `{\an8}`, `{\an9}`
- `String webVtt(Iterable<SubtitleCue> cues)` : en-tête, tri par début, doublons retirés
- `class SubtitleException implements Exception { SubtitleException(String message); }`

- [ ] Tests : `<i>oui</i> & <font color="red">non</font> <3` → `<i>oui</i> &amp; non &lt;3` ; `{\an8}Haut` → `Haut` + `line:0` ; ASS `0,0,Default,,0,0,0,,Salut, toi\N{\i1}ici{\i0}` → `Salut, toi\nici` ; dessin `{\p1}m 0 0 l 1 1` → null ; lignes vides retirées dans une réplique ; horodatage `01:02:03.004`.
- [ ] Échec constaté, code, succès, commit.

### Task 2: lecture par morceaux

**Files:** Create `lib/cast/range_reader.dart` ; Test `test/cast_subtitles_test.dart`

**Produces:**
- `abstract class RangeReader { Future<Uint8List> read(int offset, int length); Future<int> size(); void close(); static RangeReader open(String target, {String? userAgent}); }` : `read` rend moins d'octets seulement en fin de fichier.

- [ ] Tests (serveur local) : morceau exact et User-Agent transmis ; redirection suivie une seule fois ; réponse 200 au lieu de 206 → `SubtitleException` sans lire tout le corps ; coupure → nouvel essai ; `close()` pendant une lecture → erreur, pas d'attente ; fichier local.
- [ ] Échec, code, succès, commit.

### Task 3: MKV

**Files:** Create `lib/cast/subtitle_file.dart` (types communs), `lib/cast/mkv_subtitles.dart` ; Create `test/fixtures/*.mkv` ; Test `test/cast_subtitles_test.dart`

**Produces:**
- `enum SubtitleKind { text, image, other }`
- `class SubtitleTrackInfo { int index; String? language; String? title; SubtitleKind kind; bool isDefault; }` : `index` = rang parmi les pistes de sous-titres, comme mpv (id − 1)
- `abstract class SubtitleFile { List<SubtitleTrackInfo> get tracks; Future<SubtitleCues> index(int track); Future<SubtitleCue?> read(...); static Future<SubtitleFile> open(RangeReader r); }`
- `Future<List<SubtitleCue>> readAll(int track, {Duration from, void Function(int done, int total)? onProgress, void Function(List<SubtitleCue>)? onFirstPart})`

- [ ] Tests sur de vrais fichiers (ffmpeg, mkvmerge, mkvmerge + zlib, pistes PGS/texte mélangées) : mêmes répliques que le SRT d'origine ; moins de 1,2 requête par réplique ; ordre de lecture à partir de `from` ; sans index → `SubtitleException` ; octets aléatoires et tailles géantes → `SubtitleException` en moins de 2 s.
- [ ] Échec, code, succès, commit.

### Task 4: MP4

**Files:** Create `lib/cast/mp4_subtitles.dart`, `test/fixtures/subs.mp4` ; Test `test/cast_subtitles_test.dart`

- [ ] Tests : `moov` au début et à la fin, mêmes répliques que le SRT ; tailles absurdes → `SubtitleException`.
- [ ] Échec, code, succès, commit.

### Task 5: Chromecast et relais

**Files:** Modify `lib/cast/cast_session.dart`, `lib/cast/chromecast.dart`, `lib/cast/relay.dart` ; Test `test/cast_protocols_test.dart`, `test/cast_service_test.dart`

**Produces:**
- `class CastTextTrack { int id; String url; String name; String language; }`
- `CastMedia(..., List<CastTextTrack> textTracks = const [], int? activeText, double textScale = 1)`
- `abstract class CastTextSession { Future<void> showText(int? id, {required double scale}); }`, implémenté par `ChromecastSession`
- `Future<String> CastRelay.publishText(Future<String?> Function() text, {required InternetAddress host})` : 200 `text/vtt; charset=utf-8`, 404 si null

- [ ] Tests : `LOAD` porte `tracks`, `activeTrackIds`, `textTrackStyle` ; `EDIT_TRACKS_INFO` avec `[id]` puis `[]` ; réponse `INVALID_REQUEST` → `CastException` ; l'origine de la télé est reprise dans `Access-Control-Allow-Origin`.
- [ ] Échec, code, succès, commit.

### Task 6: CastService

**Files:** Create `lib/cast/cast_subtitles.dart` ; Modify `lib/cast/cast_service.dart` ; Test `test/cast_service_test.dart`

**Produces:**
- `sealed class SubtitleChoice` : `SubtitleAuto()`, `SubtitleOff()`, `SubtitlePick(int index, {String? language})`
- `CastService(..., bool Function(PlayItem)? spareConnection, String Function()? subtitleLanguage, double Function()? subtitleScale, RangeReader Function(PlayItem)? readerFor)`
- `start(..., {Duration? start, SubtitleChoice subtitle = const SubtitleAuto()})`
- `CastSubtitles? get subtitles` (pistes, choix, état, avancement, message) ; `Future<void> selectSubtitle(int? index)` ; `void skipSubtitles()` ; `Future<void> setSubtitleScale()` ; `bool get canSubtitle`

- [ ] Tests : film lancé avant la fin de la lecture puis `showText` ; une connexion → lecture avant `load`, `activeText` dès le lancement ; `skipSubtitles` lance tout de suite ; désactiver / réactiver sans relire ; piste image → message et film lancé ; fournisseur sans `Range` → message et film lancé ; zapping pendant la lecture → plus une requête ensuite ; mode direct, DLNA et chaîne → aucune lecture ; langue gardée à l'épisode suivant.
- [ ] Échec, code, succès, commit.

### Task 7: interface

**Files:** Modify `lib/player/cast_view.dart`, `lib/player/player_screen.dart`, `lib/player/player_chrome.dart`, `lib/player/seek_preview.dart`, `lib/services.dart`, `README.md` ; Test `test/cast_view_test.dart`

- [ ] `CastSubtitlesPanel` : « Désactivés », une ligne par piste (image : grisée, « Image : Chromecast ne peut pas l'afficher »), taille ; ligne d'état et « Lancer sans sous-titres » dans `CastRemoteView` ; bouton « Sous-titres » et touche S pendant le cast Chromecast.
- [ ] Tests de widgets sur ces textes et sur les deux boutons.
- [ ] `flutter analyze` sans remarque, `flutter test` entier, commit, push.
