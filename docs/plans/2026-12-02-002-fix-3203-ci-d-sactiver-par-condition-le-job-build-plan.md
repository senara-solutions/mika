# mika#3203 — désactiver par condition le job de push ECR, et dire dans le fichier pourquoi

La stack AWS dev a été détruite le 2026-12-02 avec le fournisseur OIDC du
compte, le rôle de push et les dépôts ECR. Le job `Build & push mika-agent to
ECR` échoue donc à chaque merge de code sur `main`, une étape après un garde qui
passe encore. L'option est déjà tranchée par le ticket : le job reste dans le
fichier, derrière une condition que la variable de dépôt `ECR_PUSH_ENABLED`
autorise. Une ligne de condition, un en-tête qui porte la raison et la
procédure de réactivation.

Un seul vol : **35 lignes estimées** contre une borne de 279 (§ *Taille
estimée*). Le changement tient dans un fichier.

## L'état, mesuré

**Un seul fichier du dépôt touche AWS.** `grep -rn "role-to-assume\|ecr-login\|dkr.ecr"`
sur `.github/workflows/` ne rend que `agent-image-build-push.yml`. Rien d'autre
ne casse, et rien d'autre n'est à conditionner.

**Le garde du rôle passe, et c'est pourquoi l'échec est une étape plus loin.**
`agent-image-build-push.yml:108-115` vérifie que le secret
`ECR_PUSH_ROLE_ARN` est *non vide*. Le secret existe toujours ; il désigne un
rôle absent. Le garde ne peut pas voir ça, et il n'a pas à le voir : il protège
contre un secret manquant, pas contre un rôle disparu. L'échec arrive à l'étape
`Configure AWS credentials (OIDC)` (ligne 117), sur `AssumeRoleWithWebIdentity`.

**La porte de merge n'est pas concernée**, et cela borne l'urgence : le
workflow ne se déclenche que sur `push: branches: [main]` (ligne 58-59), donc
il n'apparaît jamais dans le `statusCheckRollup` d'une PR. Le coût est le bruit
rouge sur `main`, qui masque les vrais échecs.

## Le levier : une ligne, et un en-tête qui la justifie

### 1. La condition (AC1)

`.github/workflows/agent-image-build-push.yml:100-102` — les deux lignes de
commentaire et la ligne `if:` deviennent :

```yaml
    # Deux gardes, et la seconde est l'interrupteur de mika#3203. Jamais sur un
    # fork : le rôle OIDC ne fait confiance qu'au dépôt canonique (même
    # mécanisme que release.yml). Jamais non plus sans ECR_PUSH_ENABLED — voir
    # l'en-tête du fichier pour la raison et la procédure de réactivation.
    if: github.repository_owner == 'senara-solutions' && vars.ECR_PUSH_ENABLED == 'true'
```

C'est la condition écrite mot pour mot par le corps du ticket. Elle n'est pas
reformulée.

### 2. Ce que l'attestation GitHub donne, et ce qu'elle interdit

C'est le **premier** usage de `vars.` dans un workflow de ce dépôt
(`grep -rn "vars\." .github/workflows/` → zéro ligne), donc rien ici ne le
prouve par précédent. Trois faits, pris dans la table de disponibilité des
contextes de la [référence GitHub](https://docs.github.com/en/actions/reference/workflows-and-actions/contexts) :

| fait | conséquence pour ce plan |
|---|---|
| les contextes de `jobs.<job_id>.if` sont `github`, `needs`, **`vars`**, `inputs` | la condition est évaluable telle qu'écrite |
| une variable **non définie** rend la **chaîne vide** | `'' == 'true'` est faux → `skipped`, jamais `failure`. C'est AC1 et AC5 par le même fait |
| `env` n'est **pas** disponible dans `jobs.<job_id>.if` | l'alternative « une variable d'`env:` du workflow » n'existe pas ; `vars` n'est pas un choix de style |
| une variable de niveau **environment** n'est pas résolue dans un `if:` de job — elle n'arrive qu'après que le runner a déclaré l'environnement | la variable de réactivation doit être de **dépôt**. Posée au niveau environnement, le job resterait sauté **sans rien dire** |

Ce dernier point n'est pas une note de bas de page : c'est le seul mode de
panne silencieux de la réactivation, et il est à six mois de distance de son
auteur. Il va dans la procédure de l'en-tête, pas dans ce plan seul.

**La limite de l'attestation, nommée.** Elle est documentaire : le proxy
d'égress du bac à sable refuse la connexion à `docs.github.com`
(`WebFetch` → *proxy refused the connection*), donc la table a été lue via la
recherche et non récupérée page en main. Et rien ne la mesure localement, parce
qu'une condition fausse et une condition *invalide* produisent le même
`skipped` : AC1 et AC4 seraient verts dans les deux cas. Le doute ne porte donc
jamais sur la fermeture du bruit — il porte sur la **réouverture**. C'est
exactement pourquoi la procédure de réactivation gagne une quatrième étape qui
est un *contrôle observable* (§ 3), au lieu de supposer que les trois premières
ont pris.

### 3. L'en-tête (AC2)

Le fichier commence aujourd'hui par « Auto-build + ECR-push of the mika-agent
image on merge to main », au présent. Un lecteur apprend donc d'abord ce que le
job fait, et jamais qu'il ne le fait plus. Le bloc ci-dessous s'insère **en tête
du fichier**, avant la ligne 1 actuelle, pour cette raison :

```yaml
# ── DÉSACTIVÉ depuis le 2026-12-02 (mika#3203) ──────────────────────────────
# Ce job ne s'exécute plus. La stack AWS dev a été détruite le 2026-12-02, avec
# le fournisseur OIDC du compte, le rôle de push et les dépôts ECR. L'étape
# « Configure AWS credentials (OIDC) » ne peut donc plus assumer de rôle :
# AssumeRoleWithWebIdentity est refusé et les 12 tentatives échouent (run
# 46880447620, sur fcb45426). Le secret ECR_PUSH_ROLE_ARN existe toujours mais
# désigne un rôle absent — le garde « Verify ECR push role is configured »
# ci-dessous passe donc, et l'échec arrive une étape plus loin.
#
# Le job reste dans le fichier, derrière la condition du job. `gh workflow
# disable` aurait le même effet immédiat et sans PR, mais l'état vivrait sur
# GitHub, hors du fichier : un lecteur du workflow le croirait actif. Ici, la
# condition dit elle-même pourquoi le job est sauté.
#
# La variable ECR_PUSH_ENABLED n'existe pas, et son absence EST l'état voulu :
# une variable non définie rend la chaîne vide, donc la condition est fausse et
# le job est `skipped` — pas `failure`.
#
# RÉACTIVATION, dans cet ordre :
#   1. recréer le rôle de push ECR via le Terraform de mika-cloud (mika#1619) ;
#   2. mettre à jour le secret de dépôt ECR_PUSH_ROLE_ARN avec le nouvel ARN ;
#   3. poser la variable DE DÉPÔT :
#        gh variable set ECR_PUSH_ENABLED --body true
#      De dépôt, pas d'environnement : une variable de niveau environnement
#      n'est pas résolue dans un `if:` de job — elle n'arrive qu'après que le
#      runner a déclaré l'environnement — et le job resterait sauté sans rien
#      dire ;
#   4. vérifier, sur le premier push suivant qui touche les `paths:` ci-dessous,
#      que ce job est exécuté et non `skipped`. C'est le seul contrôle
#      observable que les trois étapes ci-dessus ont pris : une condition fausse
#      et une condition mal écrite produisent toutes deux un `skipped`.
# ────────────────────────────────────────────────────────────────────────────
```

L'ordre des trois premières étapes est celui qu'AC2 demande. La quatrième ne le
contredit pas : elle le clôt.

## Ce qui ne bouge pas, et pourquoi le lint ne le voit pas (AC3)

Le bloc `tags:` (lignes 144-146) et l'étape `Derive the short sha` (135-136) ne
sont pas touchés. Les deux lecteurs de ce fichier sont insensibles au
changement, et c'est lisible dans leur code :

* `extract_tags` (`scripts/check-image-tags-immutable.sh:99-153`) ne s'amorce
  que sur `/^[ \t]*tags:/`. Une ligne de commentaire commence par `#`, donc
  n'amorce rien — et aucun des deux blocs ajoutés n'ouvre de clé `tags:`.
* `collect_sha_derived_names` (ligne 174-206) **saute explicitement** les lignes
  de commentaire (`if (stripped ~ /^#/) { next }`) : le bloc d'en-tête ne peut
  ni ajouter ni retirer une dérivation. La ligne `if:` ne mentionne ni
  `github.sha` ni `GITHUB_SHA`, donc elle est écartée au filtre de la ligne 188.
* Le harnais `scripts/test-check-image-tags-immutable.sh:76` passe le **vrai**
  fichier au garde et attend `exit 0`. C'est le contrôle positif qui rougirait
  si l'un des deux points ci-dessus était faux. Il est lancé, pas supposé.

Aucun des deux scripts n'est modifié. C'est AC3, et c'est vérifié en exécutant
`make check-image-tags-immutable`, qui lance les deux.

**Le vert-avant n'est pas attesté par ce grooming, et c'est nommé.** La
politique de permission refuse `make` dans la session de grooming
(`no matching policy rule -- denied by default`). Les trois points ci-dessus
sont donc lus dans le code des scripts, non mesurés par une exécution. La
première exécution appartient à l'implémentation, et elle porte deux lectures,
pas une : sur `origin/main` d'abord — pour établir que le vert-avant existe —
puis sur le fichier modifié. Si la première était rouge, le ticket n'est pas la
cause et AC3 ne peut pas se lire sur la seconde.

## Le piège de `verify-pipeline.sh` : cette PR est « docs-only »

C'est le point que l'implémentation découvrirait sinon tardivement, et il
coûterait des tours à diagnostiquer. `SOURCE_BUCKET`
(`scripts/verify-pipeline.sh:198-202`) exclut `^\.github/` **par construction**.
Le seul changement de code de cette PR est sous `.github/workflows/` : le bucket
source est donc **vide**, le bucket docs ne l'est pas (le plan, puis la
solution), et la branche docs-only (ligne 340) **rejette** sauf exemption.

Le ticket #3203 porte `bug, p2-normal, ready, dispatch:loop` — pas de label
`documentation`, donc l'exemption par label d'issue ne s'applique pas, et
l'ajouter serait mentir sur la nature du ticket.

**Le geste retenu : le trailer, sur le commit d'implémentation.** Le scan porte
sur `MERGE_BASE..HEAD` (ligne 253), donc le trailer est lu où qu'il soit sur la
branche ; il va néanmoins sur le commit qui porte le changement, pas sur celui
du plan.

```
Pipeline-Exempt: docs-only — le seul changement de code est sous .github/workflows/, que SOURCE_BUCKET exclut par construction (mika#3203)
```

La forme avec raison est la forme préférée ; la forme nue déclenche un `warn`
(lignes 260-266).

**L'option écartée, chiffrée.** Le label `pipeline-exempt` sur la PR produit le
même effet côté CI depuis
`docs/solutions/ci-cd/ci-verify-pipeline-label-exemption-2026-05-11.md`, pour
un geste de moins dans le commit. Il est écarté pour la raison même que le
ticket donne contre `gh workflow disable` : l'état vivrait sur GitHub, hors du
dépôt, et un relecteur du commit ne verrait pas pourquoi le gate a passé. Il
reste le repli si le trailer ne suffisait pas côté qa-review.

## AC4 : la preuve est post-merge, et l'implémentation ne peut pas la porter

La PR modifie le workflow, qui figure dans ses propres `paths:` (ligne 74), donc
le run du **commit de merge** est la preuve. Deux conséquences à écrire dans le
corps de PR plutôt qu'à découvrir :

1. Le fichier est sous `.github/workflows/` : **le merge relève de
   l'opérateur**. L'implémentation s'arrête à la PR ouverte.
2. AC4 se clôt donc **après** le merge, par l'opérateur, en lisant le run du
   commit de merge : `Build & push mika-agent to ECR` doit y être `skipped`. Le
   rouge-avant à citer est le run **46880447620** (sur `fcb45426`).

Le corps de PR porte ces deux lignes explicitement, pour qu'un AC non clos au
moment de la review ne se lise pas comme un AC manqué.

## La solution documentée

`docs/solutions/ci-cd/2026-12-02-desactiver-par-condition-un-job-dont-l-infra-a-disparu-mika-3203.md`,
frontmatter conforme au répertoire (`module: ci-cd`, `problem_type: ci-failure`,
`category: ci-cd`, tags incluant `mika-3203`).

Elle existe pour une raison précise, pas par habitude : **le jour de la
réactivation, le bloc d'en-tête sera retiré.** Le fait daté — stack AWS dev
détruite le 2026-12-02, et ce qu'on a choisi d'en faire — ne survivrait alors
nulle part. Elle porte le réflexe en une phrase : un job dont l'infra a disparu
se désactive **par une condition dans le fichier**, qui dit pourquoi, et non par
un état posé sur GitHub ; et sa procédure de réactivation porte son propre
contrôle observable, parce qu'une condition fausse et une condition invalide
sont indiscernables de l'extérieur.

**Les deux solutions ci-cd existantes ne sont pas touchées**
(`2026-09-04-tag-mouvant-...-2143`, `2026-09-07-tag-produit-vs-tag-consomme-2174`).
Elles décrivent au passé un défaut et son remède ; aucune n'affirme que le job
tourne aujourd'hui. Les annoter daterait deux documents historiques pour un fait
qui vit à sa source, dans l'en-tête du workflow. La chaîne d'images est par
ailleurs explicitement hors périmètre.

## Ordre de commit

Un seul commit de code, le plan étant déjà sur la branche.

1. `.github/workflows/agent-image-build-push.yml` — le bloc d'en-tête, puis les
   quatre lignes de commentaire et la ligne `if:` du job.
2. `docs/solutions/ci-cd/2026-12-02-...-mika-3203.md`.
3. Commit portant le trailer `Pipeline-Exempt: docs-only — …` ci-dessus.

Plancher : le job porte la condition **et** l'en-tête dit pourquoi. L'un sans
l'autre est la moitié du ticket — une condition nue laisserait le prochain
lecteur chercher la variable dans les réglages du dépôt.

## Vérification

| quoi | comment | ce que ça prouve |
|---|---|---|
| le garde d'immutabilité et son harnais | `make check-image-tags-immutable`, **deux fois** : sur `origin/main`, puis sur le fichier modifié | AC3 — les deux scripts passent, non modifiés, sur le fichier réel ; et le vert-avant est établi, non supposé (§ *Ce qui ne bouge pas*) |
| le YAML est valide et le `if:` est bien au niveau job | relecture du diff + `git diff --stat` borné à un fichier de workflow | le job n'a pas changé de forme, seule sa condition |
| les artefacts de pipeline | `bash scripts/verify-pipeline.sh origin/main` | le gate docs-only passe **par le trailer**, et non par hasard |
| la suite et les lints | `cargo test`, `cargo clippy`, `make lint` | aucune régression ; aucun code Rust n'est touché |
| AC1 / AC4 | **post-merge, par l'opérateur** : run du commit de merge, job `skipped` | voir § *AC4* — non clôturable pendant le vol |

**Gate mika#2306 (Fire-Disposition) : N/A.** Ce plan ne livre aucun détecteur.
Les deux seuls livrables sont une condition de job et de la prose ; les scripts
`check-image-tags-immutable.sh` et son harnais sont *exécutés* comme
vérification, et ne sont ni créés ni modifiés. Aucune section
`## Fire-Disposition` n'est donc écrite.

En livrer un aurait été envisageable — une assertion qui lit la condition dans
le fichier — et c'est écarté sciemment : ce détecteur lirait la ligne que la
même PR vient d'écrire, dans le même fichier, et son chemin rouge est
exactement ce qu'AC4 mesure sur un run réel. Il n'ajouterait pas de mesure, il
ajouterait une tautologie à maintenir, puis à retirer le jour de la
réactivation.

## Definition of Done

- [ ] Le job `build-push` porte `github.repository_owner == 'senara-solutions' && vars.ECR_PUSH_ENABLED == 'true'`.
- [ ] L'en-tête du fichier porte la raison datée (stack AWS détruite le 2026-12-02, fournisseur OIDC absent) et la procédure de réactivation en quatre étapes, dont le niveau **dépôt** de la variable.
- [ ] Le commentaire attaché au `if:` renvoie à l'en-tête.
- [ ] `make check-image-tags-immutable` passe ; aucun des deux scripts n'est modifié ; le bloc `tags:` est inchangé.
- [ ] La solution `docs/solutions/ci-cd/2026-12-02-...-mika-3203.md` est écrite avec son frontmatter.
- [ ] Le commit d'implémentation porte le trailer `Pipeline-Exempt: docs-only — <raison>`, et `scripts/verify-pipeline.sh origin/main` passe.
- [ ] La variable `ECR_PUSH_ENABLED` n'est pas créée.
- [ ] Le corps de PR dit que le merge relève de l'opérateur et qu'AC4 se clôt sur le run du commit de merge, en citant le rouge-avant 46880447620.

## Acceptance criteria

* **AC1.** Le job `build-push` porte la condition `vars.ECR_PUSH_ENABLED == 'true'`, en plus de la garde d'organisation existante. Sans la variable, un push sur `main` qui touche les chemins du workflow produit un job `skipped`, et non `failure`.
* **AC2.** L'en-tête du workflow dit pourquoi le job est désactivé (stack AWS détruite le 2026-12-02, fournisseur OIDC absent). Il donne la procédure de réactivation, dans l'ordre : recréer le rôle de push via le Terraform de mika-cloud, mettre à jour le secret `ECR_PUSH_ROLE_ARN`, puis poser la variable `ECR_PUSH_ENABLED=true`.
* **AC3.** `scripts/check-image-tags-immutable.sh` et `scripts/test-check-image-tags-immutable.sh` passent sans modification. La partie `tags:` du job reste intacte.
* **AC4.** La preuve est le run du commit de merge : la PR modifie le workflow lui-même, qui figure dans ses `paths`. Ce run doit montrer `Build & push mika-agent to ECR` en `skipped`. Le rouge-avant est le run 46880447620.
* **AC5.** La variable `ECR_PUSH_ENABLED` n'est pas créée par la PR. Son absence est l'état voulu.

Hors périmètre : le retrait du secret `ECR_PUSH_ROLE_ARN`, la reconstruction de
la stack et le reste de la chaîne d'images.

## Taille estimée

| livrable | lignes de code (hors `docs/`) |
|---|---|
| `.github/workflows/agent-image-build-push.yml` — bloc d'en-tête de désactivation + réactivation | 31 |
| `.github/workflows/agent-image-build-push.yml` — commentaire du `if:` (4 lignes pour 2) + la ligne `if:` | 4 |
| `docs/solutions/ci-cd/2026-12-02-...-mika-3203.md` | 0 (sous `docs/`) |

Total estimé : 35 lignes
Plafond de tours : 150 (défaut)
Borne par vol : 279 lignes estimées — (150 − 27 − 30) × 9 / 3

Un seul vol, et il tient très largement : 35 lignes contre 279, dans **un**
fichier de code, sans compilation ni test Rust à faire tourner pour le valider.
Le découpage en vols est sans objet — il n'existe pas de sous-ensemble
mergeable seul, puisque la condition sans son en-tête est la moitié du ticket
(§ *Ordre de commit*).

## Décisions réservées à l'opérateur (mika#3122)

**Aucune.** Le ticket a déjà tranché l'option retenue, et il donne la condition
mot pour mot. Trois points pourraient en avoir l'air et n'en sont pas :

* **Le merge.** `.github/workflows/` relève de l'opérateur : c'est une
  contrainte de process, pas un arbitrage à chiffrer. L'implémentation va
  jusqu'à la PR ouverte et s'arrête là.
* **La variable.** AC5 dit explicitement que son absence est l'état voulu. Rien
  à décider, et surtout rien à poser.
* **L'exemption `verify-pipeline`.** Le choix trailer-vs-label est un arbitrage
  technique ordinaire, tranché ici avec son coût écrit (§ *Le piège*), pas une
  réserve d'opérateur : aucun refus de permission n'est en jeu et aucune coupe
  de périmètre n'est pratiquée.
