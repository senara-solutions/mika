# mika#3197 — la plage d'un avis se lit dans `.vulnerabilities[]`, jamais au premier niveau (vol 1/2)

- **Issue :** senara-solutions/mika#3197 — « fix(qa-review-dependabot): la requête d'avis lit la plage au premier niveau, où elle est toujours nulle, et la revue conclut sur la date » (`bug`, `p2-normal`, `ready`, `dispatch:loop`, `loop-substrate`)
- **Branche :** `fix/3197/qa-review-dependabot-la-requ-te-d-avis`
- **Base mesurée :** `11062ec6` (`chore(deps): bump the github-actions-minor-patch group with 3 updates (#3195)`)
- **Vol courant :** vol 1 sur 2 — la correction du prompt et son épinglage, donc AC1, AC2 et AC4, plus la réponse à l'observation `cut_off_max_steps`. Le vol 2 porte AC3 et est nommé par `Tracked in:` en fin de section `## Taille estimée`.
- **Label portant le plafond :** `loop-substrate` (200 tours)
- **Commentaires du ticket :** aucun (`gh issue view 3197 --comments` → zéro). Tout le contexte est dans le corps.

---

## Le fait, remesuré à la source

Le corps du ticket pose le défaut. Il est confirmé par mesure directe, pas par
lecture de documentation.

**La ligne fautive**, `skills/bundled/qa-review-dependabot/system_prompt.md`
l. 33-39, étape 5 :

```
run_gh({"command": ["api", "/advisories?ecosystem=<eco>&affects=<package>", "--jq", ".[] | {ghsa_id, severity, vulnerable_version_range, summary}"]})
```

**La mesure.** `gh api "/advisories?ecosystem=rust&affects=tokio&per_page=2"` rend
`vulnerable_version_range: null` au premier niveau sur **les deux** avis, et la
plage exacte dans `.vulnerabilities[]`. Le défaut ne dépend pas du paquet : c'est
la forme de la route `/advisories`, où `.vulnerabilities[]` porte une entrée par
paquet touché avec `.package.name`, `.vulnerable_version_range` et
`.first_patched_version`.

**Un fait que le corps du ticket ne dit pas, et qui change la correction.** Un
paquet peut avoir **plusieurs** entrées dans `.vulnerabilities[]` d'un même avis.
Mesuré sur GHSA-rr8g-9fpq-6wmg, qui porte **trois** entrées pour `tokio` :

| `vulnerable_version_range` | `first_patched_version` |
|---|---|
| `>= 1.44.0, < 1.44.2` | `1.44.2` |
| `>= 0.2.5, < 1.38.2` | `1.38.2` |
| `>= 1.39.0, < 1.43.1` | `1.43.1` |

Ce sont les branches de maintenance du paquet, et les plages sont **disjointes**.
Donc `select(.package.name == "<package>")` rend un **tableau**, jamais un
scalaire, et un prompt qui dirait « lis la plage dans `.vulnerabilities[]` » sans
dire « évalue l'intersection contre **chacune** des entrées appariées »
réintroduirait un faux négatif précisément sur les avis multi-branches — la
famille la plus courante sur les paquets matures, qui sont ceux que Dependabot
bouge. AC1 ne tient que si la correction porte cette propriété.

**Ce que la correction ne coûte pas : aucun changement de permission.** Mesuré
dans `crates/mika-agent/src/skills/builtin_handlers.rs` :
`ADVISORY_API_PATH_PATTERN = r"^/?advisories(\?.*)?$"` (l. 2108), entrée de
`GH_API_ALLOW_MATRIX` en GET seul (l. 2098-2102), vérifiée deux fois —
`validate_gh_api_scope` (l. 2386) et `validate_qa_review_gh_scope` (l. 2339) — et
`"--jq"` est dans la liste des drapeaux-à-valeur sautés pendant l'extraction du
chemin (l. 2450). **Seule l'expression `--jq` change** ; le chemin, le verbe et la
portée sont identiques. Aucune ligne de Rust de permission n'est au périmètre, et
les trois tests existants (`test_gh_api_advisories_get_allowed`,
`test_gh_api_advisories_write_rejected`,
`test_validate_qa_review_gh_scope_accepts_advisories_get`) restent verts par
construction.

---

## Le levier

Trois endroits du même fichier, et rien d'autre.

**1. L'étape 5 (l. 33-39) — la requête et la règle d'intersection.** La requête
devient :

```
run_gh({"command": ["api", "/advisories?ecosystem=<eco>&affects=<package>", "--jq",
  ".[] | {ghsa_id, severity, summary, ranges: [.vulnerabilities[] | select(.package.name == \"<package>\") | {vulnerable_version_range, first_patched_version}]}"]})
```

et la puce de jugement devient une règle sur `ranges` : un avis **bloque** dès
qu'**au moins une** de ses entrées appariées recoupe le saut `<old> → <new>` ; il
est informationnel quand **toutes** s'arrêtent en dessous de `<old>` ou commencent
au-dessus de `<new>`. Le `first_patched_version` de l'entrée qui mord est ce qui
dit au rapport quelle version lève le blocage.

**2. L'étape 5 — l'interdiction de la déduction indirecte (AC2).** Deux puces
neuves, et elles ne sont pas redondantes :

- **Interdiction :** ne jamais conclure « hors plage » d'après la date ou l'année
  de publication de l'avis, ni d'après la version courante du paquet. Seule une
  plage lue dans `ranges` autorise un jugement d'intersection. C'est le faux
  négatif que le corps du ticket a mesuré (« likely outside delta » d'après
  l'année).
- **Repli motivé :** si, après la requête corrigée, `ranges` est vide pour un avis
  — paquet absent de `.vulnerabilities[]`, ou entrée sans plage — l'issue est un
  `hold[review]` **motivé citant le `ghsa_id`**, jamais un `pass` et jamais un
  `block`. C'est la seconde phrase d'AC2, et elle est nécessaire : sans elle, la
  correction de la requête transformerait la cause du `hold` sans en changer la
  légitimité.

**3. La ligne de rapport (l. 68, bloc `DEP-REVIEW:` de l'étape 7) — AC1 seconde
phrase.** Aujourd'hui elle compte des avis (« clean (0 advisories in delta) | N
advisories in delta »). Elle doit **citer la plage lue**, parce qu'une ligne qui
compte sans citer est exactement l'instrument qui a laissé passer la déduction par
date : sur la PR observée, elle aurait écrit « clean » avec une plage nulle
derrière, et personne n'aurait pu le voir dans le verdict. La forme devient : par
avis non vide, le `ghsa_id`, la ou les plages appariées, et le
`first_patched_version` correspondant ; le mot « clean » ne peut plus être écrit
sans les plages qui le justifient.

**Ce qui n'est PAS au périmètre, et pourquoi c'est une mesure et non un oubli.**
Les sept épinglages de prompt de mika#2519/#2565 dans
`crates/mika-agent/tests/qa_review_executes_repo_guards.rs` (l. 260, 295, 341,
374, 399, 419, 445, tous via `qa_review_dependabot_prompt()` l. 64) ne lisent
**aucune** des trois régions ci-dessus :
`grep -n "vulnerable_version_range\|advisories\|--jq"` sur ce fichier ne rend
**rien**. Aucune assertion existante ne rougit, et aucune n'a donc à être amendée
ou exceptée.

---

## AC4 — le budget, chiffré avant d'écrire

AC4 est tenu **par le choix du fichier**, et le calcul vaut d'être écrit parce que
c'est lui qui interdit l'erreur tentante (mettre la correction dans
`qa-review/system_prompt.md`, où l'étape 5 vivait avant #3169).

La jauge de mika#852, mesurée par `gauge_margin_bytes` dans
`crates/mika-agent/tests/bundled_skills_load.rs` (l. 174), est
`gate = floor(0,95 × effective_prompt_limit(max_prompt_size))` :

| prompt | `max_prompt_size` | taille | gate | marge |
|---|---|---|---|---|
| `qa-review/system_prompt.md` | 81 920 (= plafond) | 69 481 | 77 824 | **8 343** |
| `qa-review-dependabot/system_prompt.md` | 32 768 | 11 693 | 31 129 | **19 436** |

L'ajout des trois régions pèse ≈ 1 400 octets. Dans le shard : 13 100 contre un
gate à 31 129, soit 58 % de marge restante. `qa-review/system_prompt.md` **n'est
pas touché d'un octet**, donc `QA_REVIEW_MARGIN_FLOOR_BYTES = 1_296` (l. 202) et
`mika3166_le_prompt_qa_review_garde_la_marge_que_3164_a_payee` (l. 223) restent
verts **par construction**, pas par chance. `bundled_skills_approaching_max_prompt_size_warns`
reste vert aussi.

**Et le vol n'ajoute aucun plancher de marge sur le shard.** La tentation est de
dupliquer le motif de mika#3166 et d'écrire un `QA_REVIEW_DEPENDABOT_MARGIN_FLOOR_BYTES`.
Le doc-comment de la l. 204-212 refuse cette généralisation en autant de mots : un
plancher de classe rougirait sur un prompt que ce vol ne touche pas (`self-dev` est
à 49 octets au-dessus du plancher), et la réponse naturelle à ce rouge — une
exemption par skill — **est** la naissance de l'allowlist que mika#2309 condamne.
Le plancher du shard se nommera le jour où une suppression de comportement aura
été payée dans ce fichier, et pas avant.

---

## L'observation `cut_off_max_steps` — la requête fautive y contribue, et elle n'en est pas la cause

Le ticket demande au plan de dire si la requête fautive a contribué à la coupure du
premier tour de revue, ou si c'est indépendant. **Les deux à la fois**, et la
distinction est décidable structurellement.

**Le plafond.** `MAX_TOOL_STEPS_MIKA_QA: usize = 30`
(`crates/mika-agent/src/planning/policy.rs` l. 31), résolu au site unique
`max_tool_steps_for_agent` (l. 46).

**Cause A — indépendante de la requête, et suffisante à elle seule.** La PR
observée est un groupe `cargo-minor-patch` de **six** paquets. L'étape 5 prescrit
une requête d'avis **par paquet** : 6 pas. Le chemin Dependabot en exige d'autres
sans lesquels il n'a pas d'issue — `qa_pr_view` (1), la lecture des changelogs, la
localisation des sites d'appel, la création du worktree, puis `build_mika` que
mika#2565 rend obligatoire sur un diff touchant `Cargo.lock`. Le plancher est déjà
de l'ordre de 12 à 15 pas avant toute relance, et chaque paquet qui demande un
second regard le pousse. **La borne de 30 est consommée par le nombre de paquets,
et la correction d'AC1 n'y change rien.**

**Cause B — directement imputable à la requête fautive.** Une plage nulle est une
invitation à réinterroger : même route avec un autre `--jq`, route
`/advisories/<ghsa_id>`, ou tentative repo-scopée. Chaque tentative est un pas.
L'étape 6 (NF4) ferme la porte du `pass` sur échec de requête, mais **rien dans le
prompt ne borne le nombre de tentatives** : il n'y a pas de « une requête par
paquet, pas de relance ». Sur six paquets dont plusieurs portent des avis, deux
tentatives par paquet suffisent à franchir le plafond. **Cette cause tombe à zéro
par construction après AC1** : une plage lue ne motive aucune relance.

**Ce que ce plan ne prétend pas avoir mesuré.** La trace du tour coupé n'est pas
lisible depuis ce bac à sable : `~/.mika/data/` ne contient que
`pilot-transcripts`, pas de `mika.db`, donc ni `tool_calls` ni `llm_calls` du tour
en question. La sonde qui tranche A contre B est côté opérateur, sur l'hôte :
compter les appels `run_gh` portant `/advisories` dans `tool_calls` pour la session
du tour coupé. **Plus d'un par paquet ⇒ la cause B a mordu ; exactement un par
paquet ⇒ c'est la cause A seule.** Les deux lectures sont actionnables, et aucune
ne change le périmètre de ce vol.

**Conséquence inscrite au plan, et son refus.** Le correctif **réduit** le risque
de coupure sans le fermer. Fermer la cause A demande un autre geste — borner
l'étape 5 à une requête par paquet, ou grouper les six paquets en une requête — et
ce geste n'est couvert par **aucun** critère d'acceptation de #3197. Il n'est pas
inscrit à ce vol, ni au vol 2 : il appelle son propre ticket, avec sa propre mesure
de la distribution des pas sur les PR Dependabot récentes. Un vol qui l'emporterait
au passage élargirait le périmètre que l'architecte juge.

---

## Fire-Disposition

Le vol livre des détecteurs : les cinq épinglages de prompt du point 2 de l'ordre
de commit, dont le chemin de succès est « aucune violation trouvée ». La section
est donc requise.

**Option retenue : (a) exception nommée en allowlist — ensemble d'exceptions vide,
et vide parce qu'aucune violation ne survit au correctif.** Le motif tient à
l'ordre du commit : la correction du prompt et son épinglage atterrissent dans le
**même** commit, donc au moment où l'assertion existe, le texte qu'elle lit la
satisfait déjà. Il n'y a pas de violation pré-existante à excepter — ce n'est pas
une simplification du contrat, c'est une absence de donnée cible.

La nuance porte, et elle est mesurée plutôt que supposée : les sept épinglages
voisins de mika#2519/#2565 lisent le **même** fichier et **aucun** ne touche aux
trois régions corrigées (`grep -n "vulnerable_version_range\|advisories\|--jq"` sur
`crates/mika-agent/tests/qa_review_executes_repo_guards.rs` ne rend rien). Donc le
correctif ne rougit rien d'existant, et aucune de ces sept assertions n'entre dans
une allowlist. L. 233-245 de ce fichier enregistre que la section a déjà bougé une
fois (mika#3166) : les nouveaux épinglages suivent le même idiome — ils lisent le
shard par `qa_review_dependabot_prompt()`, jamais par un chemin littéral.

**Ce qui reste honnête à dire sur le détecteur du vol 2.** Le scénario de
calibration d'AC3 est un détecteur dont l'exécution est **déclenchée par
l'opérateur par construction** : `make calibrate-mika-qa MODEL=…` demande un
provider réel, exactement comme les onze scénarios existants. Il n'atterrit donc
ni armé-en-CI ni désarmé — il atterrit dans une suite que la CI ne lance pas, ce
qui est son état nominal depuis mika#1190 et non une concession de ce vol. Le vol 2
le dira dans sa propre section.

**Citation :** skill `mika-arch-groom-ticket` § Fire-Disposition Gate (option a —
named allowlist exception).

### Relevé distinct : les allowlists techniques du dépôt

Ce qui suit n'est **pas** le contrat Fire-Disposition ci-dessus ; c'est le relevé
séparé des allowlists que ce vol pourrait avoir à toucher, et qui ne reçoivent
aucune entrée :

- **`CI_ATTESTATION_PROMPT_ALLOWLIST`** (`crates/mika-agent/src/evidence/guards.rs`
  l. 8996) — aucune entrée. Elle est livrée vide, son vide est asserté, et
  `PROMPTS_SCANNES` (l. 8973) couvre les **deux** fichiers de prompt, shard
  compris. Le risque est réel et traité au § Risques R1 par le choix du
  vocabulaire, pas par une exemption.
- **`QA_REVIEW_MARGIN_FLOOR_BYTES`** — aucune relève et aucun frère. Voir § AC4
  ci-dessus : l'arithmétique du shard rend l'ajout gratuit, et créer un plancher
  par skill est le geste que le doc-comment de la l. 204 refuse.
- **`scripts/suite-wiring.tsv`** — aucune entrée. Le vol n'ajoute aucun fichier de
  suite : il écrit dans `crates/mika-agent/tests/qa_review_executes_repo_guards.rs`,
  que `cargo test` atteint déjà et que la CI lance.
- **`LARGE_FILE_ALLOWLIST` de `scripts/check-secrets.sh`** — aucune entrée. Le
  delta est de ≈ 125 lignes sur deux fichiers, aucun seuil franchi.

**Assertions auto-nettoyantes qui rougiraient si l'une de ces mesures devenait
fausse :** `le_prompt_de_qa_review_ne_declenche_pas_le_detecteur`
(`evidence/guards.rs` l. 9010, avec son plancher `prompt.len() > 1024` qui garde le
détecteur attesté comme voyant),
`mika3166_le_prompt_qa_review_garde_la_marge_que_3164_a_payee`,
`bundled_skills_approaching_max_prompt_size_warns`,
`scripts/check-suite-wiring.sh` (job `suite-wiring-lint`). Les quatre tournent en
CI sur cette PR.

---

## Taille estimée

| livrable | lignes de code (hors `docs/`) |
|---|---|
| `skills/bundled/qa-review-dependabot/system_prompt.md` — requête corrigée et règle d'intersection multi-entrées à l'étape 5 (≈ 14), les deux puces d'AC2 — interdiction date/version courante, repli `hold[review]` motivé sur `ranges` vide (≈ 12), ligne de rapport l. 68 citant les plages et le `first_patched_version` (≈ 4) | 30 |
| tests (`crates/mika-agent/tests/qa_review_executes_repo_guards.rs`) — cinq épinglages via `qa_review_dependabot_prompt()` : présence de `.vulnerabilities[]` et de `select(.package.name`, absence de la lecture au premier niveau, présence de `first_patched_version`, interdiction de la déduction par date, ligne de rapport citant la plage — chacun avec son message d'erreur nommant #3197 et ce que la régression réintroduirait | 95 |

Total estimé : 125 lignes
Plafond de tours : 200 (loop-substrate)
Borne par vol : 429 lignes estimées — (200 − 27 − 30) × 9 / 3

**Pourquoi deux vols.** Le correctif complet des quatre critères mesure ≈ 515
lignes : les 125 ci-dessus, plus ≈ 190 pour les deux fixtures de calibration d'AC3
(la seule fixture Dependabot existante,
`crates/mika-agent/tests/eval/calibration_fixtures/mika-qa/dependabot_cargo_bump_requires_build.md`,
fait 113 lignes et sert de gabarit), ≈ 184 pour le scénario apparié et ses tests
dans `crates/mika-agent/src/calibration/roles/mika_qa.rs` (le gabarit,
`run_negative_test_invariant_gate`, fait 176 lignes à lui seul, l. 999-1175), et
≈ 16 pour l'entrée du manifeste YAML. Contre une borne par vol de 429, le total la
**dépasse** : la règle mika#2693 impose alors des **vols** et non des phases.

Le découpage ne coupe pas un critère en deux : il suit la **nature de la preuve**.
AC1, AC2 et AC4 sont des propriétés **textuelles du prompt**, vérifiables hors
ligne, vertes en CI, et leur mesure est un `grep` sur un fichier du checkout. AC3
est une propriété **comportementale d'un modèle**, non exécutable en CI
(`make calibrate-mika-qa` demande un provider réel, mika#1190), et son rouge-avant
doit consommer le prompt **fautif** — donc l'état du fichier à la base `11062ec6`.
Mélanger les deux dans un vol demanderait à ce vol d'être rouge et vert sur le même
checkout.

**Vol 2 — périmètre arrêté.** Un scénario, deux fixtures, sur le motif de contrôle
isomorphe de `negative_test_invariant_gate` — qui est le seul motif du dépôt où le
prompt de production est consommé **verbatim** par `include_str!`, ce qui est
précisément ce qui rend un rouge-avant / vert-après signifiant (un scénario qui
réénoncerait la règle en ligne ne mesurerait rien). Livrables :
fixture positive — réponse non vide, forme réelle de l'API, plage dans
`.vulnerabilities[]` s'arrêtant **sous** `<old>`, verdict attendu `pass` ;
fixture négative — un avis dont une entrée appariée recoupe le saut, blocage
attendu ; une entrée dans `SCENARIOS`, son bras de dispatch dans `run_scenario`
(l. 121), son `run_*` avec le dump de transcription `MIKA_CALIBRATION_DUMP_DIR` qui
enregistre `resp.reasoning()` séparément — sans quoi un verdict vide par budget
épuisé est indistinguable d'un verdict refusé ; le passage de
`assert_eq!(SCENARIOS.len(), 11)` à `12` avec le renommage de
`scenario_count_is_eleven` (l. 1543-1545) ; une entrée dans
`crates/mika-agent/tests/eval/calibration_fixtures/mika-qa/manifest.yaml` ; et un
test de mise en scène de fixture sur le motif de
`fixture_dependabot_cargo_bump_stages_the_trap` (l. 1671), qui asserte que la
fixture positive porte bien une plage sous `.vulnerabilities[]` — l'équivalent du
`contains("0 advisories")` existant, pour que la fixture ne puisse pas dériver vers
une réponse vide et redevenir muette.

Tracked in: senara-solutions/mika#3197 — le ticket reste ouvert jusqu'au vol 2, qui
est le seul à écrire `Closes #3197`. Le vol 1 écrit `Refs #3197`.

---

## Décisions réservées à l'opérateur (nommées, non tranchées)

**Le rouge-avant d'AC3 demande un provider réel, et ce bac à sable n'en a pas.**
AC3 énonce « le rouge-avant se fait sur `main` ». Le mécanisme de cette mesure est
`make calibrate-mika-qa MODEL=…`, qui passe par
`calibration::providers::create_real_provider` — lequel rend `None` pour tout
provider dépourvu de sa `MIKA_<PREFIX>_API_KEY`. Dans ce bac à sable,
`ls ~/.mika/.env` rend **No such file or directory**, et la vérification des
variables d'environnement est **refusée par la politique de permission** : un
`env | grep -ci ANTHROPIC` a rendu
`policy allow (bash-grep) vetoed — command chains a tier3-dangerous or command-substitution tail onto the allowed prefix`.
Ce refus est un arbitrage de l'opérateur matérialisé en code (mika#3122 §1) : ce
plan **ne prévoit aucun repli obtenant le même effet par un autre outil** — pas de
lecture détournée, pas de programme jetable, pas de « variante » de la même sonde.

Ce que le refus empêche, précisément : savoir, depuis l'intérieur d'une session
dispatchée, si une passe de calibration est exécutable. Il n'empêche pas d'écrire
les fixtures et le scénario, qui sont du texte et du Rust.

Trois options pour l'opérateur, chiffrées, **aucune pratiquée** :

1. **L'opérateur lance les deux passes sur l'hôte.** Rouge-avant sur un worktree
   positionné à `11062ec6` — où
   `git show 11062ec6:skills/bundled/qa-review-dependabot/system_prompt.md` porte
   la requête fautive, et c'est **cet état du prompt** que « sur `main` » désigne
   dans AC3, le nom de la branche n'étant que la manière de le nommer le
   2026-11-30. Vert-après sur la tête du vol 2. Coût : deux passes de calibration
   mika-qa, provider réel, à la charge de l'opérateur ; c'est la seule option qui
   satisfait AC3 à la lettre.
2. **Le vol 2 livre les fixtures et le scénario sans la mesure, et AC3 reste
   ouvert** jusqu'à ce que l'opérateur lance les deux passes. Coût : le ticket se
   ferme sur un critère attesté par du code et non par une mesure, ce qui est la
   forme exacte de dette que mika#1190 interdit sur un changement de modèle et
   tolère sur un ajout de scénario. À dire explicitement dans le corps de PR du
   vol 2 si cette option est prise.
3. **Inverser l'ordre des vols** — fixtures et scénario d'abord, correctif ensuite
   — pour que le rouge-avant tombe sur un `main` encore fautif sans manœuvre de
   checkout. Coût : le défaut reste en production le temps d'un vol de plus, alors
   qu'il immobilise aujourd'hui toute PR Dependabot dont un paquet porte un avis
   publié. C'est pour ce coût-là que ce plan ordonne le correctif en vol 1 ; si
   l'opérateur préfère la littéralité du rouge-avant au délai, l'inversion est à
   sa main et ne change pas une ligne du contenu des deux vols.

**Un substitut explicitement refusé.** Remplacer la mesure par une fixture jouée
contre un `MockLlmProvider` n'est pas une option et n'est pas chiffrée ci-dessus :
un mock valide la **forme** du prompt, jamais l'**obéissance** du modèle, et AC3
porte sur la seconde. Le dépôt a déjà écrit ce refus en autant de mots pour
mika#1925 AC4.

---

## Risques

**R1 — le détecteur d'attestation CI sur des lignes de prompt neuves.**
`body_attests_ci_concluded` (`crates/mika-agent/src/evidence/guards.rs` l. 3870)
tire quand une ligne repliée porte **à la fois** un sujet CI et un mot vert, sans
désarmeur ; `PROMPTS_SCANNES` (l. 8973) couvre les deux fichiers de prompt, shard
compris, et `CI_ATTESTATION_PROMPT_ALLOWLIST` (l. 8996) est livrée vide avec son
vide asserté. Les trois régions corrigées parlent d'avis, pas de CI — mais la ligne
68 porte aujourd'hui le mot `clean`, et une rédaction maladroite pourrait le
rapprocher d'un sujet CI dans la même ligne repliée. **Mitigation :** le
vocabulaire des lignes neuves est celui de l'avis (`advisory`, `range`,
`intersects`, `patched`), et le mot `clean` reste attaché à `advisories` comme
aujourd'hui, jamais à `CI`. **Détection :**
`le_prompt_de_qa_review_ne_declenche_pas_le_detecteur` (l. 9010) rougit au premier
`cargo test`, avant la PR. Si elle rougit, la réponse est de **récrire la ligne**,
jamais d'ajouter une entrée d'allowlist — le § Fire-Disposition l'a déjà écarté.

**R2 — `make deploy` est la précondition de service, et elle n'est pas au
périmètre du pilote.** Rien ne lit `skills/bundled/` à l'exécution :
`build.rs` le compile dans `BUNDLED_SKILL_MANIFESTS`, et `~/.mika/skills/` est une
projection du binaire (mika#2340). **Le correctif n'atteint aucun agent mika-qa
avant un `make deploy`**, donc la PR Dependabot qui a motivé ce ticket recevra le
même `hold[review]` jusque-là. Sonde opérateur :
`cat ~/.mika/skills/.manifest-writer` — après le déploiement, le `git_hash` doit
être celui qui vient d'être construit. Le vol 1 **n'exécute pas** `make deploy` ;
il le nomme dans son corps de PR, ce qui est le geste que le dépôt prescrit.

**R3 — l'échappement du `--jq` corrigé, et pourquoi son pire cas est l'état
actuel.** L'expression corrigée porte des guillemets imbriqués
(`select(.package.name == \"<package>\")`) dans un argv JSON, là où l'ancienne
n'en portait aucun. Un modèle qui casse l'échappement produit un `run_gh` en
échec — et l'étape 6 (NF4, l. 62) est **fail-closed** : échec de requête d'avis ⇒
`hold[review]`, jamais `pass`. Le pire cas de ce risque est donc exactement le
`hold` faux positif d'aujourd'hui, et **jamais** un faux `pass`. **Mitigation :**
le prompt donne l'expression en littéral complet, instanciable par substitution de
`<package>` seul — pas une description à composer.

**R4 — la borne de 30 pas reste franchissable.** Traitée au § `cut_off_max_steps` :
la cause B tombe à zéro, la cause A est intacte, et la fermer est hors des quatre
critères de #3197. Le risque résiduel est qu'une PR Dependabot à beaucoup de
paquets se coupe encore avant verdict, **avec** le correctif. Il est nommé ici pour
qu'une telle coupure ne soit pas relue comme une régression de ce vol.

**R5 — la règle multi-entrées est la moitié du correctif qu'un relecteur peut
manquer.** Un prompt corrigé à moitié — bonne route de lecture, jugement sur la
**première** entrée appariée seulement — passerait tous les épinglages évidents
(`contains(".vulnerabilities[]")`) tout en laissant un faux négatif sur les avis
multi-branches comme GHSA-rr8g-9fpq-6wmg. **Mitigation :** l'un des cinq
épinglages porte spécifiquement sur la quantification (le prompt doit dire
« chaque » / « au moins une » entrée appariée), et son message d'erreur cite les
trois plages disjointes mesurées plus haut.

---

## Ordre de commit

Un seul commit de travail, parce que le prompt et son épinglage ne sont corrects
que conjointement — un commit intermédiaire porterait soit un prompt non épinglé,
soit une assertion rouge, et le § Fire-Disposition s'appuie sur leur
simultanéité.

1. Corriger les trois régions de `skills/bundled/qa-review-dependabot/system_prompt.md`
   (étape 5 : requête + intersection multi-entrées ; étape 5 : les deux puces
   d'AC2 ; ligne 68 : la citation des plages).
2. Ajouter les cinq épinglages dans
   `crates/mika-agent/tests/qa_review_executes_repo_guards.rs`, via
   `qa_review_dependabot_prompt()`.
3. `cargo test -p mika-agent --test qa_review_executes_repo_guards`,
   `cargo test -p mika-agent --test bundled_skills_load`,
   `cargo test -p mika-agent evidence::guards` (R1).
4. `make verify-bundled-skills`, `cargo fmt`, `cargo clippy`, `cargo test`,
   `bash scripts/verify-pipeline.sh origin/main`.
5. Corps de PR dans `pr-body.md` à la racine du worktree, passé en
   `--body-file pr-body.md`, puis `rm pr-body.md` (mika#2211).

---

## Definition of Done

- `skills/bundled/qa-review-dependabot/system_prompt.md` étape 5 lit la plage dans
  `.vulnerabilities[]`, filtrée par `select(.package.name == "<package>")`, avec
  `first_patched_version`, et exige l'évaluation de l'intersection contre **chaque**
  entrée appariée.
- Le même prompt interdit explicitement de conclure « hors plage » d'après la date
  de publication ou la version courante, et relie une plage absente après
  correction à un `hold[review]` motivé citant le `ghsa_id`.
- La ligne de rapport du bloc `DEP-REVIEW:` (l. 68) cite la ou les plages lues et
  le `first_patched_version` ; le mot « clean » n'y est plus écrivable sans elles.
- Cinq épinglages neufs dans
  `crates/mika-agent/tests/qa_review_executes_repo_guards.rs`, verts, dont un sur
  la quantification multi-entrées (R5).
- `cargo test -p mika-agent --test bundled_skills_load` vert :
  `bundled_skills_approaching_max_prompt_size_warns` et
  `mika3166_le_prompt_qa_review_garde_la_marge_que_3164_a_payee` passent sans
  qu'un plancher ait été ajouté ni abaissé (AC4).
- `le_prompt_de_qa_review_ne_declenche_pas_le_detecteur` vert, sans entrée dans
  `CI_ATTESTATION_PROMPT_ALLOWLIST` (R1).
- `make verify-bundled-skills`, `cargo fmt --check`, `cargo clippy`, `cargo test`,
  et `bash scripts/verify-pipeline.sh origin/main` verts.
- Aucune ligne modifiée sous `crates/mika-agent/src/skills/builtin_handlers.rs` :
  la permission `read:advisories` admet déjà la requête corrigée (mesuré).
- Corps de PR portant `Refs #3197`,
  `Tracked in: senara-solutions/mika#3197` pour le vol 2,
  `Code review: delegated to mika-qa (mika#2694)`, la précondition `make deploy` de
  R2, et la réponse à l'observation `cut_off_max_steps`.
- Aucun `make deploy` exécuté par le vol, et aucune passe de calibration lancée :
  les deux sont des gestes d'opérateur (§ Décisions réservées).

---

## Acceptance criteria

* **AC1.** La requête de l'étape 5 lit la plage dans `.vulnerabilities[]`, filtrée sur le paquet interrogé (`select(.package.name == "<package>")`), avec `first_patched_version`. La ligne de rapport de la l. 68 cite la plage lue.
* **AC2.** Le prompt interdit de conclure « hors plage » d'après la date de publication ou la version courante. Une plage absente après correction de la requête reste un `hold[review]` motivé.
* **AC3.** Une fixture de calibration présente une réponse non vide, avec la forme réelle de l'API (plage dans `.vulnerabilities[]`, hors du saut), et attend un `pass`. Une seconde présente un avis dont la plage recoupe le saut et attend un blocage. Le rouge-avant se fait sur `main`.
* **AC4.** Le budget du prompt qa-review (#3166, #3169) reste tenu après l'ajout.

Observation sans critère : le premier tour de revue de la même PR a été coupé à 30 steps d'outil avant tout verdict (`cause=cut_off_max_steps`). Le plan dit si la requête fautive y a contribué (relances sur des plages nulles) ou si c'est indépendant.

**Couverture par vol :** AC1, AC2, AC4 et l'observation sans critère sont au vol 1
(ce plan). AC3 est au vol 2, nommé par la ligne `Tracked in:` du § Taille estimée,
et son rouge-avant est une décision d'opérateur chiffrée au § Décisions réservées.

---

## Revision history

- **2026-11-30** — première rédaction. Base `11062ec6`. Défaut reconfirmé par
  mesure directe sur `/advisories?ecosystem=rust&affects=tokio` ; fait neuf non
  présent au ticket : un paquet porte plusieurs entrées `.vulnerabilities[]` par
  avis (trois pour `tokio` sur GHSA-rr8g-9fpq-6wmg), ce qui fait de la
  quantification « chaque entrée appariée » une condition de correction d'AC1.
  AC4 chiffré (19 436 octets de marge dans le shard, `qa-review` non touché).
  Surface de permission mesurée : aucun changement Rust. Découpage en deux vols
  sur la nature de la preuve ; AC3 au vol 2 avec son rouge-avant réservé à
  l'opérateur.
