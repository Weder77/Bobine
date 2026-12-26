# Cast : les sous-titres sur Chromecast (films et séries)

*Design validé le 26/12/2026 dans la conversation (« Lancer films et séries »).*

## Pourquoi

Les sous-titres activés dans Bobine disparaissent quand on caste : le lecteur local, qui les dessine, s'arrête, et la télé ne reçoit que l'adresse de la vidéo. Le lecteur par défaut de Chromecast n'affiche pas les pistes contenues dans un MKV ou un MP4. But : regarder un film en VO sous-titrée sur la télé.

## Objectifs

- **Au lancement du cast**, le sous-titre actif dans Bobine suit sur la télé.
- **Pendant le cast**, un panneau permet de changer de langue, de désactiver, et de régler la taille, sans relancer le film.
- **Deux connexions possibles** chez le fournisseur : le film démarre tout de suite, les sous-titres arrivent peu après.
- **Une seule connexion** : Bobine les prépare avant de lancer, avec un bouton « Lancer sans sous-titres ».
- **Impossible** (sous-titres en image, fichier sans index, lecture refusée) : Bobine le dit et le film part quand même.

## Non-objectifs

- Chaînes en direct, replay et flux HLS ; télés DLNA (inchangées) ; pistes audio.
- Sous-titres en image (PGS, VobSub, DVB) : il faudrait réencoder la vidéo.
- Mode « Essayer en direct » : les sous-titres demandent que la vidéo passe par l'ordinateur (en-têtes CORS).

## Contraintes

- Ne jamais empêcher ni bloquer la lecture du film : toute erreur de sous-titres se résume à un message.
- Lire le strict nécessaire chez le fournisseur : l'index du fichier, puis chaque réplique (une petite requête chacune), une requête à la fois.
- Ne pas faire confiance au fichier : tailles et nombres bornés, pas de boucle sans fin.
- `lib/cast/` (hors `cast_service.dart`) reste sans Flutter : l'outil `tool/cast_test.dart` le compile.

## Approches

1. **Extraire les sous-titres et les envoyer à part en WebVTT** (retenu) : lecture par morceaux grâce à l'index du MKV ou du MP4, envoi par le relais, activation par le protocole Cast. Vérifié sur un MKV d'essai : 252 répliques sur 252, 0,07 % du fichier lu.
2. **Incruster dans l'image** : réencodage permanent, trop lourd, et Bobine n'embarque pas de quoi le faire. Écarté.
3. **Application Chromecast propre à Bobine** : ouvrirait la porte aux sous-titres en image, mais demande un compte développeur Google et un hébergement. Écarté.

## Choix faits pendant l'écriture

- **Même règle de connexion que la miniature au survol** : deuxième connexion permise si le fournisseur n'annonce pas de limite, ou si elle dépasse ce qui est utilisé (film + enregistrements).
- **Avec une seule connexion, changer pour une langue pas encore lue** relance le film là où il en est, après préparation : il n'y a pas d'autre moyen de lire le fichier.
- **Deux envois par langue** : les 10 prochaines minutes d'abord, le film entier ensuite. Chromecast ne relit pas une piste déjà reçue, et n'accepte pas de piste ajoutée après le lancement : chaque langue est donc déclarée deux fois.
- **Film suivant choisi pendant le cast** : la langue choisie est gardée ; sans choix, la langue préférée des Réglages, sinon la piste par défaut du fichier (comme le lecteur local).
- **Mise en forme** : italique, gras et souligné gardés ; polices, couleurs et placements ASS retirés, sauf « en haut de l'écran ».
