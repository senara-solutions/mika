# mika#3178 — scinder `test-dispatch-lib.sh` : **vol 5/7**, les familles 16 à 20

- **Issue :** senara-solutions/mika#3178 (`Refs #3174, #3177`)
- **Branche :** `test/3178/dispatch-lib-scinder-test-dispatch-lib`
- **Base mesurée : `305885cd`** — `main`, le merge du vol 4 (PR #3189). La branche précédente a été
  supprimée par ce merge ; celle-ci repart de la base.
- **Vol courant : le vol 5.** Les vols 1 à 4 sont mergés : `b60bd55d` (PR #3183, l'ossature,
  128 lignes écrites), `8de06d66` (PR #3186, familles 1 à 5, 155 écrites / 5 363 déplacées),
  `3849d757` (PR #3187, familles 6 à 10, 84 écrites / 3 838 déplacées), `305885cd` (PR #3189,
  familles 11 à 15, 159 écrites / 2 761 déplacées). Ce plan succède à
  `docs/plans/2026-11-28-002-…-plan.md`, qui reste en place comme document du vol 4 ; la table des
  25 familles du plan `2026-11-26-003` en est reconduite sans re-découpage.
- **Label portant le plafond :** `loop-substrate` (200 tours).

## Ce que ce plan est : un vol **à produire**, et non un relevé

Le vol 4 était le relevé d'un travail déjà sur la branche. Le vol 5 ne l'est pas : **rien n'est
extrait**, la branche est à la base, et le dev-pilot fait les cinq extractions, les cinq en-têtes,
le câblage, les compteurs et AC5. Le gabarit est celui des vols 2 à 4 ; ce qui change d'un vol à
l'autre, ce sont les plages et les dépendances qui se révèlent à l'exécution.

Ce groom n'extrait rien, ne lance aucune suite, ne produit aucun `diff` et ne touche aucun fichier
sous `skills/`. Il écrit ce fichier, re-mesure ses frontières en lecture seule, et s'arrête.

## Les cinq familles du vol 5

Frontières de la table du § *Découpage retenu* du plan `2026-11-26-003`, re-mesurées en lecture
seule sur l'agrégat à la base `305885cd` (voir § *Ce que la re-mesure a établi* ci-dessous).
Corps et queue à extraire par le `sed` de D1(a) ; en-têtes à écrire par `Write`.

| # | suite | plage sur l'agrégat | lignes de plage | queue | en-tête estimé |
|---|---|---|---|---|---|
| 16 | `test_dispatch_lib_token_parity_2608.sh` | 11403–12249 | 847 | 11 | ≈ 18 |
| 17 | `test_dispatch_lib_push_remote_2626.sh` | 12250–12975 | 726 | 11 | ≈ 18 |
| 18 | `test_dispatch_lib_plan_size_gate_2636.sh` | 12976–13910 | 935 | 11 | ≈ 18 |
| 19 | `test_dispatch_lib_per_flight_bound_2693.sh` | 13911–14618 | 708 | 11 | ≈ 18 |
| 20 | `test_dispatch_lib_arch_disposition_2641.sh` | 14619–15134 | 516 | 11 | ≈ 18 |

**Lignes déplacées : 3 732 de plage + 5 × 11 de queue = 3 787.** Le chiffre est celui du corps du
ticket, et la re-mesure le confirme. Aucun compteur `PASS` / `SKIPPED` n'est connu d'avance pour ces
cinq familles : les cinq sont **à relever**, et c'est la totalité d'AC2 pour ce vol.

La queue 19070–19080 est le bloc de résumé de l'agrégat — les onze lignes qui impriment `Results:`
et rendent le code de sortie. Chaque suite en reçoit une copie, comme aux vols 2 à 4.

### Ce que la re-mesure a établi

La seule classe de défaut à chercher à la relecture est **une frontière tombée dans un
here-document** : un `sed -n 'N,Mp'` qui coupe au milieu d'un `<<'EOF'` produit un fichier dont le
here-document n'est pas terminé, et la suite meurt au chargement sans rien dire d'utile. Les six
frontières du vol (11403, 12250, 12976, 13911, 14619, 15135) ont été lues une par une en lecture
seule sur l'agrégat à `305885cd` :

| frontière | ce qui s'y lit | ce qui précède | verdict |
|---|---|---|---|
| 11403 | bandeau `# ====` du bloc **mika#2608** (parité par site, AC3/AC4) | `fi` + ligne vide (fin du bloc mika#2194) | nette |
| 12250 | bandeau du bloc **mika#2626** (`_push_branch` et la ref de suivi) | `fi` + ligne vide (fin d'un contrôle négatif) | nette |
| 12976 | bandeau du bloc **mika#2636** (site de production de `## Taille estimée`, S1–S16) | `assert_contains` + ligne vide | nette |
| 13911 | bandeau du bloc **mika#2693** (la borne par vol, en tours) | `assert_eq` + ligne vide (table d'exceptions vide) | nette |
| 14619 | bandeau du bloc **mika#2641** (disposition d'architecte relancée) | `assert_eq` + ligne vide (table X1 vide) | nette |
| 15135 | bandeau du bloc **mika#2701**, famille 21 — part au vol 6 | `assert_eq` + ligne vide | nette |

Chaque frontière est un bandeau de commentaire `# ====` précédé d'une ligne vide et d'une fin
d'assertion ou d'un `fi` : **aucune ne tombe dans un here-document**, et les cinq plages sont
extractibles telles quelles. La queue a été relue au même titre : **19070** est la ligne
`# --- Summary ---` et **19080** le `exit 0` final, soit bien onze lignes, et l'agrégat compte
**19 080 lignes pour 1 041 743 octets**. Relevé par lecture seule, sans extraction ni redirection.

Ce relevé n'est **pas** une preuve d'auto-suffisance — voir le § suivant.

### Les dépendances : une connue, les autres à nommer à l'exécution

**Une plage contiguë n'est pas forcément auto-suffisante.** Aux trois vols d'extraction, des
dépendances entre familles sont apparues **à l'exécution**, jamais à la relecture, et au vol 4 elles
venaient de familles **déjà parties au vol précédent** — donc invisibles dans l'agrégat courant.
Référence :
`docs/solutions/test-failures/scinder-une-suite-une-plage-contigue-nest-pas-auto-suffisante-2026-11-27.md`.

| dépendance | état |
|---|---|
| `REPO_ROOT`, lu par la famille 18 (agrégat l. 13004, `T2636_PLAN=…`) | **déjà promu** dans `tests/lib-dispatch-lib-suite.sh` **l. 135** depuis le vol 3, dont le commentaire d'amont dit lui-même qu'il « sert aussi les vols 4 à 6 » — vérifié à ce groom, rien à faire |
| toute autre | **inconnue, et c'est normal** : elle se nommera au premier lancement |

La méthode, non négociable, est celle de la série : **lancer chaque famille extraite avant de la
croire.** Un `rc=127`, une `unbound variable` sous `set -u`, une `command not found` ou un bloc
`Results:` absent **nomme** la dépendance manquante. Deux remèdes sont admis, et seulement ceux-là :

1. **promouvoir la ligne dans `tests/lib-dispatch-lib-suite.sh`** — le remède du vol 3, à préférer
   quand la définition est courte et d'intérêt général (une variable, un chemin) ;
2. **une bibliothèque `tests/lib-dispatch-lib-<nom>-fixtures.sh`** remplie par `sed … >>` — le
   remède des vols 2 et 4, à préférer quand la définition est un bloc de fonctions à déplacer mot
   pour mot.

Le nom de la bibliothèque n'est pas libre : **claude-pilot#328** n'admet que
`skills/bundled/_shared/tests/lib-dispatch-lib-<nom>-fixtures.sh`, en `>>` seulement. C'est pourquoi
une bibliothèque de sondes s'appelle `…-fixtures.sh`. **Un troisième nom serait un arrêt à déclarer,
pas un geste à contourner** (corps du ticket, mika#3122 règle 1).

## Ordre de commit

1. **`cargo build -p mika-cli --bin mika`** — avant tout lancement de suite. Mesuré au vol 3 : sans
   `target/debug/mika`, les familles rendent des échecs d'environnement, et l'une en rendait un de
   plus que l'agrégat sur la même plage. Sauter cette étape fabrique de faux `FAIL`.
2. **Les cinq extractions**, une par commande, dans l'ordre 16 → 20. Pour chacune : l'en-tête écrit
   par `Write`, puis la plage, puis la queue, chacune par un `sed -n 'N,Mp' … >>` — forme admise par
   **claude-pilot#325**. Pas de `sed` à plusieurs `-e`, pas de boucle `for` (§ *Formes refusées*).
   **Le gabarit d'en-tête est celui du vol 4**, relu à ce groom
   (`tests/test_dispatch_lib_fire_disposition.sh`, 20 lignes) : shebang, une ligne de titre, le
   résumé de ce que la famille couvre, **la plage d'origine et la base `305885cd` citées en clair**,
   `set -euo pipefail`, `_SUITE_DIR`, le `source` de l'ossature, puis le `source` d'une éventuelle
   bibliothèque avec le commentaire qui nomme la dépendance et son numéro de ligne d'origine. La
   plage citée dans l'en-tête est ce qui rend AC3 re-jouable un mois plus tard.
3. **Lancer chaque famille dès qu'elle est extraite**, avant de passer à la suivante, et relever ses
   trois compteurs. Une dépendance se traite ici, par l'un des deux remèdes du § ci-dessus, et pas
   plus tard : différer le lancement des cinq à la fin masque laquelle des cinq a cassé.
4. **`Makefile`** — cinq appels dans la cible `test` et cinq dans `test-dispatch-lib`, précédés
   d'une ligne de commentaire disant « vol 5/7, familles 16 à 20 » et pourquoi le câblage est direct
   (`check-suite-wiring.sh` ne voit pas un appel fait depuis le corps d'une autre suite —
   mika#2761). **Aucune entrée dans `scripts/suite-wiring.tsv`** : la comparaison du lint est
   bidirectionnelle, et une entrée pour une suite que la CI atteint la fait rougir.
5. **AC3** — pour chaque famille, un `diff` de la plage contre le corps de la suite, dans la **seule
   forme admise** : `sed -n 'N,Mp' <agrégat> | diff - <fichier>`, un seul tube par commande.
6. **AC5** — cinq faussages délibérés, un par suite, chacun mesuré sur le compteur `FAIL`
   (`n` → `n+1` → `n`), puis rétablis.
7. **Les portes** — `bash scripts/check-suite-wiring.sh`,
   `bash scripts/check-secrets.sh --changed origin/main`,
   `bash scripts/canonical-tokens-survey.sh --check`, `make verify-bundled-skills`,
   `bash scripts/verify-pipeline.sh origin/main`.
8. **Le corps de PR et la PR** (`Refs #3178`, jamais `Closes`).

**Plancher du vol :** les cinq suites extraites, lancées à `FAIL = 0` et câblées dans les deux
cibles — mergeable seul. AC3 et AC5 s'ajoutent sans interdépendance. Si une dépendance coûte plus
que prévu, **le plancher est de livrer moins de familles, pas de livrer des familles non lancées** :
une suite extraite et jamais exécutée est le seul produit que ce vol ne doit pas merger.

## L'agrégat ne change pas

La scission reste **additive** jusqu'au vol 7. À ce vol :

- `skills/bundled/_shared/test-dispatch-lib.sh` garde ses **19 080 lignes**, inchangé depuis le
  vol 1, et ses **deux appels** de `Makefile` ;
- `AGGREGATE_FROZEN_BYTES` ne change pas — le contrôle **P** du harnais de mika#3179 reste vert par
  construction ;
- `git diff origin/main -- skills/bundled/_shared/dispatch-lib.sh` reste **vide** (D3 réservée) ;
- l'appel à `scripts/check-pilot-turn-ceiling-labels.sh`, fait depuis le corps de l'agrégat, garde
  donc son appelant sans qu'on y touche.

## La limite du bac à sable, déclarée et non contournée

Aux vols 3 et 4, **`make test-dispatch-lib` a été refusé par la politique de permission** du bac à
sable de dispatch. Le câblage s'atteste donc par les trois voies que le corps du ticket nomme :
`check-suite-wiring.sh` (`unwired=0`), le lancement des suites une par une avec leurs compteurs, et
la CI, qui appelle cette cible **hors du bac à sable** (`ci.yml:85`). Ce n'est pas un repli obtenant
le même accès par un autre outil (mika#3122 règle 1) : la cible reste câblée et reste appelée, par
l'appelant qui en a le droit. **Ce refus se déclare dans le corps de PR et ne se contourne pas.**

## Fire-Disposition

Ce vol livre **cinq détecteurs** : les cinq suites d'assertions. Une éventuelle bibliothèque de
dépendances n'en serait pas un — elle ne porte aucune assertion. L'option retenue est
**(a) exception nommée en allowlist**, et **l'ensemble des exceptions est vide**, par mesure :

- **pas d'entrée dans `scripts/suite-wiring.tsv`** — les cinq suites sont câblées directement dans
  les deux cibles du `Makefile`, donc atteintes par la CI ; une entrée les ferait rougir, le lint
  étant bidirectionnel (mika#2092, mika#2578) ;
- **pas d'entrée dans `LARGE_FILE_ALLOWLIST`** — hors périmètre, et sans objet : la plus grosse
  suite de ce vol est la famille 18 à 935 lignes de plage, du même ordre que la famille 13 du vol 4
  (940 lignes, ≈ 5 % du `LARGE_FILE_LIMIT`). AC1 tient avec deux ordres de grandeur de marge ;
- **pas de relève de `AGGREGATE_FROZEN_BYTES`** — § *L'agrégat ne change pas* ci-dessus ;
- **aucune exception pour un échec d'environnement** — le remède est à l'étape 1 de l'ordre de
  commit (`cargo build`), jamais dans une allowlist. Une suite qui échoue parce que `mika` n'est pas
  bâti n'est pas une violation à exempter, c'est une étape sautée.

**Les deux assertions auto-nettoyantes :**

1. `scripts/check-suite-wiring.sh` (lint `suite-wiring-lint`) rougit dès qu'une des cinq suites perd
   son appelant — c'est le détecteur qui tient le câblage d'AC4 dans le temps. L'invariant qui mord
   est **`unwired=0`**. Le relevé d'après-vol 4 sert de point de départ et le `|D|` attendu monte de
   cinq ; il **se relève, ne se suppose pas**, et une bibliothèque neuve y ajouterait 1 sans changer
   `unwired=0`.
2. `scripts/test-check-dispatch-lib-aggregate-frozen.sh` (contrôle **P**) rougit si
   `AGGREGATE_FROZEN_BYTES` cesse d'égaler la taille réelle de l'agrégat — donc si un vol le fait
   maigrir sans le déclarer.

**Un détecteur qui deviendra vacant, et il est traité au vol 7, pas ici.**
`crates/mika-agent/src/bundled_skills.rs::test_support_dirs_exclude_test_files` affirme
`!skills_dir.join("_shared").join("test-dispatch-lib.sh").exists()`. Le jour où l'agrégat disparaît,
elle passera au vert **par absence de sujet**. Ce vol ne la touche pas : l'agrégat existe encore, et
l'assertion mord encore.

**AC5 est l'armement**, et son instrument est le compteur `FAIL`, pas le code de sortie : sur une
suite déjà rouge, un code non nul serait vrai sans rien prouver.

## Taille estimée

Comptage par **D2(b)** (tranchée par l'opérateur le 2026-11-27, corps de mika#3178) : la borne mord
sur les **lignes écrites**, non sur les 3 787 lignes déplacées mot pour mot par le `sed` de D1(a),
qui ne traversent ni le contexte du modèle ni sa rédaction.

| livrable | lignes de code (hors `docs/`) |
|---|---|
| 5 en-têtes de suite sous `skills/bundled/_shared/tests/` (≈ 18 chacun) | 90 |
| `Makefile` — câblage des 5 suites dans `test` et `test-dispatch-lib` + commentaires | 14 |
| en-tête d'une éventuelle bibliothèque `tests/lib-dispatch-lib-<nom>-fixtures.sh` (provision) | 58 |
| lignes déplacées par `sed` (hors borne, D2(b)) | 0 |

Total estimé : 162 lignes
Plafond de tours : 200 (loop-substrate)
Borne par vol : 429 lignes estimées — (200 − 27 − 30) × 9 / 3

**Pourquoi ce vol tient.** 162 lignes écrites, loin sous la borne de 429, et sous le seuil par PR de
1 000. Les 90 lignes d'en-tête sont de la **copie de gabarit** : les quinze en-têtes des vols 2 à 4
ont la même forme (shebang, `set -euo pipefail`, `source` de l'ossature, titre, `main`). La provision
de 58 lignes pour une bibliothèque est l'inconnue du vol, et elle est **provisionnée haute** : si
aucune dépendance n'apparaît, le total réel tombe à 104.

Le coût réel est en **tours**, et il est borné par la mesure des vols 2 à 4 : cinq extractions
(3 gestes chacune : en-tête, plage, queue), cinq lancements intercalés, un câblage, cinq `diff`
d'AC3, cinq faussages d'AC5, cinq portes et la fin de pipeline — de l'ordre de 50 à 60 tours de
production. Le vol 2, de volume comparable, a tenu. La marge sert aux dépendances : chacune coûte
un diagnostic, une extraction supplémentaire et un relancement.

**Les sept vols, pour mémoire :** lignes écrites 128 (réel), 155 (réel), 84 (réel), 159 (réel),
**162 (estimé)**, ≈ 84, ≈ 130 — chacune sous la borne de 429 ; lignes déplacées 0, 5 363 (réel),
3 838 (réel), 2 761 (réel), **3 787 (mesuré)**, 3 990, 0.

Tracked in: senara-solutions/mika#3178 — le ticket reste ouvert jusqu'au vol 7 et porte les vols 6
et 7 ; la table du § *État de la série* de son corps en est l'ordre de marche, et le vol 7 est le
seul à écrire `Closes #3178`.

## Décisions réservées à l'opérateur, et ce vol n'en pratique aucune moitié

**D3 — les mentions de `test-dispatch-lib.sh` dans les commentaires de `dispatch-lib.sh`** (31 au
relevé des vols 2 et 3). Le corps du ticket la réserve explicitement : « D3 … se tranche par
l'opérateur avant le groom du vol 7 ». Elle **ne porte pas sur le vol 5**, et ce vol ne la tranche
ni ne l'anticipe : `git diff origin/main -- skills/bundled/_shared/dispatch-lib.sh` doit rester
**vide**, et c'est une ligne de la Definition of Done. La redire ici ne la rendrait pas plus
tranchée (mika#3122 règle 2).

**D1 et D2 sont tranchées et ce plan les applique sans les relitiger.** D1 = D1(a) : une permission
nommée et bornée dans la politique `claude-pilot`, hors de ce dépôt, donc le mot-pour-mot est prouvé
par construction ; D1(c) reste écarté. D2 = D2(b) : la borne porte sur les lignes écrites, et un
dépassement n'est pas accepté.

**Aucun refus de permission n'est contourné par ce plan.** Les formes refusées au cours des vols 3
et 4 sont nommées parce qu'un refus est un arbitrage de l'opérateur matérialisé en code (mika#3122
règle 1), et **aucune n'est reprise** :

| geste refusé | ce que ce plan fait à la place |
|---|---|
| `sed` à plusieurs `-e` | un `sed -n 'N,Mp'` par commande — la seule forme que claude-pilot#325/#328 admettent |
| boucle `for` autour de `sed` | cinq extractions, une par commande, énumérées à l'ordre de commit |
| `echo "rc=${PIPESTATUS[0]}"` après un tube | rien : le code de retour se lit à l'invocation, pas par un `echo` d'après-tube |
| substitution de processus `<(…)`, **deux fois** — `diff - <(…)` puis `diff <(echo) -` | chacune a **arrêté une session**. Seule forme admise : `sed -n 'N,Mp' <agrégat> \| diff - <fichier>`, un seul tube par commande. C'est celle de l'étape 5 |
| `make test-dispatch-lib` dans le bac à sable | § *La limite du bac à sable* : déclarée au corps de PR, attestée par la CI, non contournée |
| une cible de `sed … >>` autre que les deux noms admis | **un arrêt à déclarer** — le dev-pilot s'arrête et remonte, il ne renomme pas pour passer |

Aucun programme jetable, aucune réécriture d'un geste refusé, aucune variante du même accès n'est
inscrite à ce plan.

## Risques

- **Une dépendance venue d'une famille déjà partie.** C'est le motif du vol 4, et le plus coûteux :
  la définition manquante n'est plus dans l'agrégat courant, donc elle est invisible à la relecture
  et ne se nomme qu'au lancement. Les familles 1 à 15 sont parties ; les cinq familles de ce vol
  peuvent lire n'importe laquelle de leurs définitions. La garde est l'étape 3 de l'ordre de commit
  — lancer chaque famille dès son extraction — et les deux remèdes admis. `REPO_ROOT` est la seule
  déjà réglée.
- **Un troisième nom de bibliothèque serait un arrêt.** Si une dépendance partagée ne tient ni dans
  l'ossature ni dans un `lib-dispatch-lib-<nom>-fixtures.sh`, le dev-pilot **s'arrête et déclare**.
  Chiffrage de l'alternative, pour l'opérateur : un ticket sur `claude-pilot` pour élargir la
  politique, soit un aller-retour hors de ce dépôt. Aucune réécriture du geste n'est inscrite ici.
- **Une frontière dans un here-document.** Re-mesurée à ce groom et écartée pour les six frontières
  du vol (§ *Ce que la re-mesure a établi*). Le symptôme, s'il revenait : la suite meurt au
  chargement, sans bloc `Results:`.
- **Les cinq compteurs sont inconnus.** Contrairement au vol 4, aucun n'est connu d'avance : AC2 est
  entièrement ouvert, et chacun des cinq est un fait à relever, jamais à déduire du nombre de lignes.
- **La double exécution allonge la CI.** L'agrégat et les suites exécutent les mêmes blocs jusqu'au
  vol 7 : ≈ +25 s par PR pour les 5 familles de ce vol, sur les deux cibles. Chiffré, temporaire, et
  c'est le prix de la voie qui n'exige aucune permission supplémentaire.
- **Les compteurs globaux comptent deux fois pendant la série.** `Results:` de l'agrégat reste
  inchangé et chaque suite rend sa part en plus. Aucun compteur global n'est donc un total de la
  série — ce que le relevé par famille rend explicite.

## Definition of Done

Du vol courant (vol 5) :

- [ ] `cargo build -p mika-cli --bin mika` est passé **avant** le premier lancement de suite.
- [ ] Les 5 suites de la table existent sous `skills/bundled/_shared/tests/`, corps et queue
      extraits mot pour mot par `sed`, en-têtes écrits.
- [ ] Les trois compteurs des 5 suites sont relevés dans le corps de PR, avec `FAIL = 0` sur les
      cinq, et leur somme `PASS` y figure.
- [ ] Toute dépendance apparue à l'exécution est nommée dans le corps de PR avec son remède —
      promotion dans `tests/lib-dispatch-lib-suite.sh`, ou bibliothèque
      `tests/lib-dispatch-lib-<nom>-fixtures.sh` remplie en `>>`.
- [ ] Les 5 `diff` d'AC3 sont revenus exacts et la commande figure au corps de PR.
- [ ] 5 faussages d'AC5, chacun mesuré sur le compteur `FAIL` (`n` → `n+1` → `n`), notés dans le
      corps de PR.
- [ ] Les 5 suites sont câblées directement dans `test` et `test-dispatch-lib` ; **aucune entrée**
      dans `scripts/suite-wiring.tsv`.
- [ ] `bash scripts/check-suite-wiring.sh` est vert et rapporte **`unwired=0`** ; le `|D|`/`|C|`
      relevé est inscrit au corps de PR tel que mesuré.
- [ ] `bash scripts/check-secrets.sh --changed origin/main`,
      `bash scripts/canonical-tokens-survey.sh --check`, `make verify-bundled-skills` et
      `bash scripts/verify-pipeline.sh origin/main` sont verts.
- [ ] Le corps de PR déclare le **refus de `make test-dispatch-lib`** dans le bac à sable, et les
      trois voies par lesquelles le câblage s'atteste malgré lui.
- [ ] `AGGREGATE_FROZEN_BYTES` est **inchangée**, l'agrégat garde ses 19 080 lignes et ses deux
      appels de `Makefile`.
- [ ] `git diff origin/main -- skills/bundled/_shared/dispatch-lib.sh` est **vide** (D3 réservée).
- [ ] Les plans des vols 1 à 4, présents parce qu'ils viennent de `main`, sont **inchangés**.
- [ ] Le corps de PR déclare qu'AC1, AC3 (clause « blocs retirés ») et AC6 ne seront vrais qu'au
      vol 7, et porte `Refs #3178` — **jamais** `Closes #3178`.

De la série (vols 6 et 7, un vol à la fois) :

- [ ] Les 25 suites existent, chacune sous 1 500 lignes.
- [ ] Au vol 7 : toutes les mentions re-ciblées, l'agrégat supprimé, le trio de gel de mika#3179
      retiré en le citant, `test_support_dirs_exclude_test_files` re-ciblée sur un chemin survivant
      et non vacante, la cible `test-dispatch-lib` gardant son nom, et **D3 tranchée** par
      l'opérateur à son groom.

## Acceptance criteria

- **AC1.** `skills/bundled/_shared/test-dispatch-lib.sh` n'existe plus, ou n'est plus qu'un
  lanceur de quelques lignes. Aucune suite sous `skills/bundled/_shared/` ne dépasse 50 % de
  `LARGE_FILE_LIMIT`.
- **AC2. Non-perte, prouvée sur le même commit.** La somme des PASS des nouvelles suites égale le
  PASS de l'ancienne, et de même pour SKIPPED, avec FAIL = 0 des deux côtés. Le corps de PR cite
  les deux comptes.
- **AC3. Déplacement prouvé.** Pour chaque famille, la concaténation des blocs retirés, comparée
  par `diff` au corps de sa nouvelle suite (ossature exclue), ne montre que les lignes d'ossature
  retirées. La commande figure dans le corps de PR.
- **AC4. Câblage.** `make test-dispatch-lib` lance toutes les nouvelles suites.
  `bash scripts/check-suite-wiring.sh`, le survey d'inventaire canonique en mode `--check` et
  `bash scripts/check-secrets.sh --changed origin/main` sont verts.
- **AC5. Rouge avant.** Une assertion de chaque nouvelle suite est volontairement faussée et la
  suite rend un code non nul, puis est rétablie. La séquence est notée dans le corps de PR.
- **AC6. Références.** Plus aucune mention de `test-dispatch-lib.sh` ne désigne un bloc qui n'y
  est plus (`git grep` cité dans le corps de PR).

**Comment les six AC se distribuent.** AC2, AC3 (clause « déplacement »), AC4 et AC5 sont vérifiés
**à chaque vol**, sur les familles de ce vol. Pour le vol 5, les quatre sont **entièrement ouverts** :
rien n'est extrait à l'ouverture du vol. La commande d'AC3 qui va au corps de PR est

```
sed -n '<début>,<fin>p' skills/bundled/_shared/test-dispatch-lib.sh \
  | diff - skills/bundled/_shared/tests/test_dispatch_lib_<famille>.sh
```

AC4 est tenu sous la réserve du § *La limite du bac à sable* : la cible est câblée et appelée, par
un appelant hors du bac. AC1 est mesuré d'avance mais n'est pleinement vrai qu'au vol 7 pour sa
première clause, l'agrégat restant entier jusque-là ; AC3 (clause « blocs retirés ») et AC6 sont
dans le même cas.
