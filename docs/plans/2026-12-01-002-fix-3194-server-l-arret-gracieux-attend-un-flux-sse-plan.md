# mika#3194 — un flux SSE sans attache à l'arrêt retient le processus entier (vol 1/2)

**Ticket :** senara-solutions/mika#3194
**Type :** fix
**Labels :** `bug`, `p2-normal`, `ready`, `dispatch:loop`, `loop-substrate`
**Vol :** 1 sur 2 — ce vol ferme **AC1 et AC2**. AC3 (l'échéance d'arrêt) et AC4
(la dernière ligne du processus) sont le vol 2, nommé par la ligne `Tracked in:`
du § *Taille estimée*.

---

## L'état, mesuré et non supposé

Les six sites `Sse::new(` de `crates/mika-agent/src/server/` existent, et **aucun
des six** ne consulte un signal d'arrêt. Le recensement, un par un, parce qu'AC2
l'exige nominativement et parce que les six ne se comportent pas pareil :

| site | source du flux | émetteur | termine à l'arrêt ? |
|---|---|---|---|
| `tasks_stream.rs:288` `handle_tasks_events_stream` | `BroadcastStream` | `state.task_events_channel` — **dans `AppState`** | **jamais** |
| `permissions_stream.rs:627` `handle_permissions_stream` | `BroadcastStream` | `state.permissions_channel.outgoing` — **dans `AppState`** | **jamais** |
| `a2a.rs:1836` `message/stream` | `BroadcastStream` | `tx` déplacé dans la tâche du tour | à la fin du tour (≤ 5 min) |
| `a2a.rs:2360` `tasks/resubscribe` | `BroadcastStream` | entrée de `state.a2a_broadcasters`, retirée par `BroadcasterGuard` | à la fin du tour (≤ 5 min) |
| `a2a.rs:2335` `tasks/resubscribe`, branche sans diffuseur | `tokio_stream::once` | — | immédiatement |
| `investigate.rs:1181` | `ReceiverStream` (`mpsc`) | `tx` déplacé dans la tâche d'investigation | à la fin de l'investigation |
| `team_runs.rs:154` `POST /teams/{name}/runs` | `ReceiverStream` (`mpsc`) | `tx` + `tx_final` déplacés dans la tâche du run | à la fin du run d'équipe |

**Les deux premiers sont la cause du fait du 29/11.** Leur émetteur vit dans
`AppState`, que `axum::serve` ne libère pas — l'`Arc` est cloné dans le `Router`
qui vit aussi longtemps que `serve`. Un `BroadcastStream` ne rend `None` que
lorsque **tous** les émetteurs disparaissent ; ici il n'en disparaît aucun. Le
`KeepAlive` écrit périodiquement, donc le client ne raccroche pas non plus. Le
corps de la réponse ne finit jamais, la connexion ne ferme jamais, et
`close_tx.closed().await` (axum 0.8.9, `serve/mod.rs:303`) ne rend jamais la main.
Les cinq TUI de la boucle tiennent `tasks/stream` en permanence : c'est
exactement le seul des six arrêts qui n'a pas écrit `server shut down cleanly`.

**Les quatre derniers sont bornés, et « borné » n'est pas « court ».** Un tour
d'agent est plafonné à 5 min, un run d'équipe ne l'est pas du tout. Un arrêt
pendant un tour A2A attend donc jusqu'à 5 min — dix fois le délai de 5 s du
superviseur, donc le même orphelin, pour une cause différente. Ils ont besoin du
même signal ; la table ci-dessus est le « un par un » qu'AC2 demande, et sa
conclusion est *aucun des six n'est exempt*, pas *quatre sont exempts*.

**Ce que le signal d'arrêt existant atteint déjà, et ce qu'il n'atteint pas.** La
fermeture gracieuse (`server/mod.rs:2292-2316`) annule trois `CancellationToken`
frères — `kg_shutdown_token` (ticks KG + chien de garde), `webhook_queue_shutdown`
(drains webhook), `manager_shutdown_token` (cadence manager) — puis `abort()` les
poignées. Aucun des trois n'est visible depuis un handler HTTP : les deux premiers
sont des locales de `run_server`, et `AppState.webhook_queue_shutdown` n'est lu que
pour engendrer des jetons d'enfant de worker. **Aucun handler ne peut aujourd'hui
savoir que l'arrêt est en cours** — c'est le trou, et il est structurel, pas un
oubli à six endroits.

---

## Le levier : un jeton d'enfant dans `AppState`, et un seul combinateur

AC1 dit « par le même signal d'annulation que les ticks KG ». La manière de le
satisfaire **structurellement** plutôt que par convention : `AppState` reçoit un
champ

```rust
/// Annulé au début de la fermeture gracieuse — jeton d'ENFANT de
/// `kg_shutdown_token`, donc littéralement « le même signal que les ticks KG »
/// (mika#3194 AC1), et non un quatrième frère qu'un futur éditeur pourrait
/// oublier d'annuler. Le seul site d'annulation reste `kg_shutdown_token.cancel()`.
pub sse_shutdown: tokio_util::sync::CancellationToken,
```

alimenté en `kg_shutdown_token.child_token()` à la construction de l'`AppState`
(`server/mod.rs:1987`). L'ordre le permet : `kg_shutdown_token` naît l. 1305, soit
682 lignes avant. La propagation parent → enfant fait que `kg_shutdown_token.cancel()`,
**déjà la première instruction de la fermeture gracieuse**, annule le jeton des flux
sans qu'une ligne de plus soit écrite dans la closure. Un frère supplémentaire
aurait demandé un quatrième `cancel()` — et un quatrième endroit où l'oublier.

Les six sites deviennent, **à l'identique** :

```rust
Sse::new(until_shutdown(stream, &state.sse_shutdown)).keep_alive(KeepAlive::default())
```

avec, dans un module neuf `crates/mika-agent/src/server/sse_shutdown.rs` :

```rust
pub(crate) fn until_shutdown<S: Stream>(
    stream: S,
    token: &CancellationToken,
) -> impl Stream<Item = S::Item> {
    tokio_stream::StreamExt::take_until(stream, token.clone().cancelled_owned())
}
```

Trois propriétés de ce choix, chacune vérifiée plutôt que supposée :

- **`take_until` est disponible sans dépendance neuve.** `tokio-stream` 0.1.19 est
  déjà au `Cargo.lock`, et `tokio_stream::StreamExt` est **déjà importé** dans
  `tasks_stream.rs:61` et `permissions_stream.rs:36`. `TakeUntil::poll_next` sonde
  le future **avant** le flux et y enregistre le réveil, donc un `BroadcastStream`
  inactif est bien réveillé par l'annulation — sans quoi le combinateur ne
  servirait à rien précisément sur le cas mesuré (moteur vide, zéro trame).
- **`impl Stream<Item = S::Item>` préserve l'exigence de `Sse::new`**
  (`S: Stream<Item = Result<Event, E>>`) sans nommer le type de l'erreur, qui
  diffère d'un site à l'autre (`Infallible` partout, mais écrit de trois manières).
- **Le site `once` d'`a2a.rs:2335` passe par le combinateur lui aussi**, bien qu'il
  termine déjà seul. Ce n'est pas du zèle : c'est ce qui permet de livrer la garde
  du § suivant avec une **allowlist vide**, et une exception nommée coûterait plus
  de lignes que le `until_shutdown(` qu'elle dispenserait d'écrire.

**Ce que le levier ne garantit pas, et il faut le dire ici parce que c'est la
raison d'être du vol 2.** Terminer le flux termine le *corps* de la réponse ; le
reste est à hyper, qui doit encore écrire la terminaison du corps *chunked* sur le
socket. Un pair qui a cessé de lire et dont la fenêtre TCP est pleine peut faire
pendre cette dernière écriture. Le cas mesuré n'est pas celui-là — une TUI lit en
continu, c'est ce qui la rend sujette au `KeepAlive` — mais aucune propriété de ce
vol ne l'exclut. **L'échéance d'AC3 est la défense de second rang, et elle est au
vol 2.** Ce vol corrige la cause mesurée ; il ne prétend pas rendre l'arrêt
inconditionnel.

---

## La garde d'AC2, et pourquoi elle remplace six tests

AC2 demande que *chaque autre flux* soit relié. Six tests de bout en bout — un par
route, chacun avec son écouteur, son client et son authentification — coûteraient
≈ 400 lignes et ne diraient rien du **septième** flux, celui qu'un ticket futur
ajoutera. Un scan de source le dit pour tous, présents et futurs, en ≈ 40 lignes :

`sse_shutdown.rs § mika3194_tout_flux_sse_passe_par_le_combinateur` parcourt
`source_scan::production_files()`, retient les chemins sous `src/server/`, passe
chaque contenu par `strip_comment_lines` (la prose *sur* `Sse::new` n'est pas un
site — le motif du Signal S de mika#2050, et ce fichier-ci en portera trois
paragraphes), et refuse toute occurrence de `Sse::new(` qui n'est pas
immédiatement suivie de `until_shutdown(`.

Le prédicat porte sur la **forme écrite au site**, non sur le type du flux : c'est
ce qui le rend décidable par un scan, et c'est aussi ce qui le rend lisible au
`grep`. Son contrôle négatif, `mika3194_le_scan_rougit_sur_un_site_nu`, lui sert
une entrée fabriquée portant un `Sse::new(stream)` nu et exige qu'il la voie — sans
quoi un scan vert sur un dépôt propre ne prouve rien (il pourrait être aveugle).

---

## Le test d'AC1, et ce qu'il mesure vraiment

AC1 : « Un test ouvre le flux, déclenche l'arrêt, et vérifie que `serve` rend la
main. » Un test en processus ne suffit pas : déposer le corps de la réponse dépose
le récepteur SSE directement, ce qui court-circuite exactement le mécanisme en
cause (`server/mod.rs:3632-3641` écrit déjà ce refus pour un test voisin). Il faut
un vrai écouteur et un vrai client.

`server/mod.rs § tests`, `mika3194_un_flux_sse_ouvert_ne_retient_pas_larret` :

1. `TcpListener::bind("127.0.0.1:0")` — **écouteur servi**, donc hors du périmètre
   de la garde mika#2569, qui ne vise que les écouteurs liés puis déposés pour
   fabriquer un port mort (`canonical_tokens.rs:4237` le dit en autant de mots).
2. `axum::serve(listener, test_app(state)).with_graceful_shutdown(async move { rx.await; token.cancel(); })`,
   lancé en `tokio::spawn` — le `cancel()` dans la closure reproduit la propagation
   parent → enfant de la production sans embarquer les ticks KG dans un test de
   serveur.
3. `reqwest::Client::get(".../api/v1/dashboard/tasks/stream")` avec le porteur
   `test-token-secret`, puis la `Response` est **gardée vivante** : `send()` rend la
   main aux en-têtes, le corps reste ouvert, la connexion aussi. C'est la TUI.
4. Signal, puis `tokio::time::timeout(Duration::from_secs(3), serve_handle)`.

Vert : la poignée rend en quelques millisecondes. Rouge-avant sur `main` : le
`timeout` expire — le mode d'échec *est* la mesure du défaut, et la ligne
d'assertion le dit (`"serve n'a pas rendu la main : un flux SSE le retient"`).

Deux remarques d'honnêteté, à écrire dans le doc-commentaire du test :

- `reqwest` est au `[dependencies]` de `mika-agent` (l. 42), donc aucune
  dev-dépendance neuve. Pas de `tokio::time::pause()` : le test parle à un vrai
  socket, l'horloge virtuelle y mentirait.
- Le test couvre `tasks/stream`, **le flux mesuré le 29/11**. Les cinq autres sont
  tenus par la garde structurelle, pas par un test de transport. Dire lequel des
  deux instruments tient quoi est ce qui empêche de lire la garde comme une mesure
  réseau.

---

## Fire-Disposition

Ce vol livre trois détecteurs — la garde structurelle
`mika3194_tout_flux_sse_passe_par_le_combinateur`, son contrôle négatif
`mika3194_le_scan_rougit_sur_un_site_nu`, et le test de transport
`mika3194_un_flux_sse_ouvert_ne_retient_pas_larret`.

**Option (a) retenue — exception nommée en allowlist, livrée VIDE, et son vide
asserté.**

```rust
/// Sites `Sse::new(` dispensés du combinateur. **Livrée vide** : les six sites
/// de `src/server/` passent par `until_shutdown` dans le même commit que cette
/// garde, y compris le `tokio_stream::once` d'`a2a.rs` qui terminait déjà seul.
/// Une entrée ici nomme le fichier, la ligne, la raison, et son ticket de suivi.
const SITES_SSE_EXEMPTES: &[&str] = &[];
```

tenue par `mika3194_lallowlist_des_sites_sse_est_vide`, qui échoue dès qu'une
entrée y apparaît. L'assertion est **auto-nettoyante** dans le seul sens qui
compte ici : il n'existe aucune violation préexistante à excuser, donc toute
entrée future est une régression délibérée qui doit porter son ticket, et la garde
le dit au lieu de l'absorber. C'est la forme que le dépôt impose depuis mika#2309
— le prédicat sur la **forme du site**, jamais une liste de valeurs tolérées.

Les trois détecteurs atterrissent **armés**. Aucun `#[ignore]`, aucune halte : les
trois sont verts sur la tête du vol par construction, et deux des trois sont rouges
sur `main` (le test de transport par expiration, la garde par les six sites nus) —
ce qui est la preuve qu'ils voient.

**Câblage CI (mika#2578 / mika#2752).** Les trois sont des `#[test]` /
`#[tokio::test]` du paquet `mika-agent`, donc atteints par le `cargo test` du job
`Check` de `ci.yml`. Aucun script sous `scripts/` n'est livré, donc
`scripts/suite-wiring.tsv` n'a pas d'entrée à recevoir et le lint
`suite-wiring-lint` reste N/A pour ce vol.

---

## Taille estimée

| livrable | lignes de code (hors `docs/`) |
|---|---|
| `crates/mika-agent/src/server/sse_shutdown.rs` — module neuf : `until_shutdown` (~12 l + doc), la garde structurelle (~40 l), le contrôle négatif (~30 l), l'allowlist vide et son assertion (~15 l), doc-commentaires de module (~25 l) | 125 |
| `crates/mika-agent/src/server/state.rs` — champ `sse_shutdown` + son doc-commentaire | 12 |
| `crates/mika-agent/src/server/mod.rs` — `mod sse_shutdown;`, jeton d'enfant aux deux sites de construction d'`AppState` (l. 1987 prod, l. 2559 test), commentaire sur la propagation dans la closure de fermeture | 18 |
| les six sites `Sse::new(` — `tasks_stream.rs`, `permissions_stream.rs`, `a2a.rs` ×3, `investigate.rs`, `team_runs.rs` : un `until_shutdown(` + un `use` par fichier | 24 |
| test AC1 (`server/mod.rs § tests`) — écouteur réel, `axum::serve` sous `spawn`, client `reqwest` gardé vivant, `timeout`, doc-commentaire disant ce qui est mesuré et ce qui ne l'est pas | 95 |

Total estimé : 274 lignes
Plafond de tours : 200 (loop-substrate)
Borne par vol : 429 lignes estimées — (200 − 27 − 30) × 9 / 3

**Pourquoi deux vols, et pourquoi celui-ci tient.** Les quatre critères mis dans un
seul vol pèsent ≈ 580 lignes : ce vol à 274, plus le vol 2 à ≈ 305 (le compteur de
connexions en vol — un intergiciel *plus* une enveloppe de corps HTTP, car un
compteur posé au retour du handler ne compte pas la durée d'un corps SSE, qui est
précisément la durée qui nous intéresse ; la course entre `serve` et l'échéance ; la
ligne nommant le compte ; l'épinglage de la dernière ligne d'AC4). 580 passe le
seuil par PR de 1 000 mais **dépasse la borne par vol de 429**, donc le découpage est
en vols et non en phases.

**Le vol 1 est mergeable seul et corrige le fait mesuré** : les cinq TUI qui
tenaient `tasks/stream` ne retiennent plus l'arrêt, et `server shut down cleanly`
revient. Le vol 2 ajoute la défense de second rang pour les causes que ce vol
n'exclut pas (§ *Ce que le levier ne garantit pas*) et la lisibilité de la dernière
ligne. L'ordre inverse serait absurde : une échéance sans attache des flux
transformerait chaque arrêt avec TUI ouvertes en sortie sur échéance, c'est-à-dire
en ligne d'alerte sur le chemin nominal.

Tracked in: senara-solutions/mika#3194 — le ticket reste ouvert jusqu'au vol 2, qui
porte AC3 (l'échéance d'arrêt, le compteur de connexions encore ouvertes, la ligne
qui le nomme) et AC4 (la dernière ligne du processus sur les deux branches). Le vol
1 écrit donc `Refs #3194`, jamais `Closes`.

---

## Décisions réservées à l'opérateur (nommées, non tranchées)

**La durée de l'échéance d'AC3 n'est pas réservée** — le ticket dit « Le plan
choisit la durée et la justifie » — mais elle appartient au vol 2, donc ce plan ne
la fixe pas. Le cadrage qu'il lui transmet, pour que le vol 2 n'ait pas à le
redécouvrir : la contrainte dure est le `SIGTERM/5` par défaut de
`supervise-daemon`, et l'échéance doit être **strictement inférieure** avec une
marge que le superviseur puisse constater — sortir à 4,9 s ne vaut rien si le
superviseur a déjà décidé. Après ce vol, le chemin nominal est à quelques
millisecondes, donc l'échéance n'est jamais atteinte en service sain : son coût est
nul et sa valeur est de borner l'inconnu.

**`retry` côté OpenRC : hors périmètre déclaré, et c'est la moitié de la défense
que ce dépôt ne peut pas livrer.** Le ticket le dit (« Hors périmètre : la
configuration `retry` du service OpenRC, qui relève de l'opérateur de l'hôte »), et
ce plan ne l'amende pas. Ce qu'il faut que l'opérateur sache, parce qu'aucune ligne
de code ne le dira : avec `retry` laissé au défaut, un enfant qui dépasse le délai
n'est **jamais** `SIGKILL`é — le superviseur sort et l'enfant reste orphelin de
parent 1. Les deux vols réduisent la probabilité d'atteindre ce délai ; ils ne
peuvent pas changer ce qui arrive quand il est atteint. Un `retry` déclarant un
`SIGKILL` après le `SIGTERM` est ce qui rend l'orphelin impossible plutôt
qu'improbable. **Aucune option n'est pratiquée ici** : il n'existe dans ce dépôt
aucun fichier de service OpenRC à modifier, et en fabriquer un serait inventer un
périmètre que le ticket exclut.

---

## Risques

**R1 — un septième flux SSE ajouté hors de `src/server/`.** La garde retient les
chemins sous `src/server/` ; un `Sse::new(` ailleurs dans le crate lui échappe.
Mesure : le filtre de chemin est écrit comme une **constante nommée** avec son
raisonnement (tous les flux SSE du serveur vivent sous ce répertoire aujourd'hui),
de sorte que l'élargir soit une ligne à changer et non une structure à refaire. Le
risque résiduel est accepté : un scan sur tout le crate verrait les `Sse` d'un
futur client, où la notion d'arrêt serveur n'a pas de sens.

**R2 — `take_until` sur un flux déjà terminé.** Les deux branches de
`tasks/resubscribe` passent maintenant par le combinateur, dont l'une rend un seul
élément. `TakeUntil` relaie `None` du flux sous-jacent sans condition : aucun
changement de comportement. Vérifié par lecture du contrat de `tokio-stream`, pas
par supposition — et le test d'AC1 ne couvre pas cette branche, ce qui est dit ici
plutôt qu'implicite.

**R3 — un client qui voit son flux coupé au `SIGTERM` au lieu de voir la connexion
pendre.** C'est l'intention, et c'est un changement de comportement observable pour
la TUI et le dashboard : au lieu d'un `KeepAlive` qui continue d'arriver depuis un
moteur mourant, le flux se termine proprement. Les cinq arrêts de contrôle montrent
la suite attendue — cinq `POST /api/v1/sessions`, c'est-à-dire cinq reconnexions au
nouveau moteur. Aucune modification de la TUI n'est nécessaire : elle se reconnecte
déjà sur fin de flux, c'est ce que le contrôle du 26-29/11 mesure.

**R4 — les deux sites de construction d'`AppState`.** Le site de test (`mod.rs:2559`)
construit un `AppState` complet à la main ; oublier le champ y est une erreur de
compilation, pas un silence. Risque nul par le type, noté parce qu'un futur éditeur
se demandera s'il y a un `Default` à tenir : il n'y en a pas.

---

## Ordre de commit

1. **`sse_shutdown.rs` + câblage, sans toucher les sites.** Le module, le champ
   d'`AppState`, le jeton d'enfant aux deux constructions. La garde structurelle est
   écrite dans le même commit mais **doit rougir** : les six sites sont encore nus.
   C'est le rouge-avant de la garde, et il est enregistré dans le message de commit.
2. **Les six sites.** `tasks_stream.rs`, `permissions_stream.rs`, `a2a.rs` (trois
   sites), `investigate.rs`, `team_runs.rs`. La garde passe au vert à la fin de ce
   commit, et l'allowlist reste vide.
3. **Le test d'AC1 et le contrôle négatif de la garde.** Séparés du correctif pour
   que le rouge-avant du test se lise sur l'arbre : `git stash` du commit 2 n'est
   pas la manœuvre (règle du bac à sable), mais `git revert --no-commit` des six
   sites puis `cargo test mika3194_un_flux_sse_ouvert` l'est — et le résultat va
   dans le corps de PR.
4. **Fin de pipeline.** `cargo test -p mika-agent`, `cargo clippy`, `cargo fmt`,
   `scripts/verify-pipeline.sh origin/main`, commit, PR avec `Refs #3194`.

**Plancher.** Le vol est au plancher dès le commit 2 : les flux sont attachés, le
défaut mesuré est corrigé. Les commits 1 et 2 ne sont pas mergeables séparément (le
1 laisse la garde rouge) ; les 1+2 le sont.

---

## Definition of Done

- `crates/mika-agent/src/server/sse_shutdown.rs` existe et porte `until_shutdown`,
  la garde structurelle, son contrôle négatif, et l'allowlist vide avec son
  assertion de vacuité.
- `AppState` porte `sse_shutdown`, alimenté en jeton d'**enfant** de
  `kg_shutdown_token` aux deux sites de construction.
- Les six sites `Sse::new(` de `src/server/` passent par `until_shutdown`.
- Aucune ligne n'est ajoutée à la closure de `with_graceful_shutdown` : la
  propagation parent → enfant suffit, et un commentaire au site d'annulation le dit.
- `mika3194_un_flux_sse_ouvert_ne_retient_pas_larret` est vert, et son rouge-avant
  sur les six sites révertés est consigné dans le corps de PR.
- `cargo test -p mika-agent`, `cargo clippy`, `cargo fmt --check` et
  `scripts/verify-pipeline.sh origin/main` passent.
- Le corps de PR porte `Refs #3194` et non `Closes`, et nomme le vol 2 comme la
  suite.
- `Code review: delegated to mika-qa (mika#2694)` figure au corps de PR ; ni
  `ce-simplify-code` ni `ce-code-review` ne sont invoqués (vol de boucle).

---

## Acceptance criteria

Transcrits du corps de senara-solutions/mika#3194. **AC1 et AC2 sont fermés par ce
vol ; AC3 et AC4 sont le vol 2** et restent ouverts à son merge.

* **AC1.** Le flux `tasks/stream` se termine quand l'arrêt gracieux est signalé, par
  le même signal d'annulation que les ticks KG. Un test ouvre le flux, déclenche
  l'arrêt, et vérifie que `serve` rend la main. Le rouge-avant se fait sur `main`.
* **AC2.** Chaque autre flux SSE du serveur est relié au même signal, ou le plan dit
  pourquoi il n'en a pas besoin.
* **AC3.** *(vol 2)* L'arrêt gracieux porte une échéance. Au-delà, le moteur écrit
  une ligne qui nomme le nombre de connexions encore ouvertes, puis sort. Le plan
  choisit la durée et la justifie au regard des 5 s du superviseur.
* **AC4.** *(vol 2)* La ligne `server shut down cleanly`, ou la ligne d'échéance
  d'AC3, est la dernière du processus sur les deux branches. Son absence se lit donc
  comme « binaire antérieur » ou « processus tué », jamais comme un arrêt normal.

Correspondance de ce vol :

| critère | tenu par |
|---|---|
| AC1 — le flux termine | `until_shutdown` au site `tasks_stream.rs:288` + jeton d'enfant de `kg_shutdown_token` |
| AC1 — le test, rouge-avant sur `main` | `mika3194_un_flux_sse_ouvert_ne_retient_pas_larret` (écouteur réel, client `reqwest` gardé vivant, `timeout` 3 s) |
| AC2 — chaque autre flux | les cinq autres sites passent par le même combinateur ; la table du § *L'état* est le « un par un », et sa conclusion est qu'aucun n'est exempt ; la garde structurelle le tient pour les flux futurs |

---

## Revision history

- 2026-12-01 — plan initial, vol 1/2 (AC1 + AC2). Recensement des six sites `Sse::new(`
  par lecture du code à `d6ee6e7a` ; disponibilité de `take_until` vérifiée au
  `Cargo.lock` (`tokio-stream` 0.1.19) et aux imports existants des deux sites
  dashboard ; ordre de naissance `kg_shutdown_token` (l. 1305) avant `AppState`
  (l. 1987) vérifié, c'est ce qui rend le jeton d'enfant possible.
