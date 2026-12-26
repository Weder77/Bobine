# Films d'essai pour les sous-titres du cast

32 secondes de mire en 64 × 36, faites avec ffmpeg et mkvmerge (aucun contenu tiers). Douze répliques françaises et douze anglaises.

- `subs_ffmpeg.mkv` : ffmpeg ; français en SRT, anglais en ASS (piste par défaut).
- `subs_mkvmerge.mkv` : mkvmerge ; une piste PGS (images), français en SRT, anglais en SRT compressé (zlib).
- `subs_noindex.mkv` : mkvmerge `--cues 0:none` ; français sans index.
- `subs_start.mp4`, `subs_end.mp4` : `mov_text`, `moov` au début ou à la fin.
- `subs_chapters.mp4` : `mov_text` et chapitres ; la référence de l'image à la piste des chapitres (`tref`) est rangée après `mdia`.
