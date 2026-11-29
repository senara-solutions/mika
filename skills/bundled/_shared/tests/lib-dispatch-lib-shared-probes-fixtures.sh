#!/bin/bash
# Les sondes de premier niveau partagées entre familles (mika#3178, vols 4 et 5).
# Deux au vol 4, une troisième au vol 5 — § *Ajout du vol 5* en fin de fichier.
#
# POURQUOI CE FICHIER EXISTE. Même cause qu'au vol 2 et qu'au vol 3 : une plage
# contiguë n'est pas auto-suffisante. Deux sondes sont DÉFINIES dans une famille
# déjà livrée et APPELÉES depuis des familles de ce vol et des suivants. Aucun
# découpage en plages contiguës ne garde cette chaîne entière.
#
# Les deux, mesurées à l'exécution pendant le groom du vol 4 — et par deux
# symptômes DIFFÉRENTS, dont le premier est le plus discret de la série :
#
#   - `_gate_probe` (agrégat l. 6858-6920, famille 8), lue par la famille 14 à
#     ses l. 11114/11120/11127/11132/11140. Symptôme : `_gate_probe: command not
#     found` à la l. 819 de la suite, et la suite MEURT sans imprimer son bloc
#     `Results:` — la forme que le vol 3 avait déjà rencontrée.
#   - `_t2178_line_of` + `_t2178_after` (agrégat l. 7419-7431, famille 9), lues
#     par la famille 13 (l. 9637), et plus loin par les familles 18
#     (l. 13509/13640/13725) et 24 (l. 18527). Symptôme : la suite tourne
#     jusqu'au bout, imprime son `Results:`, et rend UN `FAIL` de plus que
#     l'agrégat sur la même plage — `expected: yes / actual:` vide. L'appel vit
#     dans une substitution de commande, dont l'échec donne une chaîne vide au
#     lieu de tuer la suite. Une dépendance qui ne crie pas : elle se lit sur
#     l'écart de compteur avec l'agrégat, jamais sur une absence de sortie.
#
# C'est le cas que le ticket tranche d'avance : « un helper utilisé par
# plusieurs familles va dans cette bibliothèque ; un helper propre à une famille
# reste avec elle. » Promouvoir `_t2178_after` ici sert donc aussi les vols 5
# et 6, comme `REPO_ROOT` promu au vol 3 servait ce vol-ci.
#
# POURQUOI ICI ET NON DANS L'OSSATURE. `lib-dispatch-lib-suite.sh` est écrite par
# `Write` : y porter ces 76 lignes les ferait RECOPIER par le modèle, donc
# relire au lieu de prouver, et les compterait en lignes écrites (D2(b)). Extraites
# par `sed` vers ce nom-ci — admis par la permission claude-pilot#328 en `>>` —
# elles sont mot pour mot par construction. C'est le gabarit du vol 2
# (`lib-dispatch-lib-groom-gate-fixtures.sh`), repris terme pour terme.
#
# CE QUE LES DEUX PLAGES NE CONTIENNENT PAS, et c'est vérifié ligne à ligne avant
# extraction : aucune assertion `assert_*`, aucun `echo` de section. Les `echo`
# de `_gate_probe` sont des redirections vers des fichiers de son worktree
# temporaire. Sourcer ce fichier ne compte donc RIEN : les compteurs d'une suite
# restent ceux de sa seule plage, ce qui garde la parité d'AC2 lisible.
#
# Les lignes d'origine RESTENT en place dans les familles 8 et 9, où la
# redéfinition est sans effet — c'est ce qui garde exact le `diff` d'AC3 de ces
# deux suites déjà livrées, et celui des suites de ce vol.
#
# Plages d'origine, à la base 3849d757, extraites par `sed -n 'N,Mp'` (mika#3178
# D1(a), permission claude-pilot#328) — mot pour mot par construction :
#   - l. 6858-6920 : `_gate_probe` (famille 8). Monte un vrai worktree git, une
#     vraie plage de HEAD et un vrai `.stderr`, puis rend soit le verdict soit le
#     RESULT. Lit `$DISPATCH_LIB`, que l'ossature pose.
#   - l. 7419-7431 : `_t2178_line_of` et `_t2178_after` (famille 9). Comparateur
#     de position de deux sites dans la source de `dispatch-lib.sh` ; rend "no"
#     quand l'un des deux manque, de sorte qu'un invariant de position sur un
#     site absent n'est pas satisfait. Lit `$DISPATCH_LIB` lui aussi.
#
# Usage, depuis une suite de `_shared/tests/`, APRÈS le `source` de l'ossature :
#     source "$_SUITE_DIR/lib-dispatch-lib-shared-probes-fixtures.sh"
_gate_probe() {
    local mode="$1" dirty="$2" moved="$3" pr="$4" tools="$5" result_in="$6" wt_mode="${7:-real}" pilot_ran="${8:-1}"
    local base wt logdir pre post i
    base=$(mktemp -d "${TMPDIR:-/tmp}/mika-1996-test.XXXXXX")
    wt="$base/wt"; logdir="$base/logs"
    mkdir -p "$logdir"
    git init -q "$wt" 2>/dev/null
    echo initial > "$wt/f"
    git -C "$wt" add -A 2>/dev/null
    git -C "$wt" commit -q -m initial --no-verify 2>/dev/null
    pre=$(git -C "$wt" rev-parse HEAD)
    post="$pre"
    case "$moved" in
        content)
            echo more > "$wt/g"
            git -C "$wt" add -A 2>/dev/null
            git -C "$wt" commit -q -m "feat: real work" --no-verify 2>/dev/null
            post=$(git -C "$wt" rev-parse HEAD)
            ;;
        empty)
            # The wip(mika#1383) rescue marker is an --allow-empty commit by
            # construction: it moves HEAD without producing anything.
            git -C "$wt" commit -q --allow-empty --no-verify \
                -m "wip(mika#1383): auto-PR-create rescue" 2>/dev/null
            post=$(git -C "$wt" rev-parse HEAD)
            ;;
    esac
    if [ "$dirty" = "yes" ]; then
        echo uncommitted > "$wt/pilot-wrote-this.rs"
    fi
    if [ "$tools" != "none" ]; then
        : > "$logdir/probe-1996.stderr"
        i=0
        while [ "$i" -lt "$tools" ]; do
            echo "[tool:request] Bash {\"command\":\"ls\"}" >> "$logdir/probe-1996.stderr"
            i=$((i + 1))
        done
    fi
    (
        # shellcheck disable=SC1090
        source "$DISPATCH_LIB" 2>/dev/null || true
        WORKTREE_DIR="$wt"
        [ "$wt_mode" = "absent" ] && WORKTREE_DIR="$base/never-created"
        PRE_RUN_HEAD="$pre"
        POST_RUN_HEAD="$post"
        PR_URL="$pr"
        LOG_ID="probe-1996"
        PILOT_LOG_DIR="$logdir"
        RESULT="$result_in"
        TASK_ID="task-1996"
        SKILL="dev-pilot"
        SESSION_ID="sess-1996"
        PILOT_RAN="$pilot_ran"
        if [ "$mode" = "verdict" ]; then
            _measure_cycle_output 2>/dev/null
            printf '%s' "$CYCLE_OUTPUT_VERDICT"
        else
            _gate_non_empty_cycle 2>/dev/null
            printf '%s' "$RESULT"
        fi
    )
    rm -rf "$base"
}
_t2178_line_of() {
    grep -nF -- "$1" "$DISPATCH_LIB" 2>/dev/null | head -1 | cut -d: -f1
}

# "yes" when $1 appears further down the source than $2, "no" otherwise —
# including when either is absent: a position invariant over a site that does
# not exist is not satisfied.
_t2178_after() {
    local a b
    a=$(_t2178_line_of "$1")
    b=$(_t2178_line_of "$2")
    if [ -n "$a" ] && [ -n "$b" ] && [ "$a" -gt "$b" ]; then printf 'yes'; else printf 'no'; fi
}

# --- Ajout du vol 5 (mika#3178) : une TROISIÈME sonde, même cause -----------
#
# `_mika2496_logical_invocations` (agrégat l. 8291, famille 10, partie au vol 3)
# est lue par la famille 18 à sa l. 13520 : le scan de co-location S11 de
# mika#2636 lit l'INVOCATION LOGIQUE — commentaires retirés, continuations
# recollées — et non la ligne physique. Symptôme mesuré sur la famille 18
# extraite seule : `command not found` à l'appel, la substitution de commande
# rend une chaîne vide, et les trois assertions de S11 virent au FAIL sans que
# la suite s'arrête. Même classe discrète que `_t2178_after` ci-dessus.
#
# Seule cette fonction est promue, et non la chaîne `_mika2496_launch_candidates`
# / `_mika2496_unbounded_launches` qui la suit dans l'agrégat : la famille 18 ne
# lit que le joint. Promouvoir plus serait promouvoir sans mesure.
#
# Plage d'origine, à la base 305885cd, extraite par `sed -n 'N,Mp'` (mika#3178
# D1(a), permission claude-pilot#328) — mot pour mot par construction :
#   - l. 8289-8293 : son commentaire d'amont et la fonction (famille 10).
# Aucune assertion, aucun `echo` de section : la sourcer ne compte rien.
# Rend une invocation logique par ligne : commentaires retirés, continuations
# recollées. Le `sed` est l'idiome standard de recollement (`N` + `ta`).
_mika2496_logical_invocations() {
    grep -vE '^[[:space:]]*#' "$1" | sed -e :a -e '/\\$/N; s/\\\n/ /; ta'
}

# AJOUT DU VOL 6 : `_t2636_field`, le découpeur de champ des sondes de borne.
# Née dans l'agrégat à ses l. 13171-13172 (famille 18, partie au vol 5), elle
# est lue par la famille 19 (l. 14115, 14296-14297, 14300…) et par la famille 21.
# Même classe discrète que `_t2178_after` ci-dessus : l'appel vit dans une
# substitution de commande, dont l'échec rend une chaîne vide au lieu de tuer la
# suite — l'écart se lit sur le compteur `FAIL`, jamais sur une absence de sortie.
# Plage d'origine, à la base 1d86254e, extraite par `sed -n '13171,13172p'`
# (mika#3178 D1(a), permission claude-pilot#328) — mot pour mot par construction :
# son commentaire d'intention et la fonction. La l. 13173 définit `_t2636_err()`,
# HORS plage : aucune des deux familles ne l'appelle (mesuré au groom).
# Aucune assertion, aucun `echo` de section : la sourcer ne compte rien.
# Le champ 3 est du stderr libre — multiligne, pouvant contenir des `|`.
_t2636_field() { printf '%s' "$2" | head -1 | cut -d'|' -f"$1"; }

# SECOND AJOUT DU VOL 6 : les deux corps d'architecte ILLISIBLES que la sonde de
# relance de la famille 24 rejoue. Nées dans l'agrégat aux l. 6276-6278
# (famille 8, partie au vol 3) et l. 14647 (famille 20, partie au vol 5), elles
# sont lues par `_groom_retry_plan_probe_2996` à ses l. 82 et 88.
# Symptôme mesuré au lancement de la suite, et c'est la classe DISCRÈTE : la
# sonde tourne dans un sous-shell, `set -u` l'y tue sur `UNPARSED_1772: unbound
# variable`, le stderr est avalé par le `2>&1` de l'appel, et la suite rend
# `arch_calls=1` au lieu de 3 — 27 FAIL, aucun message de cause. Le compteur
# disait « la sonde n'a pas mené la boucle jusqu'à la relance », ce qui est vrai
# et ne nomme pas pourquoi.
# Plages d'origine, à la base 1d86254e, extraites par `sed -n 'N,Mp'` (mika#3178
# D1(a), permission claude-pilot#328) — mot pour mot par construction :
#   - l. 6271-6278 : `UNPARSED_1772` et son commentaire de vérification contre
#     les quatorze patrons de `_parse_disposition_fuzzy` (famille 8) ;
#   - l. 14641-14647 : `M2641_UNREADABLE` et son commentaire de vérification
#     contre les cinq tiers de `_parse_verdict` (famille 20).
# Aucune assertion, aucun `echo` de section : les sourcer ne compte rien. Leurs
# lignes d'origine RESTENT en place dans les suites des familles 8 et 20, où la
# ré-assignation est sans effet — c'est ce qui garde leur `diff` d'AC3 exact.
# Architect prose that is genuinely unparsable: no `Disposition:` line, no
# `Verdict:` line, and none of the fourteen paraphrase patterns tier 2 matches.
# Checked against `_parse_disposition_fuzzy` — a body that accidentally said
# "proceed" or "revise" would be parsed, and the fixture would replay a
# different class than the one it names.
UNPARSED_1772='I have read the document end to end. The framing is coherent and the
acceptance criteria tie back to the ticket. My notes on section three are
minor and mostly editorial. Nothing in here surprises me.'
# Le verbatim du ticket. Vérifié contre les cinq tiers de `_parse_verdict` :
# ni `escalate`/`cannot approve`/`human review needed`/`fundamental issues
# remain`, ni `groomed`/`approved`/`plan is ready`/`ship it`/`no remaining
# concerns` — le texte est en français, donc le fuzzy ne matche rien et le
# verdict est VIDE. Sans cette vérification la fixture rejouerait une autre
# classe que celle qu'elle nomme.
M2641_UNREADABLE='Je relis le plan révisé mika#2617 pour second passe. Analyse en cours des contrats de sortie et de la résolution des 12 rectifications.'
