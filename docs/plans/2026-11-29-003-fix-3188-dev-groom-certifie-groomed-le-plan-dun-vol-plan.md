# mika#3188 — un plan hérité de `main` n'est pas le produit de ce groom (vol 1/2)

- **Issue :** senara-solutions/mika#3188 — « dev-groom certifie GROOMED le plan d'un vol déjà mergé, hérité de main, quand le groom n'écrit aucun plan » (`bug`, `p1-important`, `ready`, `dispatch:loop`, `loop-substrate`)
- **Branche :** `fix/3188/dev-groom-certifie-groomed-le-plan-d-un`
- **Base mesurée :** `38852dbe` (`test(3178): les familles 19 et 21 à 25 quittent l'agrégat (vol 6/7) (#3191)`)
- **Vol courant :** vol 1 sur 2 — le correctif chez le producteur, plus AC1, AC4 et le garde-fou structurel de KTD1. Le vol 2 est nommé par `Tracked in:` en fin de section `## Taille estimée`.
- **Label portant le plafond :** `loop-substrate` (200 tours)

---

## Le fait, relu dans le code

Le corps du ticket pose la chaîne. Trois de ses cinq maillons se lisent directement
dans `skills/bundled/_shared/dispatch-lib.sh` à la base `38852dbe`, et c'est ce qui
permet de confiner le correctif.

**Maillon 1 — le producteur accepte un plan qu'il n'a pas produit.** En tête de
`_post_flight_recovery` (l. 8604-8640) :

```sh
VALID_PLAN=""
if [ "$SKILL" = "dev-groom" ] && [ -n "$WORKTREE_DIR" ] && [ -d "$WORKTREE_DIR" ]; then
    VALID_PLAN=$(_find_issue_plan) || VALID_PLAN=""
    …
fi
```

`_find_issue_plan` (l. 10088-10240) énumère `*-${ISSUE_NUM}-*-plan.md` sous le
worktree, filtre à `-size +500c`, `sort -r`, puis réfute par en-tête et classe par
slot de nom de fichier. Sur un ticket à vols, les plans des vols déjà mergés sont
dans le worktree **par héritage de `main`**. Un groom qui n'écrit rien voit donc
`VALID_PLAN` pointer le plan du vol précédent. C'est le site du défaut, et c'est
celui que le ticket désigne.

**Maillon 2 — la classe C est sautée.** Les deux chaînes de post-vol conditionnent
le refus de politique terminal par `[ -z "$VALID_PLAN" ]` (l. 8681 et l. 8908) :

```sh
if [ -n "$POLICY_DENY" ] && [ -z "$VALID_PLAN" ] && [ "$POLICY_DENY_LETHALITY" = "terminal" ]; then
```

`VALID_PLAN` non vide fait tomber dans la branche suivante, qui écrit
« HEAD unchanged on dev-groom re-dispatch — the plan for … is already committed (…).
Architect pass will determine outcome. » Le refus qui a tué la session n'est jamais
nommé. **L'ordre des conjoints de cette condition est porteur** : `test-dispatch-lib`
cherche la sous-chaîne littérale `if [ -n "$POLICY_DENY" ]` (Tests 13 et 14). Ce
plan ne touche pas cette ligne.

**Maillon 3 — l'architecte part sur ce plan.** `_iterate_groom_loop` (l. 12161-12172)
re-résout le plan par la même fonction :

```sh
plan_path=$(_find_issue_plan) || { _groom_warn "no issue-scoped plan file for $REPO#$ISSUE_NUM"; return 1; }
```

et `_write_canonical_callout` (l. 11801-11807) en fait de même avant d'écrire le
callout. Les deux sortent en non-zéro quand `_find_issue_plan` rend non-zéro, **avant
tout `_arch_ask`**.

### Le levier : les cinq appelants de `_find_issue_plan` sont tous sur le chemin dev-groom

Mesuré à la base `38852dbe` — les appels sont aux lignes 8628 (post-vol),
10852 (`_launch_revise_pilot`), 11698 (`_groom_plan_halt_gate`), 11804
(`_write_canonical_callout`) et 12169 (`_iterate_groom_loop`). **Aucun n'est dans la
porte `already_groomed`.** Cette porte (l. 5997-6034) passe par
`_committed_plan_on_branch`, qui lit le callout du corps via `_extract_plan_path` et
résout le blob sur `refs/dispatch-gate/<branch>` ; elle appelle ensuite
`_plan_provenance` (l. 6002) **pour décrire** et émet
`{"status":"auto_skipped","reason":"already_groomed",…,"provenance":"%s",…}`.

C'est ce fait qui réconcilie l'exigence du ticket avec KTD1 : un correctif confiné à
`_find_issue_plan` ne peut pas, par construction, changer le verdict de la porte
`already_groomed`. KTD1 est préservé **structurellement**, pas par discipline.

### Ce que le plan fait de `_plan_provenance`

Rien. Son doc-comment — « Describes, never decides. Deliberately NOT a gate
condition … blocking on inheritance would re-strand the tickets the gate exists to
protect (KTD1) » — **reste juste et reste intact**. Un ticket groomé normalement dont
la PR est mergée porte lui aussi son plan sur `main` ; transformer l'héritage en
condition de porte le re-bloquerait. Le présent plan ne révise pas KTD1 : il attaque
le producteur, en amont, là où « ce groom a-t-il produit ce plan ? » est la question
posée — et non « ce ticket a-t-il un plan ? », qui est la question de la porte.

---

## Ce que le vol 1 écrit

### 1. `_plan_is_inherited_unchanged <worktree> <chemin_absolu>` — nouvelle, près de `_find_issue_plan`

Prédicat pur, deux arguments, aucune globale lue. Rend 0 quand le fichier du worktree
est **identique octet pour octet** à sa version sur `origin/main`, 1 sinon **et dans
tous les cas non mesurables**. Même instrument que la mesure W de `_confront_launch_plan`,
déjà en production :

- `rel` = chemin relatif à la racine du worktree ; hors worktree ⇒ rend 1 ;
- `w` = `git -C <worktree> hash-object <chemin>` ; vide ⇒ rend 1 ;
- `bm` = `git -C <worktree> rev-parse --quiet --verify "origin/main:<rel>"` ; vide
  (pas de `origin/main`, ou chemin absent de `main`) ⇒ rend 1 ;
- `[ "$w" = "$bm" ]` ⇒ rend 0.

**Fail-open sur la non-mesure**, conformément à la doctrine du dépôt : on réfute sur
une preuve, jamais sur une absence. Un worktree sans `origin/main` (les suites
autonomes, un clone superficiel) continue de trouver ses plans comme avant.
`_fetch_main_ref_once` (l. 13255-13265) n'est **pas** appelé depuis ce prédicat : le
post-vol tourne après le vol, l'idiome de ce helper est déjà celui du `set -e`, et un
fetch depuis une fonction de découverte introduirait du réseau dans un chemin
aujourd'hui local. On lit `origin/main` tel qu'il est ; absent, on fail-open.

### 2. `FIND_ISSUE_PLAN_REQUIRE_PRODUCED` — la globale d'armement, opt-in

Le filtre ne s'applique que lorsque cette globale vaut `1`. Elle est armée au bras
`dev-groom` du `case` de `dispatch_claude_pilot` (l. 15026-15060), aux côtés de
`ENTRY_COMMAND="/mika-groom-plan-only"`. Pourquoi opt-in plutôt qu'inconditionnel :

- le périmètre du changement devient **lisible et grep-visible** — un seul site
  d'armement, et il nomme le skill ;
- `_launch_revise_pilot` et le chemin dev-pilot gardent le comportement d'aujourd'hui
  sans qu'il faille le démontrer ;
- la réversibilité est d'une ligne, ce qui compte sur un défaut de palier 1 du
  substrat de boucle.

C'est un choix d'ingénierie ordinaire, pas un arbitrage réservé : il n'ouvre aucune
option sur laquelle le ticket garde le silence.

### 3. Le filtre, **par candidat et dans les trois tiers**

C'est le point qui fait tenir AC1 **et** AC4 ensemble. Écarter « le plus récent » ne
suffit pas : le tier 2 (en-tête ancré sur 20 lignes) et le tier 3 (référence large sur
50 lignes) ramèneraient le même fichier hérité. Le prédicat est donc évalué pour
chaque candidat, aux trois tiers :

- **tier 1** — avant le classement `in_slot`/`off_slot` : un candidat hérité est
  retiré de l'énumération, exactement comme un candidat réfuté par en-tête ;
- **tier 2** et **tier 3** — même retrait avant acceptation du candidat.

Un plan écrit **ou modifié** par ce groom a un blob différent de celui de `main` : il
passe le filtre. Un plan hérité sans changement ne passe pas. C'est la définition que
le ticket donne de « produit de ce groom », et c'est AC4 : le plan du vol courant est
trouvé même quand les plans des vols précédents sont, eux, hérités.

### 4. `FIND_ISSUE_PLAN_INHERITED` — la globale de relevé

Même contrat que `FIND_ISSUE_PLAN_REFUTED` : globale, **sans `local`**, vidée à
l'entrée de `_find_issue_plan`, renseignée avec les noms de base des candidats écartés
pour héritage. Sans elle, le message en aval dirait « `_find_issue_plan` returned empty
… no filename match » alors qu'un fichier existe bel et bien dans le worktree, et
enverrait l'opérateur chasser un bug de découverte. Le relevé est la moitié utile du
correctif.

### 5. Les messages de diagnostic nomment l'héritage

En tête de `_post_flight_recovery`, à côté de `PLAN_REFUTED_NOTE`, une
`PLAN_INHERITED_NOTE` composée depuis `FIND_ISSUE_PLAN_INHERITED` — « NOTE: a plan
file DID match and was deliberately discarded because it is identical to its version
on origin/main, so it is not the product of this groom: <noms>. » Elle est annexée aux
**trois** sites de la seconde chaîne qui écrivent
`PIPELINE FAILURE: dev-groom: _find_issue_plan returned empty …` (l. 8934, 8939,
8944), par la même interpolation que `${PLAN_REFUTED_NOTE}`. Aucune condition n'est
touchée : seules les chaînes de message grandissent.

`_groom_plan_halt_gate` (l. 11659-11736) reste inchangé — plan introuvable y vaut
`return 0` par conception, et le vol ne passe pas par cette porte quand le post-vol a
déjà déclaré l'échec.

### 6. Les fixtures AC1 et AC4 dans `skills/bundled/_shared/tests/test_find_issue_plan.sh`

La suite désignée par le corps du ticket. Elle est autonome, déjà câblée dans les
cibles `test` et `test-dispatch-lib` du `Makefile` (l. 146), et **n'est pas un dépôt
git** aujourd'hui (`TMPROOT=$(mktemp -d)`, `WORKTREE_DIR="$TMPROOT"`). Il lui faut
donc un helper de fixture git local et léger :

```
_fip_git_fixture <dir>   # git init -q ; config user.* ; commit du contenu ;
                         # git update-ref refs/remotes/origin/main HEAD
```

`git update-ref refs/remotes/origin/main HEAD` est ce qui fait résoudre
`origin/main:<rel>` sans aucun remote ni réseau. On n'emprunte **pas**
`lib-dispatch-lib-groom-gate-fixtures.sh` (couple bare + clone `file://`) : cette
suite est autonome, la scission mika#3178 est en vol, et un couplage nouveau vers ses
bibliothèques est précisément ce qu'il ne faut pas créer cette nuit.

Trois assertions :

- **AC1** — un seul plan du ticket, identique à sa version sur `origin/main`,
  `FIND_ISSUE_PLAN_REQUIRE_PRODUCED=1` ⇒ `_find_issue_plan` rend **non-zéro et vide**,
  et `FIND_ISSUE_PLAN_INHERITED` nomme le fichier.
- **AC4** — deux plans : un ancien hérité, un neuf commité sur la branche ⇒ le neuf
  est rendu. Et une variante : le même plan hérité **puis modifié** dans le worktree
  ⇒ rendu (le filtre porte sur l'identité des octets, pas sur l'existence sur `main`).
- **Garde-fou KTD1 (moitié structurelle d'AC3)** — `declare -f _committed_plan_on_branch`
  ne contient pas `_find_issue_plan`, et `declare -f _plan_provenance` ne contient ni
  `FIND_ISSUE_PLAN_REQUIRE_PRODUCED` ni `return 1`. Cette assertion atterrit **avec le
  vol 1**, pas au vol 2 : elle est ce qui empêche un futur refactor de tirer le filtre
  dans la porte, et un garde-fou qui arrive après le changement qu'il garde ne garde
  rien.

Non-régression de forme : `FIND_ISSUE_PLAN_REQUIRE_PRODUCED` non armée ⇒ tous les cas
existants de la suite restent verts sans modification, ce qui est la propriété que
l'opt-in achète.

### Ordre de commit du vol 1

1. `_plan_is_inherited_unchanged` + les deux globales + le filtre aux trois tiers.
2. L'armement au bras `dev-groom`.
3. `PLAN_INHERITED_NOTE` et les trois annexes de message.
4. Le helper de fixture git + AC1 + AC4 + le garde-fou KTD1.

Plancher mergeable : les étapes 1 à 3. Le filtre sans ses tests ferme le défaut mesuré
mais n'est pas épinglé ; on ne s'arrête pas là volontairement, c'est le plancher de
repli si le vol se tend.

---

## La seconde porte en aval : ce que `_confront_launch_plan` aurait fait

Le corps du ticket demande de mesurer si la porte de lancement de mika#3121 aurait
arrêté le dev-pilot, et dit que le point 5 de la chaîne est « probablement trop fort ».
Mesure :

- **PR #3148 est mergée le 2026-11-23T18:42:26Z**, soit cinq jours avant l'incident du
  2026-11-28. Le code était donc dans `main` au moment des faits.
- `_confront_launch_plan` (l. 14334-14478) prend trois mesures : `W` (`hash-object` du
  worktree), `Bb` (`refs/dispatch-launch/<branch>:<path>`), `Bm`
  (`origin/main:<path>`). Sa confrontation B porte exactement le cas d'espèce :
  `elif [ "$bb" = "$bm" ]; then verdict="launch_plan_inherited_from_main"`.
- Le plan nommé par le callout du 28/11 (`2026-11-28-001-test-3178-…`) était mergé en
  `3849d757` et hérité sans changement : `Bb = Bm`, donc verdict
  `launch_plan_inherited_from_main` ⇒ bannière `STATUS=LAUNCH_PLAN_DIVERGED`, lue par
  `parse_dispatch_halt_status`. Et si la branche de lancement n'était pas encore sur
  `origin`, c'est `launch_plan_absent_on_origin` qui aurait mordu. **Halte dans les
  deux cas.**

**Donc le point 5 du ticket est à amender : la porte de consentement n'était pas la
seule à pouvoir retenir le dev-pilot.** Deux réserves, déclarées et non contournables
depuis le bac à sable :

1. **Déploiement (mika#2340).** `skills/bundled/` n'est jamais lu au runtime : la
   chaîne est rebuild → seed → read. La porte n'est vivante dans la boucle qu'après un
   `make deploy` postérieur au 2026-11-23. Je ne peux pas l'attester d'ici — ni le sha
   de `~/.mika/skills/.manifest-writer`, ni la date du dernier deploy ne sont lisibles
   depuis ce worktree.
2. **Relevé non lisible.** `_confront_launch_plan` écrit son verdict sur stderr
   (`[dispatch-lib] launch_plan_gate: repo=… verdict=… w=… bb=… bm=…`). Le relevé du
   dispatch de 14:08:03Z trancherait la réserve 1 en une ligne, mais les logs de l'hôte
   ne sont pas montés dans ce bac à sable. **Ce n'est pas une limite à contourner** : il
   n'y a pas d'autre chemin vers cette donnée qui ne soit une variante du même accès
   (mika#3122, point 1). Elle se lit côté opérateur, pas côté pilote.

**Et le défaut reste entier.** Même avec la porte de lancement vivante, le callout
GROOMED mensonger est **écrit dans le corps du ticket** et résout la parente : il
survit au refus en aval, il désigne un plan déjà livré, et il fait lire comme groomé un
vol qui n'a rien produit. Une porte en aval refuse un lancement ; elle ne retire pas
une certification. C'est pourquoi le correctif reste chez le producteur, et c'est
pourquoi ce ticket garde son palier.

---

## Fire-Disposition

Le vol livre des détecteurs — les assertions d'AC1, d'AC4 et le garde-fou KTD1, dont
le chemin de succès est « aucune violation trouvée ». La section est donc requise.

**Option retenue : (a) exception nommée en allowlist — avec un ensemble d'exceptions
VIDE PAR MESURE.** Les trois allowlists que ce vol pourrait avoir à toucher ne
reçoivent aucune entrée, et c'est une mesure, pas une intention :

- **`scripts/suite-wiring.tsv`** — aucune entrée. `test_find_issue_plan.sh` est déjà
  nommée par la cible `test` du `Makefile` (l. 146), que la CI atteint ; le registre
  bidirectionnel **rougirait** sur une entrée pour une suite câblée (« la lint va RED
  sur un entry pour une suite que CI atteint »). Le vol 1 n'ajoute aucun fichier de
  suite : il écrit dans une suite existante.
- **`LARGE_FILE_ALLOWLIST` de `scripts/check-secrets.sh`** — aucune entrée. Les deux
  fichiers touchés sont déjà au-dessus de la limite ou bien en dessous, et le delta
  (≈ 284 lignes réparties sur deux fichiers) ne franchit aucun seuil.
- **`AGGREGATE_FROZEN_BYTES`** — aucune relève. L'agrégat
  `skills/bundled/_shared/test-dispatch-lib.sh` n'est **pas touché**, pas d'une ligne.
  C'est la contrainte explicite du corps du ticket, et c'est aussi ce qui garde ce vol
  hors du chemin des vols 5 à 7 de mika#3178.

**Assertions auto-nettoyantes qui rougiraient si l'une de ces trois mesures devenait
fausse :** `scripts/check-suite-wiring.sh` (job `suite-wiring-lint`, champ `unwired=0`,
`min-population: 85`) et `scripts/test-check-dispatch-lib-aggregate-frozen.sh`. Les
deux tournent en CI sur cette PR.

---

## Taille estimée

| livrable | lignes de code (hors `docs/`) |
|---|---|
| `skills/bundled/_shared/dispatch-lib.sh` — `_plan_is_inherited_unchanged` (≈ 34 avec doc-comment), les deux globales et le filtre aux trois tiers (≈ 72), l'armement au bras `dev-groom` (≈ 6), `PLAN_INHERITED_NOTE` et ses trois annexes (≈ 36) | 148 |
| tests (`skills/bundled/_shared/tests/test_find_issue_plan.sh`) — helper `_fip_git_fixture` (≈ 24), AC1 (≈ 30), AC4 et sa variante « modifié » (≈ 54), garde-fou KTD1 structurel (≈ 28) | 136 |

Total estimé : 284 lignes
Plafond de tours : 200 (loop-substrate)
Borne par vol : 429 lignes estimées — (200 − 27 − 30) × 9 / 3

**Pourquoi deux vols.** Le correctif complet mesure ≈ 432 lignes — les 284 ci-dessus,
plus ≈ 140 pour la suite fonctionnelle d'AC2/AC3 et ≈ 8 pour son câblage dans les deux
cibles du `Makefile`. Contre une borne par vol de 429, c'est intenable à déclarer : on
part à 3 lignes de la borne, sur un fichier de 15 000 lignes et avec une fin de
pipeline qui coûte des tours et non des lignes. La règle mika#2693 impose alors des
**vols** et non des phases — chacun mergeable seul, avec son ordre de commit et son
plancher.

Le découpage ne se fait pas en coupant une AC : il se fait sur la **nature de la
preuve**. AC1 et AC4 sont des assertions **sur `_find_issue_plan`**, donc dans la suite
de `_find_issue_plan`, avec le correctif. AC2 et AC3 sont des assertions **sur le
post-vol et sur la boucle de groom** : elles demandent une fixture git complète, un
`PILOT_LOG_DIR` surchargé et un `[policy:deny] … (terminal)` écrit dans
`${LOG_ID}.stderr` pour exercer **réellement** `_post_flight_recovery` et vérifier que
le texte de classe C sort. C'est une suite, pas un ajout. Le vol 1 passe à 284, sous la
borne.

**Vol 2 — périmètre arrêté.** Nouvelle suite
`skills/bundled/_shared/tests/test_dispatch_lib_groom_inherited_plan_3188.sh`,
construite sur le gabarit de `test_dispatch_lib_launch_gate_3121.sh` (globales posées
**directement**, jamais en préfixe `VAR=val func` ; stderr détourné vers un fichier,
jamais `$( )` qui perdrait le `RESULT` posé) et sur `_fixture_setup` de
`lib-dispatch-lib-groom-gate-fixtures.sh` : AC2 (classe C sur refus terminal, via
`PILOT_LOG_DIR` surchargé — `_pilot_log_dir`, l. 246-248 — et un
`[policy:deny]`/`(terminal)` dans le `.stderr`), AC3 première moitié (aucun
`_arch_ask`, aucun `_write_canonical_callout` : `_iterate_groom_loop` sort en 1 à sa
garde d'entrée de la l. 12169), AC3 seconde moitié en fonctionnel sur fixture (la
porte `already_groomed` rend toujours `auto_skipped` pour un ticket groomé dont la PR
est mergée), plus le câblage dans les cibles `test` et `test-dispatch-lib` du
`Makefile`. Cette suite **entre** dans les deux cibles : elle est câblée, donc **aucune
entrée dans `scripts/suite-wiring.tsv`** là non plus.

Tracked in: senara-solutions/mika#3188 — le ticket reste ouvert jusqu'au vol 2, qui est
le seul à écrire `Closes #3188`. Le vol 1 écrit `Refs #3188` et `Refs #3178`.

---

## Décisions réservées à l'opérateur (nommées, non tranchées)

**Le re-groom idempotent qui relit son plan sans le modifier.** Avec le filtre,
`_find_issue_plan` ne rend plus un plan dont les octets sont ceux de `main`. Or
`/mika-groom-plan-only`, à son étape 4, instruit le pilote de retrouver un plan
existant et de « reuse it as the starting point ». Un pilote de re-groom qui lit ce
plan, le juge bon et n'y touche pas produira désormais un **échec de groom** — c'est
exactement ce qu'AC1 demande, et c'est aussi un changement de contrat pour le
re-dispatch idempotent sur un ticket dont le plan est déjà sur `main`.

Deux options, chiffrées :

- **(A) Laisser le prompt tel quel.** Coût : 0 ligne. Le pilote d'un re-groom réécrit
  le plan dans la très grande majorité des cas (c'est ce qu'a fait le troisième groom
  du 2026-11-28 à 15:12Z, qui a écrit `2026-11-28-002` et a été certifié
  normalement) ; et un re-groom qui ne change rien n'avait de toute façon rien à
  certifier. Risque résiduel : un cas d'usage où relire sans modifier est le résultat
  voulu devient un échec explicite au lieu d'un succès silencieux.
- **(B) Amender le prompt de `/mika-groom-plan-only`** pour dire « touche le plan ou
  écris-en un neuf ». Coût : ≈ 4 lignes. **Mais ce dépôt ne peut pas la pratiquer :**
  les commandes d'orchestration vivent dans `mika-platform` — retirées d'ici
  délibérément par `b831cbd5` — et sont seedées dans chaque worktree de dispatch par
  `_seed_worktree_slash_commands` (mika#1415). Un ticket ouvert sur
  `senara-solutions/mika` **ne peut pas les éditer**. L'option B demande un ticket sur
  `senara-solutions/mika-platform`.

Je n'en pratique aucune. Le vol part sous l'option (A) **par défaut de fait** — l'option
(B) étant hors d'atteinte de ce dépôt — et la question du prompt est posée à
l'opérateur, qui seul peut ouvrir le ticket `mika-platform` si elle mérite un geste.

**Limite du bac à sable, déclarée et non contournée.** `make test-dispatch-lib` est
refusé par la politique du bac à sable de dispatch (relevé aux vols 3 et 4 de
mika#3178, et répété dans le corps de ce ticket). Ce refus est un arbitrage de
l'opérateur matérialisé en code. **Je ne prévois aucun repli qui obtienne le même
effet par un autre outil** — pas de programme jetable, pas de réécriture du geste, pas
de « variante » de la cible. Ce que le refus empêche : lancer l'ensemble des suites de
`dispatch-lib` d'un seul geste. Ce qui le remplace, et qui n'est pas un contournement
mais la preuve nominale : `bash skills/bundled/_shared/tests/test_find_issue_plan.sh`
lancée seule, plus la CI, qui exécute la cible et dont le verdict est le verdict de
merge.

---

## Risques

1. **AC4 tombe si le filtre n'est pas évalué dans les trois tiers.** Un filtre posé
   seulement sur le candidat le plus récent du tier 1 laisse les tiers 2 et 3 ramener
   le même fichier hérité. **Mitigation :** la variante d'AC4 (plan hérité **puis
   modifié**) et le cas à deux plans sont écrits avant le filtre, et c'est leur échec
   qui dicte où le prédicat se branche.
2. **Un `origin/main` absent casserait la découverte en test.** `test_find_issue_plan.sh`
   n'est pas un dépôt git aujourd'hui. **Mitigation :** le fail-open du prédicat sur
   non-mesure, et il est assertable — un cas « pas de `origin/main` » qui rend toujours
   le plan.
3. **`FIND_ISSUE_PLAN_INHERITED` déclarée `local` par inadvertance.** Le contrat de
   `FIND_ISSUE_PLAN_REFUTED` est d'être une globale lisible par l'appelant ; un `local`
   la rendrait invisible au post-vol et les trois annexes seraient toujours vides.
   **Mitigation :** l'assertion d'AC1 lit la globale **après** l'appel, donc un `local`
   la fait rougir.
4. **Collision avec les vols 5 à 7 de mika#3178 sur le `Makefile`.** Le vol 1 ne touche
   pas le `Makefile` (la suite visée y est déjà câblée) — la collision n'existe qu'au
   vol 2, et elle est alors sur deux lignes d'ajout.
5. **Un refus de politique sur `git hash-object` ou `git rev-parse`.** Les deux gestes
   sont déjà en production dans `_confront_launch_plan`, donc déjà admis. Si l'un était
   refusé dans le bac à sable du pilote, la mesure l'est **au premier appel** et le
   plan le dit sans chercher d'instrument de remplacement.

---

## Definition of Done

- [ ] `_plan_is_inherited_unchanged` existe, prend deux arguments, ne lit aucune
      globale, et fail-open sur chacune des trois non-mesures (hors worktree, `w` vide,
      `bm` vide).
- [ ] `FIND_ISSUE_PLAN_REQUIRE_PRODUCED` est armée au bras `dev-groom` de
      `dispatch_claude_pilot`, et nulle part ailleurs.
- [ ] Le filtre est évalué par candidat dans les trois tiers de `_find_issue_plan`.
- [ ] `FIND_ISSUE_PLAN_INHERITED` est une globale (pas de `local`), vidée à l'entrée
      de `_find_issue_plan`, et nomme les candidats écartés pour héritage.
- [ ] Les trois messages `_find_issue_plan returned empty` du post-vol annexent
      `PLAN_INHERITED_NOTE`.
- [ ] La condition de classe C est **inchangée**, et la sous-chaîne littérale
      `if [ -n "$POLICY_DENY" ]` est toujours présente aux deux sites (Tests 13 et 14
      de l'agrégat).
- [ ] `_plan_provenance` et `_committed_plan_on_branch` sont **inchangés** ; le
      garde-fou structurel le prouve.
- [ ] `bash skills/bundled/_shared/tests/test_find_issue_plan.sh` est vert (lancé seul
      — `make test-dispatch-lib` est refusé par la politique, voir ci-dessus).
- [ ] `bash scripts/check-suite-wiring.sh` rend `unwired=0` et ne rougit sur aucune
      entrée.
- [ ] `bash scripts/test-check-dispatch-lib-aggregate-frozen.sh` est vert —
      `test-dispatch-lib.sh` n'a pas bougé d'un octet.
- [ ] `bash scripts/verify-pipeline.sh origin/main` est vert.
- [ ] Le corps de PR porte `Refs #3188`, `Refs #3178`,
      `Tracked in: senara-solutions/mika#3188` pour le vol 2, et
      `Code review: delegated to mika-qa (mika#2694)`.

---

## Acceptance criteria

* AC1. Fixture : une branche dont le seul plan du ticket est hérité de `main`, et un groom qui n'écrit rien. Le résultat est un échec de groom, et non « already committed ».
* AC2. La même fixture avec un refus de politique terminal rend le texte de classe C.
* AC3. Sur cette fixture, aucun callout GROOMED n'est écrit et aucune passe d'architecte n'est lancée. La porte `already_groomed` se comporte comme avant pour un ticket groomé normalement dont la PR est mergée (KTD1).
* AC4. Non-régression : un plan écrit et commité sur la branche par ce groom reste trouvé, y compris quand des plans plus anciens du même ticket sont hérités.

**Couverture par vol.** Vol 1 : AC1, AC4, et la seconde moitié d'AC3 (KTD1) par
assertion structurelle. Vol 2 : AC2, et la première moitié d'AC3 (aucun callout, aucune
passe d'architecte) par assertion fonctionnelle sur fixture, plus AC3 seconde moitié en
fonctionnel.
