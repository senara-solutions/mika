# mika#3178 — scinder `test-dispatch-lib.sh` : **vol 6/7**, les familles 19 et 21 à 25

- **Issue :** senara-solutions/mika#3178 (`Refs #3174, #3177`)
- **Branche :** `test/3178/dispatch-lib-scinder-test-dispatch-lib`
- **Base mesurée : `1d86254e`** — `main`, le merge du vol 5 (PR #3190). La branche précédente a été
  supprimée par ce merge ; celle-ci repart de la base.
- **Vol courant : le vol 6, dernier vol d'extraction.** Les vols 1 à 5 sont mergés : `b60bd55d`
  (PR #3183, l'ossature, 128 lignes écrites), `8de06d66` (PR #3186, familles 1 à 5, 155 écrites /
  5 363 déplacées), `3849d757` (PR #3187, familles 6 à 10, 84 / 3 838), `305885cd` (PR #3189,
  familles 11 à 15, 159 / 2 761), `1d86254e` (PR #3190, familles 16 à 18 et 20, 151 / 3 073). Ce
  plan succède à `docs/plans/2026-11-29-001-…-plan.md`, qui reste en place comme document du vol 5 ;
  la table des 25 familles du plan `2026-11-26-003` en est reconduite sans re-découpage.
- **Label portant le plafond :** `loop-substrate` (200 tours).

## Ce que ce plan est : un vol **à produire**, et non un relevé

Rien n'est extrait à l'ouverture du vol : la branche est à la base, et le dev-pilot fait les cinq
extractions, les cinq en-têtes, les deux promotions de dépendance connues, le câblage, les compteurs
et AC5. Le gabarit est celui des vols 2 à 5 ; ce qui change d'un vol à l'autre, ce sont les plages
et les dépendances qui se révèlent à l'exécution.

**Le vol 6 est le dernier vol d'extraction.** Après lui, les 25 familles vivent hors de l'agrégat,
qui tourne encore en double jusqu'au vol 7. Une seule singularité le distingue des quatre vols
d'extraction précédents : **deux familles partent dans le même fichier** (§ *Le fichier A*).

Ce groom n'extrait rien, ne lance aucune suite, ne produit aucun `diff` et ne touche aucun fichier
sous `skills/`. Il écrit ce fichier, re-mesure ses frontières en lecture seule, et s'arrête.

## Les six familles du vol 6, en cinq fichiers

Frontières de la table du § *Découpage retenu* du plan `2026-11-26-003`, re-mesurées en lecture
seule sur l'agrégat à la base `1d86254e` (voir § *Ce que la re-mesure a établi*). Corps et queue à
extraire par le `sed` de D1(a) ; en-têtes à écrire par `Write`.

| fichier | famille | suite | bloc d'origine | plage sur l'agrégat | lignes de plage | queue | en-tête estimé |
|---|---|---|---|---|---|---|---|
| **A** | 19 | `test_dispatch_lib_plan_size_flight_2693_2701.sh` | mika#2693 — la seconde borne, par vol et en tours | 13911–14618 | 708 | 11 | ≈ 26 |
| **A** | 21 | *(même fichier, à la suite de la 19)* | mika#2701 — PORTE 3, la ligne `plan_size_estimate` | 15135–16423 | 1 289 | — | — |
| **B** | 22 | `test_dispatch_lib_revise_termination_2077.sh` | mika#2077 — honnêteté de terminaison du pilote de REVISE (V1–V15) | 16424–16893 | 470 | 11 | ≈ 18 |
| **C** | 23 | `test_dispatch_lib_branch_resume_2976.sh` | mika#2976 — la porte de reprise de branche (T1–T6) | 16894–17701 | 808 | 11 | ≈ 18 |
| **D** | 24 | `test_dispatch_lib_unparsed_retry_2996.sh` | mika#2996 — chaque relance UNPARSED porte le plan en revue | 17702–18751 | 1 050 | 11 | ≈ 18 |
| **E** | 25 | `test_dispatch_lib_launch_gate_3121.sh` | mika#3121 — la porte de lancement, sur de vraies fixtures (V1–V6) | 18752–19069 | 318 | 11 | ≈ 18 |

Les cinq noms suivent la convention des **dix-neuf** suites `test_dispatch_lib_*` déjà sous
`skills/bundled/_shared/tests/` — `test_dispatch_lib_<sujet>_<ticket>.sh` — relevée à ce groom, et
leur compte confirme la série : 5 + 5 + 5 + 4 pour les vols 2 à 5. Le nom
de **A** est celui que le corps du ticket propose, et il se range à côté de
`test_dispatch_lib_plan_size_gate_2636.sh` (vol 5), dont il est la suite thématique : le gate, puis la
borne par vol et sa porte de mesure.

**Lignes déplacées : 4 643 de plage + 5 × 11 de queue + 2 de `_t2636_field` = 4 700.** Le chiffre
est celui du corps du ticket. Aucun compteur `PASS` / `SKIPPED` n'est connu d'avance pour ces six
familles : les six sont **à relever**, et c'est la totalité d'AC2 pour ce vol.

La queue 19070–19080 est le bloc de résumé de l'agrégat — les onze lignes qui impriment `Results:`
et rendent le code de sortie. Chaque suite en reçoit une copie, comme aux vols 2 à 5. **Le fichier A
n'en reçoit qu'une**, après ses deux plages : c'est un fichier, donc un résumé.

Aucune suite de ce vol n'approche AC1 : la plus grosse est A à 1 997 lignes de plage, soit de
l'ordre de 10 % du `LARGE_FILE_LIMIT`.

## Le fichier A : pourquoi les familles 19 et 21 partent ensemble

Ce n'est pas un choix de confort, c'est une mesure du vol 5 (corps de #3190, § « La famille 19 »),
et le corps du ticket la reconduit. Deux liens, non un :

1. **Le détecteur `X1` de la famille 19** (mika#2707, agrégat l. 14581-14582) lit **deux fenêtres**
   de `"$0"`. La seconde court du bandeau `# mika#2701` (PORTE 3) au bandeau
   `dispatch-lib parse toujours` (l. 15136-15506) — **cette fenêtre est dans la famille 21**.
2. **La famille 21 appelle `_t2693_bound_probe`**, définie par la famille 19 (agrégat l. 13938,
   appelée l. 15214-15215).

Le lien est donc **bidirectionnel** : aucun ordre d'extraction en deux fichiers ne le dénoue. La
seule autre voie serait de **re-cibler le détecteur**, ce qui réécrirait une assertion — interdit
par le périmètre du ticket (« les blocs sont déplacés mot pour mot : aucune assertion réécrite,
ajoutée ou retirée »). Elle **n'est pas retenue, et il n'y a donc rien à trancher ici** : la
décision est déjà portée par le corps du ticket, ce plan l'applique.

**La famille 20 est déjà partie au vol 5**, ce qui est précisément ce qui rend A possible : la plage
13911–14618 et la plage 15135–16423 sont séparées sur l'agrégat par la famille 20 (14619–15134), et
c'est pour cela que A se construit en **deux `sed` concaténés**, non en une plage unique.

Construction de A, dans l'ordre, par la permission en place (claude-pilot#325, qui admet `>` **et**
`>>` sur ce motif de cible) :

1. l'en-tête, écrit par `Write` ;
2. `sed -n '13911,14618p' skills/bundled/_shared/test-dispatch-lib.sh >> <A>` — la famille 19 ;
3. `sed -n '15135,16423p' skills/bundled/_shared/test-dispatch-lib.sh >> <A>` — la famille 21 ;
4. `sed -n '19070,19080p' skills/bundled/_shared/test-dispatch-lib.sh >> <A>` — la queue.

Quatre commandes, un `sed -n 'N,Mp'` chacune. Pas de `sed` à plusieurs `-e`, pas de boucle `for`
(§ *Décisions réservées*, table des gestes refusés).

### Ce que la fenêtre élargie de A ne change pas, et c'est mesuré

Trois lectures de la famille 19 (agrégat l. 14405, 14412, 14581), portant **quatre assertions**,
prennent la fenêtre qui va du bandeau `# mika#2693` (la **seconde** borne) au premier bandeau
`# mika#2641` qui suit. Sur l'agrégat, elle s'arrête à l. 14620, l'en-tête de la famille 20 ; **dans
A, aucun bandeau `# mika#2641` ne suit**, et la fenêtre court jusqu'à la fin du fichier — 2 007
lignes au lieu de 708.

Le vol 5 l'a mesuré sur une simulation du fichier (`sed -n '13911,14618p'` et
`sed -n '15135,16423p'` concaténés à la queue). Les quatre assertions restent vertes :

| assertion | ligne d'origine | ce que la mesure donne sur A |
|---|---|---|
| V6 contre-vacuité | 14405 | non vide |
| V6 hermétisme | 14412 | 0 appel `gh` hors commentaire |
| X1 contre-vacuité | 14581-14584 | `oui\|oui` |
| X1 sur les plafonds | 14581-14582 | ni 57 (`T2707_FLOOR` = 27 + 30) ni 42 (`T2707_UNDER`) en littéral : 0 et 0 |

**Aucune ligne ne change** : la fenêtre élargie ne fait que relire la famille 21 une seconde fois, et
les quatre prédicats sont des contre-vacuités et des comptes-à-zéro, que l'élargissement ne peut pas
faire basculer dans ce sens. Deux obligations en découlent pour le dev-pilot :

- **il le confirme en lançant A** — la mesure du vol 5 est une simulation, pas le fichier ; c'est
  l'étape 3 de l'ordre de commit, et le compteur `FAIL` de A est la preuve ;
- **l'en-tête de A le dit en commentaire**, avec les deux plages d'origine et la base `1d86254e`,
  pour que la raison du regroupement survive au vol 7 et à la relecture d'un mois.

C'est la **quatrième classe de symptôme** de la série — un scan dont la portée dépasse sa plage,
découverte au vol 5 — et le fichier A est son remède, pris d'avance au lieu d'être subi à
l'exécution.

## Ce que la re-mesure a établi

La seule classe de défaut à chercher à la relecture est **une frontière tombée dans un
here-document** : un `sed -n 'N,Mp'` qui coupe au milieu d'un `<<'EOF'` produit un fichier dont le
here-document n'est pas terminé, et la suite meurt au chargement sans rien dire d'utile. Les huit
frontières du vol ont été lues une par une **en lecture seule** sur l'agrégat à `1d86254e`, sans
extraction ni redirection :

| frontière | ce qui s'y lit | ce qui précède | verdict |
|---|---|---|---|
| 13911 | bandeau `# ===` du bloc **mika#2693** (la seconde borne, par vol et en tours) | `assert_eq` + ligne vide (table `T2636_SOURCE_SCAN_ALLOWLIST` vide) | nette |
| 14618 | ligne vide — **fin de la famille 19** ; 14619 ouvre le bandeau **mika#2641**, la famille 20 **déjà partie au vol 5** | `assert_eq` (table `T2707_FLOOR_LITERAL_ALLOWLIST` vide) | nette |
| 15135 | bandeau du bloc **mika#2701** (PORTE 3, la ligne `plan_size_estimate` porte la borne par vol) | `assert_eq` mika#2996 + ligne vide | nette |
| 16423 | ligne vide — **fin de la famille 21** ; 16424 ouvre **mika#2077** | `fi` (fin du tiers `mika#2194` du lecteur bash) | nette |
| 16894 | bandeau **mika#2077** → **mika#2976** (porte de reprise de branche) | `rm -rf "$T2077_REGROOT"` + ligne vide | nette |
| 17702 | bandeau **mika#2996** (relance UNPARSED) | `done` + ligne vide (fin de la boucle `_t2976_label`) | nette |
| 18752 | bandeau **mika#3121** (porte de lancement) | `done` + ligne vide (fin de la boucle OR6/OR7) | nette |
| 19070 | `# --- Summary ---` — début de la queue | `assert_not_contains` mika#3121 + ligne vide | nette |

Chaque frontière est un bandeau de commentaire `# ===` précédé d'une ligne vide et d'une fin
d'assertion, d'un `fi`, d'un `done` ou d'un `rm` : **aucune ne tombe dans un here-document**, et les
six plages sont extractibles telles quelles. La queue a été relue au même titre : **19070** est la
ligne `# --- Summary ---` et **19080** le `exit 0` final, soit bien onze lignes. L'agrégat compte
**19 080 lignes**, inchangé depuis le vol 1.

**Les deux dépendances connues ont été relues au même passage**, et elles sont où le corps du ticket
les dit : `T2636_SUW_SRC` est bien à la **l. 13005** et lit `DISPATCH_LIB`, déjà dans l'ossature ;
`_t2636_field` occupe les **l. 13171-13172**, la première étant son commentaire d'intention (« Le
champ 3 est du stderr libre — multiligne, pouvant contenir des `|` »), la seconde la définition. Le
`sed -n '13171,13172p'` prend donc le commentaire **avec** la fonction, ce qui est voulu. Noter que la
**l. 13173** définit `_t2636_err()`, hors plage : si une des deux familles l'appelait, le symptôme
serait de la classe 1 au lancement, et le remède le même `>>` étendu d'une ligne.

Ce relevé n'est **pas** une preuve d'auto-suffisance — voir le § suivant.

## Les dépendances : deux connues et réglées d'avance, les autres à nommer à l'exécution

**Une plage contiguë n'est pas forcément auto-suffisante.** Aux quatre vols d'extraction, des
dépendances entre familles sont apparues **à l'exécution**, jamais à la relecture, et souvent elles
venaient de familles **déjà parties à un vol précédent** — donc invisibles dans l'agrégat courant.
Référence :
`docs/solutions/test-failures/scinder-une-suite-une-plage-contigue-nest-pas-auto-suffisante-2026-11-27.md`.

Au vol 6, **les familles 1 à 18 et 20 sont parties** : c'est le plus large amont de la série, donc le
risque le plus haut, et c'est la raison pour laquelle le corps du ticket en a nommé quatre d'avance.

| dépendance | lue par | état et remède |
|---|---|---|
| `_t2636_field` (agrégat l. 13171-13172, famille 18, partie au vol 5) | familles 19 et 21 | **à extraire** par `sed -n '13171,13172p' … >>` vers `tests/lib-dispatch-lib-shared-probes-fixtures.sh`, la bibliothèque de sondes du vol 4 — 2 lignes **déplacées**, pas écrites |
| `T2636_SUW_SRC` (agrégat l. 13005, famille 18, partie au vol 5) | famille 19 (l. 14266) | **à promouvoir** dans `tests/lib-dispatch-lib-suite.sh`, comme le vol 5 l'avait fait avant de retirer la 19 de son périmètre. Elle lit `DISPATCH_LIB`, **déjà dans l'ossature** : la promotion est d'une ligne |
| `REPO_ROOT` | famille 24 (l. 18352) | **déjà promu** dans l'ossature au vol 3 — rien à faire |
| corpus `M2194_*` | famille 24 | **déjà promu** au vol 5 — rien à faire |
| `_mika2496_logical_invocations` | famille 19 | **déjà dans la bibliothèque de sondes** (vol 5) — rien à faire |
| toute autre | — | **inconnue, et c'est normal** : elle se nommera au premier lancement |

Les deux premières lignes sont du travail de ce vol, et elles sont **à faire sans attendre le
symptôme** : elles sont déjà diagnostiquées. Les trois suivantes sont des vérifications, pas des
gestes — **à confirmer au lancement, pas à supposer**.

La méthode, non négociable, est celle de la série : **lancer chaque fichier extrait avant de le
croire.** Quatre classes de symptôme sont connues :

1. **la bruyante** — `rc=127`, `unbound variable` sous `set -u`, `command not found` ;
2. **la discrète à compteur** — un `FAIL` de plus, `actual:` vide ;
3. **la muette du vol 5** — deux lignes de titre, puis la mort **sans message ni bloc `Results:`**,
   parce que le `command not found` part dans un stderr avalé. C'est la plus coûteuse à diagnostiquer
   et la seule qui ressemble à un succès partiel ;
4. **le scan hors plage** — § *Le fichier A* ci-dessus, pris d'avance pour les familles 19 et 21.

Deux remèdes sont admis, et seulement ceux-là :

1. **promouvoir la ligne dans `tests/lib-dispatch-lib-suite.sh`** — le remède des vols 3 et 5, à
   préférer quand la définition est courte et d'intérêt général (une variable, un chemin). C'est
   celui de `T2636_SUW_SRC` ;
2. **une bibliothèque `tests/lib-dispatch-lib-<nom>-fixtures.sh`** remplie par `sed … >>` — le
   remède des vols 2, 4 et 5, à préférer quand la définition est un bloc de fonctions à déplacer mot
   pour mot. C'est celui de `_t2636_field`, qui rejoint la bibliothèque de sondes **existante**.

Le nom de la bibliothèque n'est pas libre : **claude-pilot#328** n'admet que
`skills/bundled/_shared/tests/lib-dispatch-lib-<nom>-fixtures.sh`, en `>>` seulement. **Un troisième
nom serait un arrêt à déclarer, pas un geste à contourner** (corps du ticket, mika#3122 règle 1).

## Ordre de commit

1. **`cargo build -p mika-cli --bin mika`** — avant tout lancement de suite. Mesuré au vol 3 : sans
   `target/debug/mika`, les familles rendent des échecs d'environnement, et l'une en rendait un de
   plus que l'agrégat sur la même plage. Sauter cette étape fabrique de faux `FAIL`.
2. **Les deux dépendances connues, avant la première extraction** : `T2636_SUW_SRC` promue dans
   `tests/lib-dispatch-lib-suite.sh` (une ligne + un commentaire d'amont la datant), et
   `_t2636_field` extraite par `sed -n '13171,13172p' … >>` vers
   `tests/lib-dispatch-lib-shared-probes-fixtures.sh`. Les faire d'abord évite de diagnostiquer deux
   fois un symptôme déjà nommé.
3. **Les cinq extractions, dans l'ordre A → B → C → D → E.** A **d'abord**, parce qu'il porte la
   singularité du vol et que c'est le fichier à ne pas découvrir sous contrainte de budget. Pour
   chacune : l'en-tête écrit par `Write`, puis la ou les plages, puis la queue, chacune par un
   `sed -n 'N,Mp' … >>` — forme admise par **claude-pilot#325**. **A prend quatre commandes** (§ *Le
   fichier A*), B à E en prennent trois. **Le gabarit d'en-tête est celui des vols 4 et 5** : shebang,
   une ligne de titre, le résumé de ce que la famille couvre, **la plage d'origine et la base
   `1d86254e` citées en clair**, `set -euo pipefail`, `_SUITE_DIR`, le `source` de l'ossature, puis
   le `source` d'une éventuelle bibliothèque avec le commentaire qui nomme la dépendance et son
   numéro de ligne d'origine. La plage citée dans l'en-tête est ce qui rend AC3 re-jouable un mois
   plus tard. **L'en-tête de A porte en plus** ses deux plages et le commentaire de la fenêtre
   élargie.
4. **Lancer chaque fichier dès qu'il est extrait**, avant de passer au suivant, et relever ses trois
   compteurs. Une dépendance se traite ici, par l'un des deux remèdes, et pas plus tard : différer
   les cinq lancements à la fin masque lequel des cinq a cassé. Pour A, c'est aussi la confirmation
   des quatre assertions du § *Ce que la fenêtre élargie de A ne change pas*.
5. **`Makefile`** — cinq appels dans la cible `test` et cinq dans `test-dispatch-lib`, précédés d'une
   ligne de commentaire disant « vol 6/7, familles 19 et 21 à 25 » et pourquoi le câblage est direct
   (`check-suite-wiring.sh` ne voit pas un appel fait depuis le corps d'une autre suite —
   mika#2761). **Aucune entrée dans `scripts/suite-wiring.tsv`** : la comparaison du lint est
   bidirectionnelle, et une entrée pour une suite que la CI atteint la fait rougir.
6. **AC3** — six comparaisons pour cinq fichiers, dans la **seule forme admise** :
   `sed -n 'N,Mp' <agrégat> | diff - <fichier>`, **un seul tube par commande**. Le fichier A en prend
   **deux** (`13911,14618` puis `15135,16423`), et chacune ne montre que des lignes **ajoutées** —
   en-tête, autre famille, queue — **aucune ligne `<`**. B à E en prennent une chacun.
7. **AC5** — cinq faussages délibérés, un par fichier, chacun mesuré sur le compteur `FAIL`
   (`n` → `n+1` → `n`), puis rétablis.
8. **Les portes** — `bash scripts/check-suite-wiring.sh`,
   `bash scripts/check-secrets.sh --changed origin/main`,
   `bash scripts/canonical-tokens-survey.sh --check`, `make verify-bundled-skills`,
   `bash scripts/verify-pipeline.sh origin/main`.
9. **Le corps de PR et la PR** (`Refs #3178`, jamais `Closes`).

**Plancher du vol :** les cinq fichiers extraits, lancés à `FAIL = 0` et câblés dans les deux cibles
— mergeable seul. AC3 et AC5 s'ajoutent sans interdépendance. Si une dépendance coûte plus que
prévu, **le plancher est de livrer moins de familles, pas de livrer des familles non lancées** : un
fichier extrait et jamais exécuté est le seul produit que ce vol ne doit pas merger.

**Si le budget presse**, le pilote s'arrête **à une frontière de fichier**, ouvre la PR sur les
fichiers déjà lancés et prouvés, et nomme le reste au vol 7 (ligne `Tracked in:` du corps de PR).
**A ne se coupe pas** : les familles 19 et 21 partent ensemble ou pas du tout. L'ordre A → E place
donc la singularité du vol du côté sûr de toute coupe.

## L'agrégat ne change pas

La scission reste **additive** jusqu'au vol 7. À ce vol :

- `skills/bundled/_shared/test-dispatch-lib.sh` garde ses **19 080 lignes**, inchangé depuis le
  vol 1, et ses **deux appels** de `Makefile` ;
- `AGGREGATE_FROZEN_BYTES` ne change pas — le contrôle **P** du harnais de mika#3179 reste vert par
  construction ;
- `git diff origin/main -- skills/bundled/_shared/dispatch-lib.sh` reste **vide** (D3 réservée) ;
- l'appel à `scripts/check-pilot-turn-ceiling-labels.sh`, fait depuis le corps de l'agrégat, garde
  donc son appelant sans qu'on y touche.

Après ce vol, les 25 familles vivent **hors** de l'agrégat, qui tourne encore en double. Le retrait
est le travail du vol 7, pas de celui-ci.

## La limite du bac à sable, déclarée et non contournée

Aux vols 3 à 5, **`make test-dispatch-lib` a été refusé par la politique de permission** du bac à
sable de dispatch. Le câblage s'atteste donc par les trois voies que le corps du ticket nomme :
`check-suite-wiring.sh` (`unwired=0`), le lancement des suites une par une avec leurs compteurs, et
la CI, qui appelle cette cible **hors du bac à sable** (`ci.yml:85`). Ce n'est pas un repli obtenant
le même accès par un autre outil (mika#3122 règle 1) : la cible reste câblée et reste appelée, par
l'appelant qui en a le droit. **Ce refus se déclare dans le corps de PR et ne se contourne pas.**

## Fire-Disposition

Ce vol livre **cinq détecteurs** : les cinq fichiers d'assertions. Les deux dépendances réglées
d'avance n'en sont pas — ni `T2636_SUW_SRC` dans l'ossature ni `_t2636_field` dans la bibliothèque de
sondes ne porte d'assertion. L'option retenue est **(a) exception nommée en allowlist**, et
**l'ensemble des exceptions est vide**, par mesure :

- **pas d'entrée dans `scripts/suite-wiring.tsv`** — les cinq fichiers sont câblés directement dans
  les deux cibles du `Makefile`, donc atteints par la CI ; une entrée les ferait rougir, le lint
  étant bidirectionnel (mika#2092, mika#2578) ;
- **pas d'entrée dans `LARGE_FILE_ALLOWLIST`** — hors périmètre, et sans objet : le plus gros fichier
  de ce vol est A à 1 997 lignes de plage, soit ≈ 10 % du `LARGE_FILE_LIMIT`. AC1 tient avec un ordre
  de grandeur de marge ;
- **pas de relève de `AGGREGATE_FROZEN_BYTES`** — § *L'agrégat ne change pas* ci-dessus ;
- **aucune exception pour la fenêtre élargie de A** — les quatre assertions concernées restent
  vertes par mesure (§ *Ce que la fenêtre élargie de A ne change pas*), confirmée au lancement. Une
  assertion verte n'a pas d'exception à recevoir ; si l'une rougissait au lancement, le geste serait
  un **arrêt déclaré**, jamais une exemption — la re-cibler réécrirait une assertion, ce que le
  périmètre interdit ;
- **aucune exception pour un échec d'environnement** — le remède est à l'étape 1 de l'ordre de commit
  (`cargo build`), jamais dans une allowlist. Une suite qui échoue parce que `mika` n'est pas bâti
  n'est pas une violation à exempter, c'est une étape sautée.

**Les deux assertions auto-nettoyantes :**

1. `scripts/check-suite-wiring.sh` (lint `suite-wiring-lint`) rougit dès qu'un des cinq fichiers perd
   son appelant — c'est le détecteur qui tient le câblage d'AC4 dans le temps. L'invariant qui mord
   est **`unwired=0`**. Le relevé d'après-vol 5 sert de point de départ et le `|D|` attendu monte de
   cinq ; il **se relève, ne se suppose pas**.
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
sur les **lignes écrites**, non sur les 4 700 lignes déplacées mot pour mot par le `sed` de D1(a),
qui ne traversent ni le contexte du modèle ni sa rédaction.

| livrable | lignes de code (hors `docs/`) |
|---|---|
| en-tête du fichier **A** (2 plages + commentaire de la fenêtre élargie) | 26 |
| 4 en-têtes de suite **B à E** sous `skills/bundled/_shared/tests/` (≈ 18 chacun) | 72 |
| `Makefile` — câblage des 5 suites dans `test` et `test-dispatch-lib` + commentaires | 14 |
| `tests/lib-dispatch-lib-suite.sh` — promotion de `T2636_SUW_SRC` + commentaire d'amont | 3 |
| `tests/lib-dispatch-lib-shared-probes-fixtures.sh` — commentaire d'amont de `_t2636_field` | 3 |
| provision pour une dépendance inconnue (en-tête de bibliothèque ou promotion) | 25 |
| lignes déplacées par `sed`, dont les 2 de `_t2636_field` (hors borne, D2(b)) | 0 |

Total estimé : 143 lignes
Plafond de tours : 200 (loop-substrate)
Borne par vol : 429 lignes estimées — (200 − 27 − 30) × 9 / 3

**Pourquoi ce vol tient.** 143 lignes écrites, à un tiers de la borne de 429, et loin sous le seuil
par PR de 1 000. Les 98 lignes d'en-tête sont de la **copie de gabarit** : les dix-neuf en-têtes des
vols 2 à 5 ont la même forme (shebang, `set -euo pipefail`, `source` de l'ossature, titre, `main`),
et A n'en diffère que par huit lignes de commentaire. Les deux dépendances connues coûtent 6 lignes
écrites parce que leurs remèdes sont **des lignes à déplacer et un fichier qui existe déjà** — ni
l'ossature ni la bibliothèque de sondes n'est à créer. La provision de 25 lignes est l'inconnue du
vol ; si aucune dépendance nouvelle n'apparaît, le total réel tombe à 118.

Le coût réel est en **tours**, et c'est lui qui est serré, non les lignes. Mesure des vols
comparables : le vol 5 a pris **152 tours** pour 5 fichiers — dont un retiré en cours de vol — et 4
dépendances diagnostiquées. Le vol 6 a le même nombre de fichiers, **aucun retrait prévu**, et deux
dépendances **déjà diagnostiquées** : la charge est comparable, la marge mince. Décompte attendu :
cinq extractions (3 gestes chacune, 4 pour A), cinq lancements intercalés, deux remèdes connus, un
câblage, **six** `diff` d'AC3, cinq faussages d'AC5, cinq portes et la fin de pipeline. La marge sert
aux dépendances inconnues : chacune coûte un diagnostic, une extraction supplémentaire et un
relancement. Le § *Plancher du vol* dit ce qui cède si elle s'épuise, et A est placé hors d'atteinte
de toute coupe.

**Les sept vols, pour mémoire :** lignes écrites 128 (réel), 155 (réel), 84 (réel), 159 (réel), 151
(réel), **143 (estimé)**, ≈ 130 — chacune sous la borne de 429 ; lignes déplacées 0, 5 363, 3 838,
2 761, 3 073, **4 700 (mesuré)**, 0.

Tracked in: senara-solutions/mika#3178 — le ticket reste ouvert jusqu'au vol 7, qui est le seul à
écrire `Closes #3178` ; la table du § *État de la série* de son corps en est l'ordre de marche. Le
vol 7 porte la clôture : re-ciblage des mentions (AC6), retrait de l'agrégat et de ses deux appels
(AC1), retrait du trio de gel de mika#3179, re-ciblage de
`test_support_dirs_exclude_test_files`, et **D3 tranchée par l'opérateur à son groom**.

## Décisions réservées à l'opérateur, et ce vol n'en pratique aucune moitié

**D3 — les mentions de `test-dispatch-lib.sh` dans les commentaires de `dispatch-lib.sh`** (31 au
relevé des vols 2 et 3). Le corps du ticket la réserve explicitement : « D3 … se tranche par
l'opérateur avant le groom du vol 7 ». Elle **ne porte pas sur le vol 6**, et ce vol ne la tranche
ni ne l'anticipe : `git diff origin/main -- skills/bundled/_shared/dispatch-lib.sh` doit rester
**vide**, et c'est une ligne de la Definition of Done. La redire ici ne la rendrait pas plus
tranchée (mika#3122 règle 2).

**Le regroupement des familles 19 et 21 n'est pas une décision ouverte.** Le corps du ticket la porte
déjà — « il n'est pas retenu, et il n'y a donc rien à trancher » au sujet du re-ciblage du détecteur.
Ce plan l'applique et ne la relitige pas (§ *Le fichier A*).

**D1 et D2 sont tranchées et ce plan les applique sans les relitiger.** D1 = D1(a) : une permission
nommée et bornée dans la politique `claude-pilot`, hors de ce dépôt, donc le mot-pour-mot est prouvé
par construction ; D1(c) reste écarté. D2 = D2(b) : la borne porte sur les lignes écrites, et un
dépassement n'est pas accepté.

**Aucun refus de permission n'est contourné par ce plan.** Les formes refusées au cours des vols 3
à 5 sont nommées parce qu'un refus est un arbitrage de l'opérateur matérialisé en code (mika#3122
règle 1), et **aucune n'est reprise** :

| geste refusé | ce que ce plan fait à la place |
|---|---|
| `sed` à plusieurs `-e` | un `sed -n 'N,Mp'` par commande — la seule forme que claude-pilot#325/#328 admettent |
| boucle `for` autour de `sed` | les extractions sont énumérées une par une à l'ordre de commit (quatre commandes pour A, trois pour B à E) |
| `echo "rc=${PIPESTATUS[0]}"` après un tube | rien : le code de retour se lit à l'invocation, pas par un `echo` d'après-tube |
| substitution de processus `<(…)`, **deux fois** — `diff - <(…)` puis `diff <(echo) -` | chacune a **arrêté une session**. Seule forme admise : `sed -n 'N,Mp' <agrégat> \| diff - <fichier>`, un seul tube par commande. C'est celle de l'étape 6 |
| `make test-dispatch-lib` dans le bac à sable | § *La limite du bac à sable* : déclarée au corps de PR, attestée par la CI, non contournée |
| une cible de `sed … >>` autre que les deux noms admis | **un arrêt à déclarer** — le dev-pilot s'arrête et remonte, il ne renomme pas pour passer |

Aucun programme jetable, aucune réécriture d'un geste refusé, aucune variante du même accès n'est
inscrite à ce plan.

## Risques

- **Le plus large amont de la série.** Les familles 1 à 18 et 20 sont parties : une définition
  manquante n'est **plus dans l'agrégat courant**, donc invisible à la relecture, et ne se nomme
  qu'au lancement. C'est le motif des vols 4 et 5, et le plus coûteux. Quatre dépendances sont déjà
  nommées (§ *Les dépendances*) ; la garde pour les autres est l'étape 4 de l'ordre de commit —
  lancer chaque fichier dès son extraction — et les deux remèdes admis.
- **La fenêtre élargie de A.** Mesurée verte sur une simulation au vol 5, et **non sur le fichier**.
  Si une des quatre assertions rougissait au lancement de A, le geste est un **arrêt déclaré** : la
  re-cibler réécrirait une assertion, ce que le périmètre interdit, et aucune autre voie n'existe en
  deux fichiers (le lien est bidirectionnel). Chiffrage pour l'opérateur, si le cas se présentait :
  soit un amendement du périmètre autorisant le re-ciblage d'un détecteur, soit le report de A au
  vol 7 avec son diagnostic. **Aucune des deux n'est pratiquée par ce plan.**
- **Un troisième nom de bibliothèque serait un arrêt.** Si une dépendance partagée ne tient ni dans
  l'ossature ni dans un `lib-dispatch-lib-<nom>-fixtures.sh` existant, le dev-pilot **s'arrête et
  déclare**. Chiffrage de l'alternative, pour l'opérateur : un ticket sur `claude-pilot` pour élargir
  la politique, soit un aller-retour hors de ce dépôt. Aucune réécriture du geste n'est inscrite ici.
- **Une frontière dans un here-document.** Re-mesurée à ce groom (§ *Ce que la re-mesure a établi*).
  Le symptôme, s'il revenait : la suite meurt au chargement, sans bloc `Results:` — la classe muette.
- **Les six compteurs sont inconnus.** Aucun n'est connu d'avance : AC2 est entièrement ouvert, et
  chacun est un fait à relever, jamais à déduire du nombre de lignes. A rend **un seul** triplet de
  compteurs pour deux familles — le corps de PR le dit, pour que la somme d'AC2 reste lisible.
- **La marge de tours est mince.** 152 tours au vol 5 pour une charge comparable, sur un plafond de
  200. Le § *Plancher du vol* est la soupape, et elle coupe **à une frontière de fichier**, jamais au
  milieu de A.
- **La double exécution allonge la CI.** L'agrégat et les suites exécutent les mêmes blocs jusqu'au
  vol 7 : ≈ +30 s par PR pour les 6 familles de ce vol, sur les deux cibles. Chiffré, temporaire, et
  c'est le prix de la voie qui n'exige aucune permission supplémentaire. **Le vol 6 est le pic** : la
  double exécution est maximale juste après lui, et le vol 7 la supprime d'un coup.
- **Les compteurs globaux comptent deux fois pendant la série.** `Results:` de l'agrégat reste
  inchangé et chaque suite rend sa part en plus. Aucun compteur global n'est donc un total de la
  série — ce que le relevé par famille rend explicite.

## Definition of Done

Du vol courant (vol 6) :

- [ ] `cargo build -p mika-cli --bin mika` est passé **avant** le premier lancement de suite.
- [ ] `T2636_SUW_SRC` est promue dans `tests/lib-dispatch-lib-suite.sh` et `_t2636_field` est
      extraite en `>>` vers `tests/lib-dispatch-lib-shared-probes-fixtures.sh`, **avant** la première
      extraction.
- [ ] Les 5 fichiers de la table existent sous `skills/bundled/_shared/tests/`, corps et queue
      extraits mot pour mot par `sed`, en-têtes écrits ; **le fichier A porte les familles 19 et 21**,
      ses deux plages d'origine et le commentaire de la fenêtre élargie.
- [ ] Les trois compteurs des 5 fichiers sont relevés dans le corps de PR, avec `FAIL = 0` sur les
      cinq, et leur somme `PASS` y figure. Le corps dit que A rend un triplet pour deux familles.
- [ ] Les quatre assertions du § *Ce que la fenêtre élargie de A ne change pas* sont **confirmées au
      lancement de A**, et non reprises de la simulation du vol 5.
- [ ] Toute dépendance apparue à l'exécution est nommée dans le corps de PR avec son remède —
      promotion dans `tests/lib-dispatch-lib-suite.sh`, ou bibliothèque
      `tests/lib-dispatch-lib-<nom>-fixtures.sh` remplie en `>>`.
- [ ] Les **6** `diff` d'AC3 sont revenus exacts — **deux pour A** — chacun ne montrant que des
      lignes ajoutées et **aucune ligne `<`** ; la commande figure au corps de PR.
- [ ] 5 faussages d'AC5, chacun mesuré sur le compteur `FAIL` (`n` → `n+1` → `n`), notés dans le
      corps de PR.
- [ ] Les 5 fichiers sont câblés directement dans `test` et `test-dispatch-lib` ; **aucune entrée**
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
- [ ] Les plans des vols 1 à 5, présents parce qu'ils viennent de `main`, sont **inchangés**.
- [ ] Le corps de PR déclare qu'AC1, AC3 (clause « blocs retirés ») et AC6 ne seront vrais qu'au
      vol 7, et porte `Refs #3178` — **jamais** `Closes #3178`.
- [ ] Si le budget a imposé une coupe, elle est **à une frontière de fichier**, A est entier, et le
      reste est nommé au vol 7 par une ligne `Tracked in:` du corps de PR.

De la série (vol 7, le dernier) :

- [ ] Les 25 suites existent, chacune sous 50 % du `LARGE_FILE_LIMIT`.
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
**à chaque vol**, sur les familles de ce vol. Pour le vol 6, les quatre sont **entièrement ouverts** :
rien n'est extrait à l'ouverture du vol. La commande d'AC3 qui va au corps de PR est

```
sed -n '<début>,<fin>p' skills/bundled/_shared/test-dispatch-lib.sh \
  | diff - skills/bundled/_shared/tests/test_dispatch_lib_<famille>.sh
```

**Pour le fichier A, elle est passée deux fois** — `13911,14618` puis `15135,16423` — et chaque
passage ne montre que des lignes ajoutées (en-tête, autre famille, queue), **aucune ligne `<`**.
C'est la forme d'AC3 que le corps du ticket fixe pour un fichier à deux familles.

AC4 est tenu sous la réserve du § *La limite du bac à sable* : la cible est câblée et appelée, par
un appelant hors du bac. AC1 est mesuré d'avance mais n'est pleinement vrai qu'au vol 7 pour sa
première clause, l'agrégat restant entier jusque-là ; AC3 (clause « blocs retirés ») et AC6 sont
dans le même cas.
