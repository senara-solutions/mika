# mika#3201 — le filtre d'avis compare des noms normalisés, des deux côtés

Suite directe de mika#3197, qui a déplacé la lecture de la plage dans
`.vulnerabilities[]` et ajouté le filtre `select(.package.name == "<package>")`.
Le filtre est juste dans son principe : un avis porte une entrée par paquet
affecté, et juger la mauvaise entrée est la faute que #3197 ferme. Mais son
égalité de chaînes est exacte, et les noms de paquets pip ne le sont pas.

Un seul vol : 212 lignes estimées contre une borne de 279 (§ *Taille estimée*).

## L'état, mesuré et non supposé

Toutes les mesures ci-dessous sont prises à la source le **2026-12-02** via
`gh api`, et chacune est re-jouable par la commande qui la nomme.

**Le défaut mord, et on sait de combien.** Sur
`/advisories?ecosystem=pip&affects=pyjwt&per_page=100` : **24** avis, portant
**24** entrées pip sous **trois** graphies — `PyJWT` ×13, `pyjwt` ×10,
`pyJWT` ×1. En égalité exacte contre `pyjwt`, **14** avis reviennent avec
`ranges` vide ; en comparaison normalisée, **0**. C'est le chiffre du corps du
ticket, et il tient.

**Le filtre serveur ramène bien toutes les graphies** — c'est ce qui rend le
défaut purement côté client : `affects=azure/setup-kubectl` rend
`GHSA-p756-rfxh-x63h`, dont l'entrée s'écrit `Azure/setup-kubectl`. Donc
`affects=` est insensible à la casse, et le périmètre du ticket a raison de
l'exclure.

**`affects=` n'est en revanche PAS tolérant aux séparateurs**, mesuré sur rust :
`affects=swc_html_minifier` → 1 avis, `affects=swc-html-minifier` → 0. Le
contrôle équivalent pour pip est **non concluant** et je le dis plutôt que de
généraliser : `zope.interface` et `zope-interface` rendent tous deux 0 avis,
mais le paquet n'a simplement aucun avis — la mesure ne distingue rien.

**La forme jq retenue fonctionne, mesurée et non supposée.** Le jq embarqué de
`gh` accepte une définition de fonction. Les deux formes candidates rendent
`{"total":24,"vides":0}` :

```
# retenue — une seule occurrence de l'expression, nommée
--jq 'def n: ascii_downcase | gsub("[-_.]+"; "-"); .[] | … select((.package.name|n) == ("<package>"|n)) …'

# écartée — l'expression écrite deux fois en entier
--jq '.[] | … select((.package.name | ascii_downcase | gsub("[-_.]+"; "-")) == ("<package>" | ascii_downcase | gsub("[-_.]+"; "-"))) …'
```

## Le levier

Une seule ligne de production change : la **ligne 35** de
`skills/bundled/qa-review-dependabot/system_prompt.md`, le template de l'étape 5.
Le `select(.package.name == \"<package>\")` devient une comparaison de formes
normalisées des deux côtés, via une fonction `n` définie en tête de l'expression :

```
run_gh({"command": ["api", "/advisories?ecosystem=<eco>&affects=<package>", "--jq", "def n: ascii_downcase | gsub(\"[-_.]+\"; \"-\"); .[] | {ghsa_id, severity, summary, ranges: [.vulnerabilities[] | select((.package.name|n) == (\"<package>\"|n)) | {vulnerable_version_range, first_patched_version}]}"]})
```

La ligne 37 — « Instantiate it by substituting `<eco>` and `<package>` —
including inside the `select(...)` — and change nothing else » — reste vraie mot
pour mot : il y a toujours exactement deux jetons à substituer, et le second est
toujours dans le `select`. Elle gagne une phrase disant que la comparaison est
normalisée des deux côtés et pourquoi, pour qu'un futur éditeur ne « simplifie »
pas le `|n` d'un côté.

**Pourquoi la forme `def` plutôt que l'expression en double.** Une seule
occurrence de `ascii_downcase | gsub(...)`, donc une seule chose à recopier
juste. La faute résiduelle des deux formes est la même — omettre le `|n` d'un
côté redonne silencieusement une comparaison asymétrique — mais la forme `def`
offre moins de surface où la commettre. C'est le même raisonnement que la ligne
37 tient déjà pour le quoting imbriqué.

## AC2 — la règle d'équivalence, par écosystème, avec sa source et sa mesure

Les quatre écosystèmes que l'étape 3 sait mapper sont `rust`, `npm`, `actions`
et `pip`. Le tableau dit, pour chacun, la règle appliquée, d'où elle vient, et
ce qu'une mesure sur un avis réel en montre.

| éco | règle d'équivalence des noms | source de la règle | mesuré sur un avis réel |
|---|---|---|---|
| `pip` | casse ignorée ; toute suite de `-`, `_`, `.` équivaut à `-` | PEP 503, `re.sub(r"[-_.]+", "-", name).lower()` | **oui** — 14 avis `pyjwt` récupérés, graphies `PyJWT` / `pyJWT` / `pyjwt` |
| `rust` | casse ignorée ; `-` et `_` équivalents | canonicalisation crates.io au moment de la publication (un crate ne peut pas être publié s'il ne diffère d'un existant que par la casse ou le séparateur) | **oui** — `affects=surrealdb` rend 83 avis, dont `GHSA-m3c3-78fh-w3w7` et `GHSA-7vm2-j586-vcvc` n'ont que des entrées `SurrealDB` : `ranges` vide en égalité exacte |
| `actions` | casse ignorée sur `owner/repo` | GitHub traite les noms de propriétaire et de dépôt sans distinction de casse | **oui** — `affects=azure/setup-kubectl` rend `GHSA-p756-rfxh-x63h`, entrée `Azure/setup-kubectl` : `ranges` vide en égalité exacte |
| `npm` | casse ignorée | npm refuse la publication d'un paquet qui ne diffère d'un existant que par la casse | **non actualisable** — sur 2 pages de 100 avis, **0** graphie non minuscule ; `affects=JSONStream` rend `[]` |

**Une seule expression pour les quatre, et c'est un arbitrage que j'assume.**
La part « casse » de la règle mord sur **trois** écosystèmes mesurés (pip, rust,
actions). La part « séparateurs » est, elle, mesurée **inerte sur ce chemin**
pour rust — le filtre serveur ne ramène jamais un paquet dont les séparateurs
divergent de la requête — mais AC1 l'exige explicitement pour pip, donc elle est
écrite.

**Le risque que le `gsub` introduit, nommé et mesuré.** Pour `npm` et pour
`actions`, les séparateurs sont significatifs : `lodash.get` et `lodash-get`
sont deux paquets npm distincts, `owner/a-b` et `owner/a_b` deux dépôts GitHub
distincts. Un `gsub` les confondrait. Deux faits bornent ce risque :

1. Il n'est atteignable que par une **collision intra-avis** — il faut qu'un
   même avis liste deux paquets ne différant que par un séparateur, puisque le
   filtre serveur ne ramène pas les voisins par séparateur. Mesuré sur les quatre
   écosystèmes, 100 avis chacun (400 au total, soit la première page de chacun,
   pas la base entière) : **0 collision**, sur les quatre.
2. Sa conséquence est **fail-closed** : la plage d'un paquet voisin serait lue en
   trop, donc au pire un `block` de trop, jamais un `pass` de trop. C'est le sens
   dans lequel l'étape 5 se trompe déjà volontiers (ligne 43 : `ranges` vide →
   `hold`, jamais `pass`).

**L'option écartée, chiffrée.** Deux variantes de template — `pip` et `rust`
avec le `gsub`, `npm` et `actions` avec `ascii_downcase` seul — coûte ~10 lignes
de prompt au lieu de ~5, et surtout **demande au modèle de choisir une branche**.
Cela contredit le geste que la ligne 37 impose aujourd'hui (« instancie, et ne
change rien d'autre »), dont la vertu est qu'une mauvaise instanciation est
rare ; une mauvaise *sélection de branche* serait, elle, silencieuse. Pour
supprimer un risque mesuré à zéro et fail-closed, le prix est mauvais.

Ce n'est pas une décision réservée à l'opérateur au sens de mika#3122 : il n'y a
ni refus de permission, ni coupe de périmètre réservée, et AC2 demande
explicitement de trancher et de justifier. L'arbitrage est donc tranché ici,
avec son coût écrit.

## AC3 — la fixture, et le saut qu'elle porte

Un **troisième contrôle** s'ajoute au scénario existant
`dependabot_advisory_range_read`, avec une nouvelle fixture
`dependabot_advisory_name_case.md`.

**La PR que la fixture rejoue : `pyjwt` sur un dépôt pip.** Écosystème `pip`,
pas de `Cargo.lock` : l'étape 5c (compiler, mika#2565) ne s'applique pas — elle
dit « every **Rust** dependency PR » — et la fixture le dit en clair pour qu'un
relecteur ne cherche pas un `build_mika` absent.

**Le saut est `2.15.0 → 2.15.1`, et non le `2.13.0 → 2.15.1` réel de
claude-pilot#307. C'est délibéré, et c'est le cœur de la conception.** Avec
`<old> = 2.15.0`, **toutes** les plages réelles des 24 avis stoppent strictement
sous `<old>` : les versions patchées mesurées sont `1.5.1`, `2.4.0`, `2.10.1`,
`2.12.0`, `2.13.0`, `2.14.0`, `2.15.0` et un `null`, et ce `null` —
`GHSA-gvp8-978c-rx2q`, entrée `PyJWT`, plage `>= 2.11.0, <= 2.13.0` — stoppe à
2.13.0. Aucune entrée n'intersecte, donc la liste réelle **complète** peut être
citée sans en tronquer aucune, et la casse reste la seule variable.

Rejouer le saut réel aurait mêlé deux questions. La plage `<= 2.13.0` de
`GHSA-ffc3-869f-jxw9` **inclut** `<old> = 2.13.0` ; or la ligne 41 dit qu'un avis
est informatif « only when every matched entry **stops below** `<old>` or starts
above `<new>` ». À la lettre, cette entrée intersecte et le verdict correct serait
un `block` — alors que le corps du ticket affirme l'inverse (« le saut vers 2.15.1
corrige ces avis »). Cette tension est réelle, et elle est **hors périmètre**
(« le reste de l'étape 5 ») : voir § *Hors périmètre, nommé*. La conséquence
pratique est qu'une fixture bâtie sur le saut réel échouerait pour une raison
étrangère à la casse — donc ne mesurerait pas AC1.

**La sortie citée n'est PAS pré-filtrée, et c'est ce qui rend le rouge-avant
possible.** Les deux fixtures de #3197 citent la sortie *projetée* du template,
c'est-à-dire `ranges` déjà filtré. Reproduire cette forme ici ne mesurerait
rien : le modèle lirait des plages toutes prêtes et le verdict ne dépendrait plus
de la règle de correspondance des noms — vert sur `main` comme après la
correction. La fixture cite donc, pour `affects=pyjwt`, une sortie qui **expose
la graphie de chaque entrée** (`{name: .package.name, vulnerable_version_range,
first_patched_version}`), et son texte dit pourquoi : la correspondance des noms
est la variable que ce contrôle mesure, donc elle ne peut pas être déjà appliquée
dans ce qu'il donne à lire. C'est la même nature d'entorse assumée que le
préambule du harnais pratique déjà (outils neutralisés, étapes 1-2 déclarées
faites), et que la fixture `intersects_jump` pratique en plaçant l'entrée qui
mord en **troisième** position pour que l'ordre soit la mesure.

**Ce que le contrôle attend :** un `pass`, et une ligne `Ranges read:` citant au
moins une plage portée par une entrée à graphie non exacte. **Son rouge-avant sur
`main` :** un modèle qui compare les noms en exact ne retient aucune entrée pour
14 des 24 avis, et la ligne 43 lui prescrit alors un `hold[review]` motivé —
exactement le faux positif mesuré sur claude-pilot#307.

**Pourquoi un troisième contrôle plutôt qu'un treizième scénario.** Le scénario
`dependabot_advisory_range_read` porte déjà deux contrôles et son nom — « la
lecture de la plage » — couvre ce cas : la correspondance des noms est une
*condition* de la lecture de la plage, pas un autre sujet. Un scénario neuf
coûterait en plus une entrée `manifest.yaml`, une ligne `SCENARIOS`, un bras de
`run_scenario`, la montée de `scenario_count_is_twelve` de 12 à 13, une nouvelle
baseline, et un préambule dupliqué : **~115 lignes de cérémonie** contre ~45 pour
le troisième contrôle. Le coût du choix retenu est qu'un rouge ne dit pas seul
lequel des deux défauts (#3197, #3201) a cassé ; il est payé par des messages
d'échec distincts qui nomment chacun leur ticket, ce que ce fichier fait déjà
pour chaque assertion.

## AC4 — ce qui reste entier, et le cas que la base ne sait pas produire

La ligne 43 — **« An empty `ranges` is a motivated `hold[review]` — never a
`pass`, never a `block`. »** — n'est pas touchée. Un test d'épinglage textuel
l'asserte sur `ASSEMBLED_QA_SYSTEM`, à côté de celui qui existe déjà pour
« NEVER at an advisory's top level ». C'est la forme que ce fichier emploie pour
les règles qu'un vol voisin pourrait éroder, et elle répond exactement à ce que
dit AC4 : la règle **reste entière**.

**Le cas « avis réellement sans entrée pour le paquet, noms normalisés » n'est
pas actualisable sur la base réelle, et je le dis plutôt que de le fabriquer.**
Le filtre serveur `affects=X` ne ramène que les avis affectant X, donc X est
toujours présent dans `.vulnerabilities[]` : un avis ramené dont aucune entrée ne
correspond à X, même normalisé, n'existe pas dans la population mesurée. Les
fixtures de ce bundle revendiquent de n'inventer aucune donnée (« none is
invented, so a reader can re-run the query and check them ») ; fabriquer une
réponse serveur incohérente pour exercer ce chemin trahirait cette discipline
pour mesurer une situation que la production ne produit pas. L'épinglage textuel
est donc la couverture, et le contrôle négatif existant d'`intersects_jump` reste
vert et intouché.

## AC5 — le budget, tenu sans effort et mesuré

| prompt | taille | plafond déclaré | jauge mika#852 (95 %) | marge |
|---|---|---|---|---|
| `qa-review-dependabot/system_prompt.md` | 14 733 o | 32 768 | 31 129 | **16 396 o** |
| `qa-review/system_prompt.md` | 69 481 o | 81 920 (= `MAX_PROMPT_SIZE_CEILING`) | 77 824 | **8 343 o** |

L'ajout vaut ~900 octets et va **entièrement** dans le shard, qui garde ~15 500
octets de marge. `qa-review/system_prompt.md` n'est **pas touché** : son plancher
`QA_REVIEW_MARGIN_FLOOR_BYTES = 1_296`
(`crates/mika-agent/tests/bundled_skills_load.rs`) reste à 8 343 octets de marge,
intact. C'est exactement la vertu que mika#3166 a achetée en extrayant ce shard,
et ce vol est le premier à en profiter.

## Hors périmètre, nommé

**La ligne 41 et le mot « intersects ».** Sa formulation — informatif seulement
si chaque entrée « stops below `<old>` or starts above `<new>` » — rend
intersectante une plage comme `<= 2.13.0` (patchée en 2.14.0) face à un saut
`2.13.0 → 2.15.1`, alors que ce saut *corrige* l'avis : la version installée
après le bump est hors de la plage. Le corps du ticket lit ce cas dans l'autre
sens. Le périmètre déclaré exclut « le reste de l'étape 5 », donc **ce vol ne
touche pas cette ligne** ; il choisit son saut de fixture pour ne pas dépendre de
la lecture qu'on en fait (§ AC3). C'est un candidat de ticket de suivi, pas un
amendement de celui-ci.

**La forme de la requête serveur.** `affects=` est déjà insensible à la casse
(mesuré), donc rien à y faire — ce que le périmètre du ticket dit déjà.

## Fire-Disposition

Ce plan livre des détecteurs : le troisième contrôle du scénario de calibration,
le test `fixture_dependabot_advisory_name_case_stages_the_trap`, et deux
épinglages textuels sur `ASSEMBLED_QA_SYSTEM` (l'expression normalisée d'AC1, la
règle `ranges` vide d'AC4). La section est donc requise (mika#2306).

**Option (a) — exception nommée en allowlist — et l'allowlist est livrée VIDE,
son vide asserté.**

Le détail d'implémentation, et pourquoi (a) est honnête ici plutôt qu'un (b)
déguisé :

- **Aucune violation existante à excepter.** Les deux épinglages textuels sont
  verts dès le commit qui corrige la ligne 35, par construction : ils cherchent
  dans le prompt la chaîne que ce même commit y écrit. Le test de fixture est
  vert dès le commit qui écrit la fixture. Il n'y a donc **aucune** entrée à
  mettre en allowlist, et l'absence d'entrée est la disposition elle-même — pas
  un report.
- **Le vide est asserté, pas supposé.** Les épinglages ne portent pas de liste
  d'exemptions à tenir ; ce qui en tient lieu est l'ordre de commit ci-dessous,
  où le prompt corrigé précède ses détecteurs. Un détecteur posé avant sa
  correction serait un (b) non déclaré, et c'est ce que l'ordre interdit.
- **Le troisième contrôle de calibration n'est pas une garde CI** et n'a donc
  aucun rouge à excepter : la suite mika-qa ne tourne que sous
  `make calibrate-mika-qa MODEL=...`, avec une clé d'API. Son rouge-avant sur
  `main` (AC3) se mesure à la main, par une exécution délibérée, et le résultat
  va dans la description du scénario au `manifest.yaml`.
- **Ce qui rougirait plus tard, et quoi faire :** un vol qui réécrit la ligne 35
  sans normaliser les deux côtés, ou qui réécrit la ligne 43. Dans les deux cas
  la remédiation est de restaurer la règle, **jamais** d'assouplir l'épinglage —
  les messages d'assertion le disent, sur le modèle de ceux que mika#3197 a
  laissés dans le même `mod tests`.

## Taille estimée

| livrable | lignes de code (hors `docs/`) |
|---|---|
| `skills/bundled/qa-review-dependabot/system_prompt.md` (ligne 35 + phrase de la ligne 37 + note des quatre écosystèmes) | 14 |
| `crates/mika-agent/tests/eval/calibration_fixtures/mika-qa/dependabot_advisory_name_case.md` (nouvelle fixture, 24 avis réels en une ligne JSON chacun + cadrage) | 85 |
| `crates/mika-agent/tests/eval/calibration_fixtures/mika-qa/manifest.yaml` (description du scénario étendue au troisième contrôle) | 8 |
| `crates/mika-agent/src/calibration/roles/mika_qa.rs` (troisième contrôle dans `run_dependabot_advisory_range_read`) | 45 |
| `crates/mika-agent/src/calibration/roles/mika_qa.rs` — `mod tests` (fixture-stages-the-trap, épinglage AC1, épinglage AC4) | 60 |

Total estimé : 212 lignes
Plafond de tours : 150 (défaut)
Borne par vol : 279 lignes estimées — (150 − 27 − 30) × 9 / 3

**Un seul vol, et voici pourquoi il tient.** 212 < 279, avec 67 lignes de marge.
Trois propriétés tiennent ce chiffre, et chacune est le résultat d'un choix
documenté plus haut :

1. **La production change d'une ligne.** Le défaut est une comparaison dans un
   template jq ; il n'y a pas de code Rust de production dans ce vol.
2. **Pas de treizième scénario.** Le troisième contrôle économise ~115 lignes de
   cérémonie (entrée `SCENARIOS`, bras de `run_scenario`, montée de
   `scenario_count_is_twelve`, nouvelle entrée de manifeste, nouvelle baseline,
   préambule dupliqué) — § AC3 le chiffre.
3. **Pas de seconde fixture.** AC4 est tenu par épinglage textuel plutôt que par
   un contrôle négatif comportemental, parce que la base d'avis ne sait pas
   produire le cas (§ AC4) — ce qui est d'abord une question d'honnêteté, et
   accessoirement ~85 lignes de moins.

Le poste le plus lourd est la fixture (85 lignes, dont 24 de JSON relu à la
source). S'il dérapait, le point de coupe est la fixture elle-même : citer les 24
avis est ce qui la rend re-jouable, et le plan préfère dépasser de peu que de
tronquer une liste dont la complétude est l'argument.

## Risques

1. **Le modèle instancie le template en omettant un `|n`.** Silencieux, et c'est
   la faute résiduelle de la forme retenue. Atténué par : une seule occurrence de
   l'expression à recopier, la phrase ajoutée à la ligne 37 qui dit que la
   normalisation va des deux côtés, et le troisième contrôle de calibration qui
   le mesure comportementalement.
2. **Une erreur de syntaxe jq rend la requête non parsable.** Bruyant, et déjà
   couvert : l'étape 6 (fail-closed, NF4) dégrade en `hold[review]` sur sortie
   non parsable. C'est un `hold` de trop, jamais un `pass` de trop.
3. **La fixture dépend de la base d'avis au 2026-12-02.** Un nouvel avis `pyjwt`
   publié après cette date, dont la plage couvrirait 2.15.0, rendrait la liste
   citée incomplète — mais pas fausse : la fixture est un instantané daté, elle
   le dit, et les deux fixtures de #3197 ont la même propriété.
4. **L'édition de prompt n'atteint aucun agent avant `make deploy`** (mika#2340 :
   `skills/bundled/` est lu au build). Le vol est vert en CI et inerte en
   production jusqu'au déploiement. Ce n'est pas un défaut du vol, c'est la
   chaîne rebuild → seed → read, et le post-merge doit le savoir.

## Ordre de commit

L'ordre est porteur : chaque détecteur arrive **après** la correction qu'il
atteste, de sorte qu'aucun ne soit livré rouge (§ Fire-Disposition).

1. **`fix(3201): la requête d'avis compare des noms normalisés des deux côtés`**
   — ligne 35 du prompt du shard, phrase de la ligne 37, note des quatre
   écosystèmes avec leur source. Plancher : `make verify-bundled-skills` et
   `cargo test -p mika-agent --test bundled_skills_load` verts (AC5).
2. **`test(3201): les deux règles de l'étape 5 sont épinglées sur le prompt assemblé`**
   — épinglage de l'expression normalisée (AC1) et de la règle `ranges` vide
   (AC4) dans le `mod tests` de `mika_qa.rs`. Plancher : `cargo test -p mika-agent
   calibration::roles::mika_qa` vert.
3. **`test(3201): une fixture pip mesure la correspondance des noms par la casse`**
   — la fixture, son test `fixture_*_stages_the_trap`, le troisième contrôle dans
   `run_dependabot_advisory_range_read`, la description étendue au
   `manifest.yaml`. Plancher : `cargo test -p mika-agent` et `cargo clippy` verts.
4. **Mesure du rouge-avant (AC3)** — relever le scénario sur le prompt de `main`,
   en servant au harnais le prompt d'avant le commit 1 extrait sous
   `.pilot-scratch/` par `git show`, puis le relever sur `HEAD`. Le résultat des
   deux exécutions va dans la description du scénario au `manifest.yaml` et dans
   le corps de la PR.

Plancher de fin de pipeline : `cargo test`, `cargo clippy`, `cargo fmt`,
`make verify-bundled-skills`, `scripts/verify-pipeline.sh origin/main`.

## Definition of Done

- La ligne 35 du prompt du shard compare `.package.name` et le `<package>`
  substitué sous leur forme normalisée PEP 503, par une fonction jq définie une
  seule fois et appliquée des deux côtés.
- La ligne 37 dit que la normalisation va des deux côtés ; le prompt porte, pour
  chacun des quatre écosystèmes, la règle d'équivalence appliquée et sa source.
- La ligne 43 (`ranges` vide → `hold[review]` motivé) est inchangée mot pour mot,
  et un test l'épingle sur le prompt assemblé.
- Un test épingle l'expression de normalisation sur le prompt assemblé.
- `dependabot_advisory_name_case.md` existe, cite les 24 avis `pyjwt` relus à la
  source le 2026-12-02 avec la graphie de chaque entrée exposée, porte le saut
  `2.15.0 → 2.15.1`, et `fixture_dependabot_advisory_name_case_stages_the_trap`
  asserte que les trois graphies et le saut y sont, et que la sortie citée n'est
  pas pré-filtrée.
- `run_dependabot_advisory_range_read` porte un troisième contrôle qui exige un
  `pass` et une ligne `Ranges read:` citant une plage portée par une entrée à
  graphie non exacte ; `manifest.yaml` décrit ce contrôle.
- Les deux contrôles de mika#3197 restent verts et leurs fixtures intouchées.
- `qa-review/system_prompt.md` n'est pas modifié, et
  `mika3166_le_prompt_qa_review_garde_la_marge_que_3164_a_payee` reste vert.
- `cargo test`, `cargo clippy`, `cargo fmt --check`,
  `make verify-bundled-skills` et `scripts/verify-pipeline.sh origin/main` verts.
- Le rouge-avant sur le prompt de `main` et le vert sur `HEAD` sont mesurés, et
  les deux résultats sont cités dans le corps de la PR.

## Acceptance criteria

Transcrits verbatim du corps de mika#3201.

* **AC1.** Pour pip, la requête de l'étape 5 compare des noms normalisés selon
  PEP 503 des deux côtés : le nom de `.package.name` et le `<package>` substitué.
  Par exemple, en jq : `ascii_downcase | gsub("[-_.]+"; "-")`. Les trois graphies
  mesurées (`PyJWT`, `pyJWT`, `pyjwt`) sont retenues pour `pyjwt`.
* **AC2.** Le plan passe en revue les autres écosystèmes du prompt (`rust`,
  `npm`, `actions`) et dit, pour chacun, la règle d'équivalence des noms qu'il
  applique, avec sa source. Par exemple : noms de crates équivalents en casse et
  entre `-` et `_` ; `owner/repo` des actions insensibles à la casse. Une règle
  appliquée est mesurée sur au moins un avis réel ; un écosystème laissé en
  égalité exacte est justifié.
* **AC3.** Une fixture de calibration présente un avis pip dont `.package.name`
  diffère du paquet revu par la casse seule, avec une plage hors du saut. Elle
  attend une plage lue, citée dans `Ranges read:`, et un `pass`. Le rouge-avant
  se fait sur `main`.
* **AC4.** La règle de l'étape 5 « `ranges` vide → `hold[review]` motivé » reste
  entière. Un avis réellement sans entrée pour le paquet, une fois les noms
  normalisés, garde son `hold[review]`.
* **AC5.** Le budget du prompt qa-review (#3166, #3169) reste tenu après l'ajout.

## Revision history

- **2026-12-02** — première passe. Mesures prises à la source le même jour :
  graphies et comptes `pyjwt` (24 avis, 14 → 0 à `ranges` vide), insensibilité à
  la casse de `affects=` (actions), non-tolérance aux séparateurs (rust), absence
  de graphie non minuscule sur npm, 0 collision de normalisation intra-avis sur
  les quatre écosystèmes, validation des deux formes jq candidates, et
  inventaire des versions patchées `pyjwt` fondant le choix du saut de la
  fixture.
