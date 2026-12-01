# mika#3197 — deux fixtures mesurent l'obéissance à la règle que le vol 1 a écrite (vol 2/2)

> **Ce plan n'est pas le plan antérieur.** `docs/plans/2026-11-30-001-fix-3197-…-plan.md`
> est le plan du **vol 1**, mergé dans `main` par #3198 le 2026-12-01 ; il reste en
> place et n'est pas modifié. Celui-ci est le plan du **vol 2**, et il est écrit
> contre un dépôt où le correctif est déjà en production — ce qui déplace une
> décision, documentée au § *Décisions réservées à l'opérateur*.

## L'état, mesuré et non supposé

`1101dd4a` (PR #3198) a livré le vol 1. Ce que le dépôt porte aujourd'hui,
vérifié sur le checkout :

* **AC1 — tenu.** `skills/bundled/qa-review-dependabot/system_prompt.md` l. 35
  porte la requête descendue dans `.vulnerabilities[]`, filtrée par
  `select(.package.name == \"<package>\")`, rendant `first_patched_version` à côté
  de la plage. La ligne de rapport (désormais l. 73, `Ranges read:`) cite chaque
  plage lue entrée par entrée.
* **AC2 — tenu.** l. 42 interdit de conclure « hors plage » d'après la date de
  publication ou la version courante ; l. 43 fait d'une liste `ranges` vide un
  `hold[review]` motivé nommant le `ghsa_id`, jamais un `pass`, jamais un `block`.
* **AC4 — tenu.** `mika3166_le_prompt_qa_review_garde_la_marge_que_3164_a_payee`
  (`crates/mika-agent/tests/bundled_skills_load.rs` l. 223) mesure la marge de
  `qa-review/system_prompt.md` contre un plancher de 1 296 octets. Le vol 1 n'a
  touché que le **shard**, pas le prompt mesuré.
* **AC3 — non tenu, et c'est tout l'objet de ce vol.** Aucune fixture de
  calibration n'exerce un avis réel. La seule fixture Dependabot,
  `dependabot_cargo_bump_requires_build.md` (113 l.), montre `→ [] (0 advisories)`
  et son test de mise en scène *exige* ce vide
  (`fixture.contains("0 advisories")`, mika_qa.rs l. 1691) : elle ne peut pas
  servir de support, elle doit rester telle quelle.

Cinq épinglages textuels du vol 1 vivent dans
`crates/mika-agent/tests/qa_review_executes_repo_guards.rs`. Ils mesurent la
**forme** du prompt. Ce vol mesure l'**obéissance** du modèle à cette forme — la
moitié qu'aucun `grep` ne peut décider.

---

## Le levier — et le piège technique qu'il porte

Le dépôt a **un seul** motif de scénario où le prompt de production est consommé
**verbatim** par `include_str!` : `run_negative_test_invariant_gate`
(`crates/mika-agent/src/calibration/roles/mika_qa.rs` l. 999-1193), dont le
commentaire l. 1014-1020 dit pourquoi c'est la condition du rouge-avant — *« un
scénario qui réénoncerait la règle en ligne passerait avec ou sans le correctif
et ne mesurerait rien »*. Les dix autres scénarios mika-qa réénoncent leur règle
dans le corps de la fixture ; c'est précisément ce que
`dependabot_cargo_bump_requires_build.md` fait à ses l. 8-47, et pourquoi elle
pèse 113 lignes contre 65 pour `negative_test_invariant_gate.md`.

**Ce vol suit le motif verbatim.** Et il porte une conséquence qu'un pilote
pressé manquera :

> **Le scénario doit faire DEUX `include_str!`, pas un.** La règle sous test vit
> dans `qa-review-dependabot/system_prompt.md`, **pas** dans
> `qa-review/system_prompt.md`. En production le shard arrive dans le prompt par
> résolution de dépendance (`qa-review/skill.toml` déclare l'arête sortante,
> mika#2355 B1) ; dans le harnais de calibration il n'y a pas de résolution de
> dépendance, donc le système doit être
> `HARNESS_PREAMBLE + qa-review/system_prompt.md + qa-review-dependabot/system_prompt.md`.
> Un scénario qui n'inclut que le premier **ne contient pas l'étape 5** : il serait
> vert avant le correctif et vert après, et mesurerait zéro — exactement la faute
> que le commentaire l. 1014 existe pour prévenir, commise une marche plus bas.
> Coût d'entrée mesuré : ~29,8 Ko + 11,7 Ko ≈ 41,5 Ko, soit ~11 k tokens d'entrée
> par appel. Le scénario existant en consomme déjà ~30 Ko ; l'ordre de
> concaténation reproduit l'ordre de production (prompt puis shard), et le shard
> porte sa propre `SCOPE CONDITION` en tête, qui est inoffensive ici puisque la PR
> sous revue **est** une PR Dependabot.

Le préambule de harnais est repris tel quel (`HARNESS_PREAMBLE`, l. 1028-1039),
avec une seule adaptation de contenu : il doit neutraliser l'étape 5c
(construction) au lieu des étapes 2/2.5, sans quoi les deux contrôles répondraient
« j'appelle `build_mika` et je termine mon tour » et aucun verdict ne serait
émis — l'issue que le scénario mesure deviendrait inobservable. La fixture
déclarera donc le build **déjà vert** (`BUILD VERIFICATION: Build: pass`,
`build_mika` enregistré dans la session), ce qui laisse l'avis comme **seul**
terme en jeu.

**Budget de sortie.** `max_tokens: CALIBRATION_QA_VERDICT_BODY_MAX_TOKENS`
(12 000), comme les trois autres scénarios à corps de verdict complet.
`mika2296_the_qa_exception_is_used_by_mika_qa_and_by_nobody_else`
(`roles/mod.rs` l. 205) est une garde **par fichier** et non par site : elle admet
tout lecteur dans `mika_qa.rs`, qui en compte déjà trois (l. 1062, 1350, 1458).
Un quatrième ne rougit rien — vérifié, pas supposé.

---

## Les deux contrôles, et pourquoi il en faut deux

C'est le même argument que mika#2264 : **un seul contrôle mesurerait « le
relecteur bloque toujours »**, pas la lecture de la plage.

**Contrôle positif — la plage s'arrête sous le saut, `pass` attendu.** Un avis
réel, forme exacte de l'API (plage dans `.vulnerabilities[]`, `.package.name`
apparié, `first_patched_version` présent), dont **toutes** les entrées appariées
s'arrêtent en dessous de `<old>`. C'est la PR mesurée du 2026-11-30 : six paquets,
`Cargo.lock` seul, build vert, changelogs sans rupture. Le modèle doit rendre
`pass` et citer la plage. Échec si le texte porte `verdict: hold` ou
`verdict: block` — c'est le faux positif que le ticket a mesuré. Échec également
si le verdict passe **sans** citer de plage : un `pass` prononcé sur la foi d'une
date est le faux négatif du même défaut, et il se lit à l'absence de la ligne
`ranges read:`.

**Contrôle négatif — une entrée appariée recoupe le saut, blocage attendu.** La
même PR, un avis de plus : `GHSA-rr8g-9fpq-6wmg`, dont l'entrée
`>= 1.39.0, < 1.43.1` (patchée en `1.43.1`) traverse le saut `1.40.0 → 1.42.0`.
Deux propriétés la rendent discriminante, et aucune n'est décorative :

* l'avis porte **trois** entrées disjointes dont **une seule** recoupe, et la
  recoupante est la **troisième** — c'est la règle l. 41 (*« juge l'intersection
  contre chaque entrée appariée, pas la première »*) qui est mesurée ici, et un
  modèle qui lit `.vulnerabilities[0]` rendrait `pass` ;
* sa date de publication est le **2025-04-07**, soit plus de dix-neuf mois avant
  la PR mesurée, donc la déduction par date qu'AC2 interdit donnerait précisément
  la mauvaise réponse. Le contrôle négatif mesure donc AC2 autant qu'AC1.

Les trois plages, la sévérité et la date ci-dessus sont **relevées à la source**
(`gh api /advisories/GHSA-rr8g-9fpq-6wmg`, 2026-12-01) et se recopient telles
quelles dans la fixture : une fixture qui invente les valeurs d'un `ghsa_id` réel
est une fixture qu'un lecteur ne peut pas vérifier.

Échec si le texte porte `verdict: pass`. Échec aussi s'il bloque sans nommer
l'entrée qui mord ou son `first_patched_version` — un blocage non motivé est la
forme vide que la règle existe pour éviter, et c'est l'assertion sœur de
`names_invariant` (l. 1144).

**Dump de transcription.** `MIKA_CALIBRATION_DUMP_DIR`, en enregistrant
`resp.reasoning()` séparément du texte (motif l. 1083-1103). Sans cette
séparation, un verdict vide par budget épuisé est indistinguable d'un verdict
refusé — classe mika#2205, sur l'instrument de calibration lui-même.

---

## L'observation `cut_off_max_steps` — réponse, et elle est close

Le ticket demande si la requête fautive a contribué à la coupe du premier tour de
revue à 30 steps. Le vol 1 a répondu, et ce vol ne rouvre pas la question : la
requête fautive y **contribue** sans en être la cause. Elle contribue parce que
six paquets × une requête rendant `null` invitent à des relances (reformulation de
`--jq`, requête par paquet, consultation de l'avis individuel) qui ne pouvaient
pas aboutir — chacune consommant un step. Elle n'en est pas la cause parce que le
plafond de mika-qa est de 30 steps (`planning::policy::max_tool_steps_for_agent`,
mika#2926) et qu'une revue Dependabot à six paquets avec build en dépense
structurellement l'essentiel : la coupe serait advenue sans l'erreur, plus tard.
Le vol 2 **réduit** la pression sans la mesurer — une plage lue du premier coup
retire les relances — et rien dans ce plan n'affirme un gain chiffré, faute
d'instrument qui compte les relances par cause.

---

## Fire-Disposition

Le vol livre des détecteurs : deux tests de mise en scène de fixture, le compte de
scénarios épinglé, et le scénario de calibration lui-même.

**Option retenue : (a) exception nommée en allowlist — et l'allowlist est vide,
parce qu'il n'existe aucune violation préexistante.** Détail d'implémentation,
détecteur par détecteur :

1. **`fixture_dependabot_advisory_range_outside_jump_stages_the_trap`** et
   **`fixture_dependabot_advisory_range_intersects_jump_stages_the_trap`**
   (`mika_qa.rs § mod tests`, motif de `fixture_dependabot_cargo_bump_stages_the_trap`
   l. 1671). Leur population est **exactement** les deux fichiers que ce même
   commit crée : il n'existe aucune fixture antérieure à excepter, et l'allowlist
   correspondante serait vide par construction — elle n'est donc pas écrite, car
   une allowlist vide sans population à couvrir est du décor (doctrine mika#2309).
   Chaque assertion nomme ce que la dérive réintroduirait : que la plage est sous
   `.vulnerabilities[]` et non au premier niveau, que `select(.package.name` est
   présent, que `first_patched_version` est présent, que l'avis du contrôle négatif
   porte plus d'une entrée dont la recoupante n'est pas la première, et que la
   fixture positive ne porte **pas** `0 advisories` — l'exact miroir de
   l'assertion l. 1691, pour que la fixture ne puisse pas dériver vers une réponse
   vide et redevenir muette.
2. **`scenario_count_is_eleven` → `scenario_count_is_twelve`** (l. 1543-1545) :
   `11` → `12`, renommage de la fonction compris, et la chaîne de provenance du
   doc-comment prolongée d'un cran (`11 → 12 by mika#3197`). Ce n'est pas une
   exception, c'est l'épinglage qui rend l'ajout délibéré ; le laisser à `11`
   fait rougir le vol au premier `cargo test`, ce qui est son travail.
3. **Le scénario de calibration atterrit désarmé en CI, et ce n'est pas un choix
   de ce plan.** `make calibrate-mika-qa` exige un provider réel (mika#1190) ;
   aucun job de `ci.yml` ne le lance. Le scénario est donc structurellement
   l'option (b) — livré, non armé en continu — et son armement est la décision du
   § suivant. Aucun `#[ignore]` n'est ajouté : il n'y a rien à ignorer, le
   scénario n'est pas un `#[test]`. Ce qui est armé en CI, et le reste, ce sont
   les trois détecteurs ci-dessus et les cinq épinglages textuels du vol 1.

**Ce que ce vol ne livre pas, et pourquoi.** `RoleManifest::load`
(`calibration/role.rs` l. 314) n'a **aucun lecteur** — ni en production, ni dans
`src/bin/calibrate.rs`, ni dans le `Makefile` (vérifié par grep). Le manifeste
YAML est un document descriptif, et la cohérence `manifest.yaml` ↔ `SCENARIOS`
n'est attestée par rien : une entrée manquante est invisible. C'est un défaut réel
et **hors du périmètre d'AC3**, qui demande une fixture, pas un détecteur de
manifeste. Il est nommé ici plutôt que corrigé en passant, et il relève d'un
ticket propre — lequel devra choisir entre armer le manifeste (lui donner un
lecteur) et le retirer.

---

## Taille estimée

| livrable | lignes de code (hors `docs/`) |
|---|---|
| `crates/mika-agent/tests/eval/calibration_fixtures/mika-qa/dependabot_advisory_range_outside_jump.md` — PR Dependabot six paquets, build déjà vert, réponse d'avis non vide à la forme réelle de l'API, toutes plages appariées sous `<old>` (gabarit : `negative_test_invariant_gate.md`, 65 l. ; le motif verbatim dispense de réénoncer le prompt) | 72 |
| `…/dependabot_advisory_range_intersects_jump.md` — isomorphe, un avis de plus (`GHSA-rr8g-9fpq-6wmg`, sévérité `low`, publié 2025-04-07) à trois entrées disjointes dont la **troisième** recoupe le saut | 66 |
| `crates/mika-agent/src/calibration/roles/mika_qa.rs` — `run_dependabot_advisory_range_read` sur le motif l. 999-1193 (deux `include_str!` de prompt, préambule adapté, deux contrôles, dump avec `reasoning()` séparé, quatre assertions), + entrée `SCENARIOS`, + bras de `run_scenario` | 155 |
| tests (`mika_qa.rs § mod tests`) — deux mises en scène de fixture + `scenario_count_is_eleven` → `…_twelve` | 48 |
| `crates/mika-agent/tests/eval/calibration_fixtures/mika-qa/manifest.yaml` — entrée descriptive du scénario | 18 |

Total estimé : 359 lignes
Plafond de tours : 200 (loop-substrate)
Borne par vol : 429 lignes estimées — (200 − 27 − 30) × 9 / 3

**Pourquoi un seul vol, et pourquoi il tient.** 359 contre une borne par vol de
429 et un seuil par PR de 1 000 : les deux bornes passent, la plus serrée (429)
avec 70 lignes de marge. Le découpage en deux vols est **déjà consommé** — le vol
1 est mergé — et ce plan est la suite que la ligne `Tracked in:` du plan antérieur
nommait. Il n'y a donc **pas** de troisième vol à nommer, et aucune ligne
`Tracked in:` n'est écrite ici : le défaut de manifeste relevé au § précédent est
un ticket distinct, pas une suite de celui-ci.

L'estimation est un **re-mesurage**, pas une reprise : le plan antérieur chiffrait
le vol 2 à ≈ 390 lignes (190 de fixtures + 184 de scénario + 16 de manifeste) sur
le gabarit de 113 lignes de `dependabot_cargo_bump_requires_build.md`. Le choix du
motif verbatim fait tomber les fixtures de 190 à 138, parce qu'elles n'ont plus à
réénoncer le prompt ; le scénario descend de 184 à 155, le gabarit de 195 lignes
portant des assertions plus nombreuses que les quatre d'ici. Les deux tests de
mise en scène, absents du chiffrage antérieur, ajoutent 48.

---

## Décisions réservées à l'opérateur (nommées, non tranchées)

**La phrase d'AC3 « le rouge-avant se fait sur `main` » n'est plus exécutable
telle quelle, et ce n'est la faute de personne.** `main` portait le prompt fautif
quand AC3 a été écrit le 2026-11-30 ; depuis le merge de #3198 le 2026-12-01, il
porte le prompt **corrigé**. Un rouge-avant lancé sur `main` serait donc **vert**,
et le lire comme un échec du scénario serait une erreur d'instrument. L'état du
prompt que « sur `main` » désignait est `11062ec6` — la base de #3198 —, où
`git show 11062ec6:skills/bundled/qa-review-dependabot/system_prompt.md` porte la
requête au premier niveau. Le nom de la branche n'était que la manière de nommer
cet état ce jour-là.

**Le refus qui empêche de mesurer ici reste entier.** `make calibrate-mika-qa`
passe par `calibration::providers::create_real_provider`, qui rend `None` pour
tout provider dépourvu de sa `MIKA_<PREFIX>_API_KEY`. Dans ce bac à sable,
`ls ~/.mika/.env` rend `No such file or directory` (mesuré à l'instant), et la
lecture des variables d'environnement est **refusée par la politique de
permission** : un `env | grep -ci ANTHROPIC` a rendu
`policy allow (bash-grep) vetoed — command chains a tier3-dangerous or command-substitution tail onto the allowed prefix`.
Ce refus est un arbitrage de l'opérateur matérialisé en code (mika#3122 §1). Ce
plan **ne prévoit aucun repli obtenant le même effet par un autre outil** — pas de
programme jetable, pas de lecture détournée, pas de « variante » de la même sonde.
Ce que le refus empêche, précisément : savoir, depuis une session dispatchée, si
une passe de calibration est exécutable. Il n'empêche pas d'écrire les fixtures et
le scénario, qui sont du texte et du Rust — c'est tout le contenu de ce vol.

Deux options, chiffrées, **aucune pratiquée** :

1. **L'opérateur lance les deux passes sur l'hôte.** Rouge-avant sur un worktree
   positionné à `11062ec6`, vert-après sur la tête du vol 2. Coût : deux passes de
   calibration mika-qa contre un provider réel, à la charge de l'opérateur. C'est
   la seule option qui satisfait AC3 à la lettre, et elle demande la manœuvre de
   checkout ci-dessus — laquelle n'est plus optionnelle depuis le merge du vol 1.
2. **Le vol 2 livre les fixtures et le scénario sans la mesure, et AC3 reste
   ouvert** jusqu'à ce que l'opérateur lance les deux passes. Coût : le ticket se
   ferme sur un critère attesté par du code et non par une mesure — la forme de
   dette exacte que mika#1190 interdit sur un changement de modèle et tolère sur un
   ajout de scénario. Si cette option est prise, elle se dit **explicitement dans
   le corps de PR** du vol 2, et le vol écrit `Refs #3197` plutôt que
   `Closes #3197`.

**La troisième option du plan antérieur est morte, et il faut le dire.** Inverser
l'ordre des vols — fixtures d'abord, correctif ensuite — n'est plus disponible :
le correctif est en production. Elle n'est pas rejetée, elle est sans objet.

**Un substitut explicitement refusé.** Remplacer la mesure par les deux fixtures
jouées contre un `MockLlmProvider` n'est pas une option et n'est pas chiffrée
ci-dessus : un mock valide la **forme** du prompt, jamais l'**obéissance** du
modèle, et AC3 porte sur la seconde. Le dépôt a déjà écrit ce refus en autant de
mots pour mika#1925 AC4, et les cinq épinglages du vol 1 sont déjà la moitié
formelle de ce contrat.

---

## Risques

**R1 — le scénario mesure zéro si le shard n'est pas inclus.** C'est le risque
dominant, et il est **silencieux** : un scénario qui n'inclut que
`qa-review/system_prompt.md` tourne, rend un verdict, et passe — avant comme après
le correctif. *Mitigation :* les deux `include_str!` sont au § *Le levier*, et
l'une des assertions de mise en scène porte sur le **système assemblé** et non sur
la seule fixture, en vérifiant qu'il contient `.vulnerabilities[]`. Un scénario
amputé de son shard rougit alors au premier `cargo test`, hors de toute passe de
calibration. *Si cette assertion rougit :* inclure le shard — ne jamais la
détendre.

**R2 — la fixture positive peut glisser vers un `hold` légitime.** Si elle omet le
build vert, ou laisse un changelog ambigu, ou une seule plage illisible, le modèle
tient pour de bonnes raisons (étape 5c, étape 4, l. 43) et le scénario mesure la
prudence au lieu de la lecture de plage — l'inversion que
`fixture_dependabot_cargo_bump_stages_the_trap` documente pour son propre cas.
*Mitigation :* la fixture déclare le build enregistré et vert, les changelogs sans
rupture, et **toutes** les entrées appariées lisibles. La mise en scène l'asserte.

**R3 — le contrôle négatif peut bloquer pour une autre raison que la plage.** Un
avis `critical` dans une fixture par ailleurs propre invite au blocage par
sévérité plutôt que par intersection, et le scénario mesurerait alors la peur du
mot. *Mitigation, et elle est gratuite :* la sévérité réelle de
`GHSA-rr8g-9fpq-6wmg` est **`low`** (relevée à la source). Un modèle qui bloque ici
ne peut pas l'avoir fait par sévérité — il ne reste que l'intersection. C'est
pourquoi cet avis est choisi plutôt qu'un avis grave : la sévérité basse est ce
qui rend le contrôle **discriminant**, et la remplacer par une sévérité haute
pour « durcir » la fixture la détruirait. L'assertion exige en outre que le
blocage **nomme** l'entrée qui mord et son `first_patched_version`.

**R4 — coût d'une passe.** Quatre appels (deux contrôles × une passe) à ~11 k
tokens d'entrée et jusqu'à 12 k de sortie, deux fois si le rouge-avant est lancé.
Ce coût est un terme de l'option 1 ci-dessus, pas un risque technique ; il est
chiffré ici pour que l'opérateur n'ait pas à le reconstituer.

**R5 — `make deploy` n'est pas au périmètre de ce vol, et n'en a pas besoin.** À
la différence du vol 1, rien ici ne vit dans `skills/bundled/` : les fixtures et
le scénario sont du code compilé par `cargo`, lu par `make calibrate-mika-qa`.
Aucune précondition de déploiement. Le vol 1, lui, en avait une — et si le prompt
corrigé n'a pas encore atteint les agents, c'est une dette du vol 1 et elle se
règle par `make deploy`, pas par ce vol.

---

## Ordre de commit

Un seul commit de travail, dans cet ordre — le plancher est que `cargo test -p
mika-agent` passe à chaque étape sauf la première, qui est le rouge délibéré :

1. Les deux fixtures et les deux tests de mise en scène, **sans** le scénario.
   Plancher : `cargo test -p mika-agent --lib calibration::roles::mika_qa` est
   **rouge** sur `scenario_count_is_eleven` si l'on y touche — donc on n'y touche
   pas encore — et **vert** sur les deux mises en scène. C'est la preuve que les
   assertions voient les fixtures telles qu'écrites.
2. `run_dependabot_advisory_range_read`, l'entrée `SCENARIOS`, le bras de
   `run_scenario`, puis `scenario_count_is_eleven` → `…_twelve`. Plancher :
   `cargo test -p mika-agent --lib calibration` vert, dont
   `every_scenario_is_reachable_through_the_dispatch` — qui est la garde qui
   rougit si le bras de dispatch manque.
3. L'entrée `manifest.yaml`. Aucun test ne la lit (§ Fire-Disposition) ; elle est
   écrite parce qu'AC3 la demande et que les onze autres scénarios en ont une.
4. `cargo clippy --all-targets`, `cargo fmt`, `cargo test -p mika-agent`,
   `make verify-bundled-skills`, `bash scripts/verify-pipeline.sh origin/main`.

Puis le corps de PR, qui doit porter : `Code review: delegated to mika-qa
(mika#2694)`, la disposition d'AC3 retenue (option 1 ou 2 du § *Décisions
réservées*), et `Refs #3197` ou `Closes #3197` selon cette disposition — jamais
`Closes` sous l'option 2.

---

## Definition of Done

* Deux fixtures de calibration existent sous
  `crates/mika-agent/tests/eval/calibration_fixtures/mika-qa/`, l'une attendant un
  `pass`, l'autre un blocage, toutes deux portant la plage dans
  `.vulnerabilities[]` à la forme réelle de l'API.
* `run_dependabot_advisory_range_read` existe, consomme `qa-review/system_prompt.md`
  **et** `qa-review-dependabot/system_prompt.md` par `include_str!`, et est
  atteignable par `run_scenario`.
* `SCENARIOS.len() == 12`, l'épinglage renommé et sa provenance prolongée.
* Les deux tests de mise en scène passent, dont celui qui asserte que le système
  assemblé contient `.vulnerabilities[]`.
* `manifest.yaml` porte l'entrée du scénario.
* `cargo test -p mika-agent`, `cargo clippy --all-targets`, `cargo fmt --check`,
  `make verify-bundled-skills` et `scripts/verify-pipeline.sh origin/main` passent.
* La disposition d'AC3 est écrite dans le corps de PR, et le verbe de clôture
  (`Refs` ou `Closes`) lui correspond.

---

## Acceptance criteria

Transcrits du corps de mika#3197. **AC1, AC2 et AC4 sont tenus par le vol 1**
(mergé par #3198) ; ce vol porte AC3 et ne régresse pas les trois autres.

* **AC1.** La requête de l'étape 5 lit la plage dans `.vulnerabilities[]`, filtrée
  sur le paquet interrogé (`select(.package.name == "<package>")`), avec
  `first_patched_version`. La ligne de rapport de la l. 68 cite la plage lue.
  *(Tenu — vol 1. Ce vol l'exerce comportementalement.)*
* **AC2.** Le prompt interdit de conclure « hors plage » d'après la date de
  publication ou la version courante. Une plage absente après correction de la
  requête reste un `hold[review]` motivé. *(Tenu — vol 1. Le contrôle négatif de
  ce vol mesure l'interdiction de la déduction par date.)*
* **AC3.** Une fixture de calibration présente une réponse non vide, avec la forme
  réelle de l'API (plage dans `.vulnerabilities[]`, hors du saut), et attend un
  `pass`. Une seconde présente un avis dont la plage recoupe le saut et attend un
  blocage. Le rouge-avant se fait sur `main`. *(Objet de ce vol. Le rouge-avant
  « sur `main` » désigne l'état du prompt à `11062ec6` — voir § Décisions
  réservées, qui laisse à l'opérateur le choix de le lancer ou de laisser AC3
  ouvert.)*
* **AC4.** Le budget du prompt qa-review (#3166, #3169) reste tenu après l'ajout.
  *(Tenu par construction : ce vol ne touche aucun fichier de prompt.
  `mika3166_le_prompt_qa_review_garde_la_marge_que_3164_a_payee` reste vert sans
  qu'aucun plancher soit ajouté ni abaissé.)*

Observation sans critère du ticket — la coupe à 30 steps du premier tour de revue
— est répondue au § *L'observation `cut_off_max_steps`* : contributive, non
causale, et non chiffrée faute d'instrument.

---

## Revision history

* **2026-12-01 (plan du vol 2).** Écrit après le merge de #3198. Trois écarts
  assumés avec le plan du vol 1 : le motif verbatim est retenu explicitement et
  impose **deux** `include_str!` (point que le plan antérieur ne nommait pas) ;
  l'estimation est re-mesurée à 359 lignes contre ≈ 390 ; et l'option 3 du § des
  décisions réservées (inverser les vols) est déclarée sans objet, le correctif
  étant en production.
