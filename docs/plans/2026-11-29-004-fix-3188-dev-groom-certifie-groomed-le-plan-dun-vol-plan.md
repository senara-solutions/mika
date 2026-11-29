# dev-groom certifie GROOMED le plan d'un vol antérieur — vol 2/2 : la suite fonctionnelle

**Ticket :** mika issue#3188
**Vol :** 2 sur 2 — le seul à écrire `Closes #3188`
**Vol antérieur :** #3192, `9dfd2df0`, plan `docs/plans/2026-11-29-003-fix-3188-dev-groom-certifie-groomed-le-plan-dun-vol-plan.md` (sur `main`)
**Type :** test (détecteur) + câblage

---

## Le fait mesuré, et ce qu'il reste à tenir

Le 2026-11-28 sur mika#3178, ticket à vols, deux grooms du vol 4 n'ont écrit aucun
plan et ont pourtant reçu un callout `GROOMED` nommant le plan du vol 3, déjà mergé.
La chaîne : `_find_issue_plan` prend le plan hérité de `main`, `VALID_PLAN` n'est donc
pas vide, la classe C (`[ -z "$VALID_PLAN" ]`) est sautée, l'architecte relit un plan
déjà livré et rend READY → GROOMED.

**Le vol 1 a livré le correctif de production et deux des quatre AC.**
`_plan_is_inherited_unchanged` (l. 10144), `_fip_discard_if_inherited` (l. 10189),
le filtre aux trois paliers de `_find_issue_plan` (l. 10212, paliers à 10332 / 10370 /
10407), l'armement au seul bras `dev-groom)` de `dispatch_claude_pilot`
(l. 15227), les registres `FIND_ISSUE_PLAN_INHERITED` / `FIND_ISSUE_PLAN_PATH`, la note
de maintenance KTD1 sur `_plan_provenance` (l. 4939-4985), et
`tests/test_find_issue_plan.sh` (95/0) qui tient **AC1**, **AC4** et le garde-fou
structurel KTD1 (l. 1136-1179).

**Ce vol-ci ne touche pas la production.** Il ne livre que des détecteurs :
AC2 et AC3, en fonctionnel, sur les deux chaînes que le vol 1 a corrigées sans les
exercer — le post-vol (`_post_flight_recovery`) et la boucle de groom
(`_iterate_groom_loop`). Périmètre arrêté par le § *Taille estimée* du plan
`2026-11-29-003` (« Vol 2 — périmètre arrêté »), repris mot pour mot dans le corps du
ticket.

Une seule ligne de production est touchée : **aucune.** Si l'implémentation découvre
qu'une assertion ne peut pas tenir sans modifier `dispatch-lib.sh`, elle s'arrête et
le dit — ce serait un défaut du vol 1, pas une licence de ce vol-ci.

---

## Ce que le bac à sable ne mesure pas : les 85 rouges préexistants

**La cause est déclarée NON MESURÉE à l'heure du grooming.** Le corps du ticket
interdit au groom du vol 2 de lancer une suite ; je n'en ai lancé aucune. Ce qui suit
sépare ce qui est mesuré de ce qui est supposé, parce qu'« une fixture verte dans le
bac à sable pour une raison d'environnement n'est pas une preuve » — et l'inverse vaut
aussi : un rouge dont on ignore la cause n'est pas une preuve de défaut.

**Mesuré par le ticket :** `bash skills/bundled/_shared/test-dispatch-lib.sh` rend
`2036 passed, 85 failed, SKIPPED: 5` dans ce bac à sable, à l'identique sur la base
`38852dbe`, alors que la CI de `main` est verte. Les 85 se groupent sur la convergence
`_iterate_groom_loop` / `_write_canonical_callout`.

**Mesuré ici, sans lancer de suite (`command -v`, `gh auth status`) :** `gh` est
présent et authentifié (compte `mika-platform-dev`, via `GH_TOKEN`) ; `jq` et `git`
sont présents ; **`claude` est absent du `PATH`**. Je n'en conclus rien : `claude` est
probablement absent du runner CI aussi, donc cette absence n'explique pas l'écart
bac-à-sable / CI. Le fait est consigné, pas interprété.

**Borné par construction, et c'est ce qui rend les fixtures de ce vol légitimes :** les
fixtures de `lib-dispatch-lib-groom-gate-fixtures.sh` reposent sur `mktemp -d`
(l. 46-47), donc sur `/tmp`. Si `/tmp` était inécrivable depuis un script dans ce bac à
sable, le chiffre rouge serait de plusieurs centaines et non de 85 : les 2036 verts
bornent cette hypothèse par le haut. Le sol des fixtures tient donc, indépendamment de
la cause des 85.

**Le recoupement qu'il faut nommer, parce qu'il mord sur ce vol.** Les sondes du
*cluster* rouge (agrégat l. 6276-6336, 14631-14731, 17713-17790, 17982-17990) ont
toutes la même forme : un sous-shell qui `source` `dispatch-lib.sh`, stubbe `_arch_ask`
et `_write_canonical_callout` au niveau fonction, et fait tourner le **vrai**
`_iterate_groom_loop`. C'est *exactement* la mécanique dont la moitié 1 d'AC3 a besoin.
Trois conséquences, et elles sont normatives pour l'implémentation :

1. **Première action de l'implémentation, avant d'écrire une assertion :** lancer
   l'agrégat seul une fois — `bash skills/bundled/_shared/test-dispatch-lib.sh` — et
   **nommer dans le corps de PR** la cause du premier rouge du *cluster*
   `_iterate_groom_loop`. Un `grep` sur la sortie suffit ; ce n'est pas un test à
   construire, c'est une lecture. (`make test-dispatch-lib` est refusé par la
   politique — voir § *Refus déclarés* ; l'agrégat lancé directement ne l'est pas, le
   ticket l'a lui-même lancé.)
2. **Le cas 3 ci-dessous est conçu pour ne pas en dépendre.** La garde d'entrée de
   `_iterate_groom_loop` (l. 12333-12346) rend `1` **avant** le premier
   `_arch_ask_with_retry` (l. 12368) : le cas n'a besoin d'aucune machinerie de
   convergence, seulement que les deux fils-pièges ne soient jamais touchés. Il ne
   partage avec le *cluster* rouge que le prologue, pas le chemin mesuré.
3. **Si le rouge touche malgré tout la garde d'entrée**, l'implémentation ne contourne
   rien et ne désarme rien : elle déclare le cas 3 **prouvé par la CI seule**, écrit
   dans le corps de PR que le résultat du bac à sable n'est pas revendiqué, et laisse
   le verdict porter l'écart. C'est la forme (c) de la § *Fire-Disposition*.

---

## Refus déclarés, sans reformulation (mika#3122 point 1)

* `make test-dispatch-lib` — **refusé** par la politique de permission du bac à sable
  de dispatch. Ce qu'il empêche : la vérification que la nouvelle suite est bien
  atteinte par la cible qui la câble. Il n'y a **aucun repli** à ce refus : pas de
  réécriture de la cible, pas de script jetable qui rejouerait la même recette. La
  preuve du câblage passe par la CI (`make test-dispatch-lib` y tourne) et par
  `scripts/check-suite-wiring.sh`, qui lit le `Makefile` et non son exécution.
* `shellcheck` — **refusé**. Ce qu'il empêche : le lint statique de la nouvelle suite
  avant push. Pas de repli. La CI le passe.

La suite lancée seule (`bash skills/bundled/_shared/tests/test_dispatch_lib_groom_inherited_plan_3188.sh`)
est la seule preuve locale, et elle vaut sous la réserve du § précédent.

---

## Conception de la suite

**Fichier neuf :** `skills/bundled/_shared/tests/test_dispatch_lib_groom_inherited_plan_3188.sh`.
**Gabarit :** `tests/test_dispatch_lib_launch_gate_3121.sh` — `set -euo pipefail`,
`_SUITE_DIR`, `source` de `lib-dispatch-lib-suite.sh` (qui donne `DISPATCH_LIB`,
`PASS`/`FAIL`/`SKIPPED`, `assert_eq` / `assert_contains` / `assert_not_contains`), puis
de `lib-dispatch-lib-shared-probes-fixtures.sh` et de
`lib-dispatch-lib-groom-gate-fixtures.sh` (qui donne `_fixture_setup`,
`_fixture_cleanup`, `_assert_fixture_is_local`, `_fixture_foreign_plan_on_main`), boucle
de dispatch `for "fn|label"` sur `PASS`/`FAIL`, ligne `Results:` finale,
`exit 1` si `FAIL > 0`.

**Deux règles de forme, héritées du vol 1 et non négociables.** (a) Les globales se
posent **directement**, jamais en préfixe `VAR=val func` : un préfixe en fait des
variables d'environnement de l'appel et le corps lit autre chose que ce que le test
croit poser. (b) stderr part dans un **fichier**, jamais dans un `$( )` : un global posé
dans une substitution de commande n'atteint pas le parent, c'est la raison même pour
laquelle `PLAN_REFUTED_NOTE` était inerte depuis mika#2038, et c'est ce qui perdrait le
`RESULT` que `_post_flight_recovery` pose.

### Cas 1 — AC2 : le texte de classe C sur refus terminal

Le post-vol est appelable **dans le shell du test**, hors sous-shell et hors réseau. Les
quatre réglages qui l'achètent, chacun mesuré sur le code :

| global | valeur | pourquoi |
|---|---|---|
| `SKILL` | `dev-groom` | ouvre le bloc l. 8913 et la résolution de plan l. 8657 |
| `PRE_RUN_HEAD` | `""` | **ferme** tout le bloc l. 8699-8902, donc ni `_rescue_dirty_worktree` (l. 8802) ni `_normalize_committed_rust` (l. 8814) ne tournent |
| `BRANCH` | `""` | le `else` l. 9040 : `_classify_no_pr_reason` rend `branch_unset` sur son premier argument vide (l. 3280-3281) — **aucun `gh pr list`**, donc aucun appel réseau |
| `PILOT_LOG_DIR` | `$FIXTURE_CLONE/pilot-logs` | `_pilot_log_dir` (l. 246) lit `${PILOT_LOG_DIR:-/var/log/claude-pilot}` à **chaque** appel, et les deux chaînes la rappellent sur la ligne même de la lecture (l. 8715, 8919, 8943) |

La fixture : `_fixture_setup`, `_assert_fixture_is_local`, puis
`_fixture_foreign_plan_on_main <plan_rel> 3188 <branche>` — qui écrit le plan sur `main`,
le pousse, crée la branche par-dessus et n'y ajoute que `src.txt`. C'est exactement la
forme « hérité de `main` sans changement », et le plan y réclame le ticket cible.
On plante ensuite `$PILOT_LOG_DIR/${LOG_ID}.stderr` contenant une ligne à la forme que
`_policy_deny_read` (l. 8558) attend et que son commentaire l. 8569-8570 documente :
`[policy:deny] Bash: <commande> [<rule-id>] (terminal)`. Pas de `.log` : `CE_PLAN_INVOKED`
vaut `unknown` (l. 8926-8928) et le `Warning:` part dans le fichier de stderr du test.

Avec `FIND_ISSUE_PLAN_REQUIRE_PRODUCED=1`, appel `_post_flight_recovery 2>"$…/postflight.log"`,
puis assertions sur `RESULT` :

* contient `PIPELINE FAILURE: dev-groom session halted by claude-pilot policy deny — not LLM drift` (l. 8973) ;
* contient `Halt event:` et l'extrait du refus planté ;
* **ne contient pas** `is already committed` — c'est la phrase que le défaut produisait (l. 8771) ;
* contient `Outcome: PIPELINE_INCOMPLETE` (l. 9074-9077) ;
* contient la note `PLAN_INHERITED_NOTE` (l. 8692), qui **nomme le fichier écarté** ;
* `VALID_PLAN` est vide et `FIND_ISSUE_PLAN_INHERITED` nomme le plan hérité.

**Anti-vacuité, obligatoire :** le même appel, **désarmé** (`unset FIND_ISSUE_PLAN_REQUIRE_PRODUCED`),
sur la même fixture, doit rendre `is already committed` et **pas** le texte de classe C.
Sans cet ancrage, les six assertions ci-dessus passeraient aussi sur une fixture où rien
n'est trouvé pour une autre raison, et le cas ne mesurerait pas le correctif du vol 1.

### Cas 2 — AC2 (seconde chaîne) : la classe C du bras `HEAD unchanged`

Même fixture, `PRE_RUN_HEAD` = `POST_RUN_HEAD` = le SHA de la branche, `REPO=mika`,
`BRANCH=""`. La classe C de la première chaîne (l. 8737, texte l. 8746) porte
`claude-pilot session halted by policy deny — not generic exit`. Le worktree de fixture
est propre, donc `_rescue_dirty_worktree` ne sauve rien et ne pousse rien ; aucun fichier
Rust, donc `_normalize_committed_rust` est un no-op. Assertions symétriques du cas 1, plus
l'absence de `is already committed`.

Si l'implémentation mesure que ce bras entraîne un effet de bord dans la fixture (un
`git` qui écrit, un appel sortant), **elle supprime ce cas** et le dit dans le corps de
PR : AC2 est déjà tenu par le cas 1, et le périmètre arrêté ne demande qu'« un » texte
de classe C. Un cas qui exige un contournement pour tenir n'entre pas.

### Cas 3 — AC3, moitié 1 : ni architecte, ni callout

Fixture identique. Dans un **sous-shell** (les stubs ne doivent pas fuir vers les autres
cas, et `_iterate_groom_loop` peut sortir) :

* `source "$DISPATCH_LIB"` ;
* deux **fils-pièges** : `_arch_ask_with_retry() { : > "$tmp/arch-called"; }` et
  `_write_canonical_callout() { : > "$tmp/callout-written"; }` — ils écrivent un fichier
  et rien d'autre. Un fil-piège est plus fort qu'une assertion sur la sortie : il rougit
  même si l'appel est silencieux ;
* globales posées directement, `FIND_ISSUE_PLAN_REQUIRE_PRODUCED=1`, puis
  `_iterate_groom_loop >/dev/null 2>"$tmp/err"`, `rc` capturé.

Assertions, lues par le parent dans les fichiers (jamais à travers un `$( )` sur la
fonction) : `rc != 0` ; `arch-called` **absent** ; `callout-written` **absent** ; `err`
contient `no issue-scoped plan file`. La garde l. 12343 est un
`plan_path=$(_find_issue_plan) || { _groom_warn …; return 1; }` : la substitution y perd
les registres mais **pas** le code de retour, qui est tout ce dont la garde a besoin.

**Anti-vacuité :** le même sous-shell **désarmé** doit toucher `arch-called`. Sinon le
cas passerait sur n'importe quelle fixture sans plan du tout.

**Et la pièce qui rend le cas vrai en production, pas seulement sur fixture :** une
assertion de forme sur le corps de `dispatch_claude_pilot` — la ligne d'armement
`FIND_ISSUE_PLAN_REQUIRE_PRODUCED=1` (l. 15227) **précède** l'appel
`_iterate_groom_loop` (l. 15282), dans la même fonction, sans `unset` entre les deux.
Mesurée par les positions relatives dans
`sed -n '/^dispatch_claude_pilot()/,/^}/p' "$DISPATCH_LIB"`. Le vol 1 a prouvé que le
site d'armement existe ; il n'a pas prouvé qu'il est atteint avant la boucle, et c'est
cet ordre qui porte AC3.

### Cas 4 — AC3, moitié 2 : la porte `already_groomed` est invariante sous l'armement (KTD1)

La porte vit **dans** `_set_up_worktree` (l. 6031-6073) et se termine par
`_deliver_callback; exit 0` : aucun test ne peut l'appeler en processus. Sa surface
testable est le couple `_committed_plan_on_branch` (l. 5062) + `_plan_provenance`
(l. 4986), et c'est la forme déjà couverte par le cas 7 de
`lib-dispatch-lib-groom-gate-fixtures.sh` (l. 256-272) : un plan hérité de `main` dont
l'en-tête réclame le ticket **cible** → la porte tire et rend le chemin.

Ce que ce cas ajoute : **la même mesure, l'armement en place**. Fixture
`_fixture_foreign_plan_on_main "$FOREIGN_PLAN_REL" 1887 "feat/1887/research-peer-b"`,
`FIND_ISSUE_PLAN_REQUIRE_PRODUCED=1`, puis
`_committed_plan_on_branch "$FIXTURE_CLONE" "feat/1887/research-peer-b" "$FOREIGN_PLAN_BODY" "mika" 1887` :
`rc = 0` et la sortie vaut `$FOREIGN_PLAN_REL`, **inchangés**. Et `_plan_provenance` dit
toujours `inherited unchanged from main` — elle **décrit**, elle ne décide pas.

**Anti-vacuité, et c'est elle qui fait tout le cas :** dans le **même shell**, armé,
`_find_issue_plan` sur ce worktree doit rendre **non-zéro**. Sans cette ligne,
« invariant sous l'armement » serait satisfait par un armement qui n'a jamais pris effet,
et le cas serait vide. Avec elle, les deux questions sont posées côte à côte sur la même
fixture : le producteur refuse, la porte tire. C'est KTD1 en fonctionnel, là où le vol 1
ne l'avait que structurellement (`declare -f`, l. 1136-1179 de `test_find_issue_plan.sh`).

---

## Câblage

Deux lignes, aux deux sites mesurés, immédiatement après
`test_dispatch_lib_launch_gate_3121.sh` dans chacun :

* cible `test` — après la l. 193, avant `test_rescue_closes_guard.sh` (l. 194) ;
* cible `test-dispatch-lib` — après la l. 294, avant la paire d'agrégat gelé de
  mika#3179 (l. 299-300).

**Aucune entrée dans `scripts/suite-wiring.tsv`.** La comparaison de
`scripts/check-suite-wiring.sh` est **bidirectionnelle** : une entrée pour une suite que
la CI atteint **rouge**. Le registre ne porte que le résidu, et cette suite n'en est pas.

**L'agrégat `skills/bundled/_shared/test-dispatch-lib.sh` reste gelé : aucune ligne n'y
entre.** `scripts/check-dispatch-lib-aggregate-frozen.sh` compare ses octets à
`AGGREGATE_FROZEN_BYTES` ; mika#3178 est en vol pour le démonter, et une ligne ajoutée
maintenant rougirait la garde et croiserait cette scission.

**Les deux conditions de classe C restent octet pour octet identiques** —
`if [ -n "$POLICY_DENY" ] && [ -z "$VALID_PLAN" ] && [ "$POLICY_DENY_LETHALITY" = "terminal" ]; then`
(l. 8737 et 8964). L'ordre des conjoints est porteur : l'agrégat cherche la sous-chaîne
littérale `if [ -n "$POLICY_DENY" ]` pour mesurer la position de ces branches (Tests 13
et 14). Ce vol ne les touche pas — c'est noté ici pour que l'implémentation ne « normalise »
rien en passant.

## Ordre de commit

1. La suite seule. Lancée seule, verte (sous la réserve du § des 85 rouges).
2. Le câblage (`Makefile`, deux lignes).
3. `scripts/verify-pipeline.sh origin/main`, puis PR avec `Closes #3188`.

Plancher du vol : la suite **et** son câblage. Une suite non câblée ne refuse rien —
elle passe la revue, passe la CI par construction, et le défaut qu'elle aurait pris
atterrit en production (mika#2578 une fois, mika#2752 deux fois).

---

## Fire-Disposition

Ce vol ne livre **que** des détecteurs (une suite de tests). Option retenue :
**(a) exception nommée en allowlist — avec zéro entrée**, et la raison est mesurée :
le comportement détecté est déjà correct depuis le vol 1 (`9dfd2df0`), tenu par
`test_find_issue_plan.sh` à 95/0. Il n'existe aucune violation préexistante à excepter,
donc l'allowlist est vide par construction et non par indulgence. Détail
d'implémentation : la suite atterrit **armée**, câblée aux deux cibles, sans `skip`, sans
`SKIPPED` conditionnel, sans variable d'échappement.

**Escalade déclarée, option (c) halte-et-remontée**, pour le seul cas prévu où (a) ne
tiendrait pas : si un cas rougit dans le bac à sable pour une cause que le § des 85
rouges n'a pas su nommer, l'implémentation **ne le désarme pas** et **ne le réécrit pas**
pour obtenir du vert. Elle écrit dans le corps de PR le cas, le rouge, la cause non
établie, et remonte à l'opérateur. Un détecteur qu'on désarme pour qu'il passe est un
détecteur qui ne détecte plus rien — et le vert obtenu serait précisément le mensonge que
ce ticket répare.

## Risques

1. **Un cas tombe dans le *cluster* des 85 rouges.** Probable sur le cas 3, qui partage
   le prologue des sondes rouges. Mitigation : la garde d'entrée est mesurée avant tout
   `_arch_ask`, donc le chemin exercé est court ; et le § des 85 rouges impose de nommer
   la cause **avant** d'écrire l'assertion. Si elle n'est pas nommable : option (c).
2. **Un cas appelle le réseau.** Mitigation mesurée : `BRANCH=""` ferme le seul appel
   `gh` du post-vol (l. 9030 / 3296), et `_assert_fixture_is_local` abandonne si le
   remote de la fixture n'est pas un `file://`. L'implémentation relit cette garde avant
   de changer un réglage de global.
3. **La fixture dérive du gabarit.** Un `VAR=val func` ou un `$( )` sur une fonction qui
   pose un global rendrait un cas vert pour une mauvaise raison. Mitigation : les deux
   règles de forme sont écrites en tête de la suite, en commentaire, avec la raison
   (mika#2038 / mika#3188) — pas seulement dans ce plan.
4. **`_fixture_cleanup` fait un `rm -rf`.** Il porte sur `FIXTURE_BARE`/`FIXTURE_CLONE`,
   tous deux issus de `mktemp -d`, et `_assert_fixture_is_local` est la garde qui précède.
   Aucun `rm` n'est ajouté par ce vol ; aucune fixture n'est bâtie hors `mktemp -d`.
5. **La suite grossit au-delà de son estimation.** Mitigation : le cas 2 est explicitement
   déclaré supprimable (AC2 est tenu par le cas 1), ce qui donne une coupe prévue d'avance
   plutôt qu'improvisée sous plafond.

## Décision réservée à l'opérateur — nommée, chiffrée, non pratiquée

Elle ne porte pas sur ce vol, et elle est reprise du vol 1 inchangée.

Un re-groom d'un ticket à vols écrit aujourd'hui un plan sous un **numéro neuf**
(`…-004-…` pour ce vol). Deux options :

* **(A) laisser ainsi.** Coût : **0 ligne**. Un re-groom laisse un plan de plus dans
  `docs/plans/`. Depuis le vol 1, `FIND_ISSUE_PLAN_INHERITED` en mesure la fréquence,
  donc l'option (A) est désormais *observable* et non plus seulement tolérée.
* **(B) rendre le re-groom idempotent** (réviser le plan en place plutôt qu'en écrire un
  neuf). Coût : **≈ 4 lignes** dans `/mika-groom-plan-only`. **Hors de portée de ce
  dépôt** : les commandes d'orchestration vivent dans `mika-platform`, retirées d'ici par
  `b831cbd5`, et semées par worktree par `_seed_worktree_slash_commands` (mika#1415). Un
  ticket ouvert sur `senara-solutions/mika` ne peut pas les éditer.

**Aucune des deux n'est pratiquée par ce vol.** Le verdict porte la décision à
l'opérateur ; `ESCALATE` serait ici une sortie **nominale**, pas un défaut de préparation.

---

## Taille estimée

| livrable | lignes de code (hors `docs/`) |
|---|---|
| `skills/bundled/_shared/tests/test_dispatch_lib_groom_inherited_plan_3188.sh` | 165 |
| `Makefile` (câblage, deux cibles) | 2 |

Total estimé : 167 lignes
Plafond de tours : 200 (loop-substrate)
Borne par vol : 429 lignes estimées — (200 − 27 − 30) × 9 / 3

**Pourquoi un seul vol tient.** 167 estimées contre une borne par vol de 429 et un seuil
par PR de 1000 : les deux bornes passent largement. Le plan du vol 1 annonçait ≈ 140 pour
la suite et ≈ 8 pour le câblage ; l'écart de +25 vient de deux ajouts nommés — l'assertion
de forme sur l'ordre armement → boucle dans `dispatch_claude_pilot` (cas 3) et les quatre
ancrages anti-vacuité, qui sont ce qui empêche un cas d'être vert à vide. Le câblage
mesure 2 lignes et non 8, les deux sites d'insertion étant identifiés à la ligne.
Aucune ligne de production n'est modifiée, donc rien ici ne se mesure sur
`dispatch-lib.sh`. **Pas de découpage en vols : c'est le dernier vol du ticket.**

## Definition of Done

* `skills/bundled/_shared/tests/test_dispatch_lib_groom_inherited_plan_3188.sh` existe,
  lancée seule elle rend `Results: <n> passed, 0 failed`.
* Les quatre ancrages anti-vacuité sont présents, un par cas, et chacun a été vu rougir
  en inversant son armement au moins une fois pendant l'implémentation.
* Les deux lignes de câblage sont dans les cibles `test` et `test-dispatch-lib`.
* `scripts/suite-wiring.tsv` est **inchangé**. `skills/bundled/_shared/test-dispatch-lib.sh`
  est **inchangé** (octets gelés). `dispatch-lib.sh` est **inchangé**.
* Le plan `2026-11-29-003` est **inchangé**.
* La cause du premier rouge du *cluster* `_iterate_groom_loop` est nommée dans le corps
  de PR, ou l'option (c) de la § *Fire-Disposition* y est exercée nommément.
* Les deux refus de politique (`make test-dispatch-lib`, `shellcheck`) sont déclarés dans
  le corps de PR, sans repli.
* `scripts/verify-pipeline.sh origin/main` passe.
* La PR porte `Closes #3188`.

## Acceptance criteria

Transcrits mot pour mot du corps du ticket.

* **AC1.** Fixture : une branche dont le seul plan du ticket est hérité de `main`, et un
  groom qui n'écrit rien. Le résultat est un échec de groom, et non « already committed ».
* **AC2.** La même fixture avec un refus de politique terminal rend le texte de classe C.
* **AC3.** Sur cette fixture, aucun callout GROOMED n'est écrit et aucune passe
  d'architecte n'est lancée. La porte `already_groomed` se comporte comme avant pour un
  ticket groomé normalement dont la PR est mergée (KTD1).
* **AC4.** Non-régression : un plan écrit et commité sur la branche par ce groom reste
  trouvé, y compris quand des plans plus anciens du même ticket sont hérités.

**Couverture par vol.**

| AC | vol | porté par |
|---|---|---|
| AC1 | 1 (mergé) | `test_find_issue_plan.sh` l. 996-1020, + le filtre aux trois paliers |
| AC2 | **2** | cas 1 (seconde chaîne, l. 8964) et cas 2 (première chaîne, l. 8737) |
| AC3 moitié 1 | **2** | cas 3 — fils-pièges `_arch_ask_with_retry` / `_write_canonical_callout`, + l'ordre armement → boucle |
| AC3 moitié 2 | 1 (structurel) + **2** (fonctionnel) | `test_find_issue_plan.sh` l. 1136-1179 ; cas 4 — invariance de la porte sous l'armement |
| AC4 | 1 (mergé) | `test_find_issue_plan.sh` l. 1033-1076 (plan commité ici, et variante « hérité puis modifié ») |
