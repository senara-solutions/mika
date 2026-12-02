---
module: ci-cd
tags: [github-actions, ecr, aws, oidc, vars, workflow-disable, main-rouge, reactivation, mika-3203, mika-1619]
problem_type: ci-failure
category: ci-cd
---

# Désactiver par condition un job dont l'infra a disparu — et où vit la raison

## Problème (mika#3203)

La stack AWS dev a été détruite le 2026-12-02, avec le fournisseur OIDC du
compte, le rôle de push et les dépôts ECR. Le job `Build & push mika-agent to
ECR` (`.github/workflows/agent-image-build-push.yml`) échouait donc à **chaque**
push sur `main` touchant ses `paths:` — c'est-à-dire à chaque merge de code.

Le fait mesuré : run 46880447620, sur `fcb45426`, `failure` à l'étape
`Configure AWS credentials (OIDC)`, « Could not assume role with OIDC », 12
tentatives. Les cinq runs précédents du même workflow, du 2026-11-30 au
2026-12-01, étaient en `success` — le rouge-avant est donc daté, pas supposé.

Deux choses que ce rouge ne touchait pas, et qui bornent l'urgence :

* **La porte de merge.** Le workflow ne se déclenche que sur `push: branches:
  [main]`, donc il n'apparaît jamais dans le `statusCheckRollup` d'une PR, que
  lit `pr_merge_with_gate`. Il ne figure pas non plus parmi les checks requis de
  la ruleset `main protection`. Aucune PR n'était bloquée.
* **Le moteur.** Un `check_suite` rouge sur la branche par défaut est écarté par
  le préfiltre `red_check_suite_default_branch` (mika#2675), sans tour LLM.

Le coût réel était donc du **bruit** : un `main` rouge sur chaque merge, qui
masque les vrais échecs de `main`, et une minute de runner perdue.

### Le garde qui passe, et pourquoi l'échec est une étape plus loin

Le fichier porte déjà une étape `Verify ECR push role is configured`, qui
vérifie que le secret `ECR_PUSH_ROLE_ARN` est **non vide**. Le secret existe
toujours ; il désigne un rôle absent. Le garde ne peut pas voir ça et n'a pas à
le voir : il protège contre un secret *manquant*, pas contre un rôle *disparu*.
C'est la raison pour laquelle l'erreur n'est pas le message lisible du garde
mais l'`AssumeRoleWithWebIdentity` cryptique de l'étape suivante.

## Solution

Le job **reste dans le fichier**, derrière une condition que porte une variable
de dépôt :

```yaml
if: github.repository_owner == 'senara-solutions' && vars.ECR_PUSH_ENABLED == 'true'
```

La variable n'est **pas créée**, et son absence est l'état voulu : une variable
non définie rend la chaîne vide, `'' == 'true'` est faux, donc le job est
`skipped` — pas `failure`. Un seul fait ferme le bruit et laisse l'interrupteur
en place.

Un bloc d'en-tête, en **tête du fichier**, porte la raison datée et la procédure
de réactivation. Sa place n'est pas cosmétique : le fichier commençait par
« Auto-build + ECR-push … on merge to main », au présent. Un lecteur apprenait
d'abord ce que le job *fait*, et jamais qu'il ne le fait plus.

### Pourquoi pas `gh workflow disable`

Même effet immédiat, sans PR. Mais l'état vivrait **sur GitHub, hors du
fichier** : un lecteur du workflow le croirait actif, et rien dans le dépôt ne
dirait pourquoi il ne tourne pas. La condition dans le fichier, elle, dit
elle-même pourquoi le job est sauté. C'est le même arbitrage qui écarte le label
`pipeline-exempt` au profit du trailer `Pipeline-Exempt:` dans le commit : la
raison voyage avec le code qu'elle explique.

### Pourquoi pas le retrait du workflow

1. **La stack peut revenir.** Le Terraform AWS de mika-cloud est conservé, ainsi
   que le bucket d'état et la zone DNS. La chaîne d'immutabilité des tags
   (mika#2143, mika#2174) et le garde du rôle sont du travail fini.
2. **Le retrait casse un check requis.** `Image Tag Immutability Lint` exécute
   `scripts/check-image-tags-immutable.sh`, qui lit `agent-image-build-push.yml`
   par défaut et sort en **2** si le fichier manque ; son harnais
   `scripts/test-check-image-tags-immutable.sh` passe en outre le *vrai* fichier
   et attend `exit 0`. Retirer le workflow obligerait à retoucher le lint, son
   test, et les solutions qui les décrivent.
3. **La réactivation tient en un geste** — une variable posée, le code immobile.

### Les deux gardes de ce dépôt ne voient pas le changement, et c'est lisible

`extract_tags` ne s'amorce que sur `/^[ \t]*tags:/` — une ligne de commentaire
commence par `#` et n'amorce rien. `collect_sha_derived_names` **saute
explicitement** les lignes de commentaire, donc un bloc d'en-tête ne peut ni
ajouter ni retirer une dérivation ; et la ligne `if:` ne mentionne ni
`github.sha` ni `GITHUB_SHA`. Les 31 assertions du harnais, le vrai fichier
inclus, passent avant comme après.

## Le réflexe

**Un job dont l'infra a disparu se désactive par une condition dans le fichier,
qui dit pourquoi — jamais par un état posé sur GitHub.** Et sa procédure de
réactivation porte son propre contrôle observable.

Trois points à ne pas réapprendre :

* **`vars` est le seul contexte disponible, pas un choix de style.** Dans
  `jobs.<job_id>.if`, les contextes sont `github`, `needs`, `vars` et `inputs`.
  `env` n'y est **pas** disponible : l'alternative « une variable d'`env:` du
  workflow » n'existe pas.
* **La variable de réactivation doit être de niveau DÉPÔT.** Une variable de
  niveau *environment* n'est pas résolue dans un `if:` de job — elle n'arrive
  qu'après que le runner a déclaré l'environnement. Posée là, le job resterait
  sauté **sans rien dire**. C'est le seul mode de panne silencieux de la
  réactivation, et il est à six mois de distance de son auteur : il va dans la
  procédure, pas dans la mémoire de celui qui l'a écrite.
* **Un `skipped` ne distingue pas une condition fausse d'une condition
  invalide.** Les deux produisent le même résultat vu de l'extérieur. Le doute
  ne porte donc jamais sur la fermeture du bruit — il porte sur la
  **réouverture**. D'où la quatrième étape de la procédure : vérifier, sur le
  premier push suivant qui touche les `paths:`, que le job est *exécuté* et non
  `skipped`. C'est le seul contrôle qui atteste que les trois premières ont
  pris.

Cette dernière asymétrie est aussi pourquoi aucun détecteur n'a été livré avec
le correctif. Une assertion qui lirait la condition dans le fichier lirait la
ligne que la même PR vient d'y écrire, et son chemin rouge est exactement ce que
mesure le run du commit de merge. Elle n'ajouterait pas de mesure : elle
ajouterait une tautologie à maintenir, puis à retirer le jour de la
réactivation.

## Le piège de `verify-pipeline.sh` sur un changement `.github/`-only

`SOURCE_BUCKET` (`scripts/verify-pipeline.sh`) exclut `^\.github/` **par
construction**. Un correctif dont le seul changement de code est sous
`.github/workflows/` a donc un bucket source **vide** et un bucket docs non
vide : la branche docs-only **rejette**, sauf exemption. Le ticket ne portant
pas le label `documentation` (et le lui ajouter mentirait sur sa nature), le
geste est le trailer sur le commit d'implémentation, avec sa raison :

```
Pipeline-Exempt: docs-only — le seul changement de code est sous .github/workflows/, que SOURCE_BUCKET exclut par construction (mika#3203)
```

La forme nue, sans raison, ne déclenche qu'un `warn` — la forme avec raison est
la forme préférée.

## Ce que cette solution garde en vie

Le jour de la réactivation, le bloc d'en-tête sera retiré du workflow. Le fait
daté — stack AWS dev détruite le 2026-12-02, et ce qu'on a choisi d'en faire —
ne survivrait alors nulle part. C'est ici qu'il vit.

## Hors périmètre

Le retrait du secret `ECR_PUSH_ROLE_ARN`, la reconstruction de la stack, et le
reste de la chaîne d'images (mika#2143, mika#2174 — dont les solutions décrivent
au passé un défaut et son remède, et qu'il n'y avait donc pas lieu d'annoter).
