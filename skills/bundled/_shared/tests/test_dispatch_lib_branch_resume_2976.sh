#!/bin/bash
# La porte de reprise de branche — extrait de test-dispatch-lib.sh par
# mika#3178, vol 6.
# Trois `REBASE_CONFLICT` en huit jours pour une racine unique : le nom de
# branche est dérivé du ticket, donc le groom d'un vol 2 dérive le nom du vol 1
# et le dispatch reprend une branche déjà atterrie. T1–T6 exercent la VRAIE
# `_branch_reuse_gate` sur un dépôt réel, et assertionnent les deux refs de la
# branche avant et après, jamais le seul jeton de verdict (mika#2976).
#
# Plage d'origine : lignes 16894–17701 de skills/bundled/_shared/test-dispatch-lib.sh
# à la base 1d86254e. Corps et queue extraits par `sed -n 'N,Mp'` (mika#3178
# D1(a), permission claude-pilot#325) : mot pour mot par construction.
set -euo pipefail
_SUITE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-dispatch-lib-suite.sh
source "$_SUITE_DIR/lib-dispatch-lib-suite.sh"
# shellcheck source=lib-dispatch-lib-shared-probes-fixtures.sh
source "$_SUITE_DIR/lib-dispatch-lib-shared-probes-fixtures.sh"
# `_fixture_setup` / `_fixture_cleanup` / `_assert_fixture_is_local` (agrégat
# l. 2824-2855, famille 4, partie au vol 2) sont lues par `_t2976_fixture`, qui
# monte le dépôt réel des douze cas. Sans elles : 12 FAIL « FAIL: fixture », la
# classe discrète à compteur — mesurée au lancement de cette suite, pas relue.
# shellcheck source=lib-dispatch-lib-groom-gate-fixtures.sh
source "$_SUITE_DIR/lib-dispatch-lib-groom-gate-fixtures.sh"
# ============================================================================
# mika#2976 — la porte de reprise de branche (T1 à T6)
# ============================================================================
#
# Trois `REBASE_CONFLICT` mesurés en huit jours, une racine : le nom de branche
# est dérivé du ticket, donc le groom d'un vol 2 dérive le nom du vol 1 et le
# dispatch reprend une branche déjà atterrie.
#
# Les six cas exercent `_branch_reuse_gate` — la production, pas une relecture de
# sa table — sur un dépôt RÉEL, et lisent la ligne `branch_reuse_gate` qu'elle
# émet. Chacun assertionne aussi les DEUX refs de la branche avant et après : un
# verdict juste suivi d'un effet de bord faux passerait une assertion portée sur
# le seul jeton.
#
# T3 et T4 sont deux contrôles négatifs distincts, et aucun n'est redondant : une
# implémentation qui oublierait le bras « aucune PR » passerait T3 et casserait
# T4 — et c'est le faux positif le plus coûteux du ticket, puisqu'il détruirait
# le plan d'un vol qui attend son dispatch d'implémentation. T6 sépare « la porte
# ne mord sur rien » de « la porte ne mesure rien ».

echo ""
echo "Test mika#2976: porte de reprise de branche (AC1/AC2/AC3)"
echo "----------------------------------------------------------"

# La mesure pose cinq globales ; un `$( )` autour d'elle n'en laisse sortir
# aucune, et la ligne de l'AC4 dirait alors `pr=none unmerged=0 tips=none` sur
# toute la population — un instrument qui mesure sa propre valeur par défaut.
# Les six cas ci-dessous le détectent déjà par leurs assertions sur `pr=` et
# `tips=` ; ce scan le nomme à la source, pour que le rouge dise *pourquoi*.
T2976_GATE_FUNC=$(sed -n '/^_branch_reuse_gate()/,/^}/p' "$DISPATCH_LIB")
assert_contains "mika#2976: le scan de la porte a du corps (bonne foi)" \
    "_branch_reuse_verdict" "$T2976_GATE_FUNC"
assert_not_contains "mika#2976: la porte ne capture PAS le verdict dans un sous-shell" \
    '$(_branch_reuse_verdict' "$T2976_GATE_FUNC"
assert_contains "mika#2976: la porte lit le jeton dans la globale" \
    '_BRANCH_REUSE_VERDICT' "$T2976_GATE_FUNC"

# La réinitialisation : le worktree part par le geste unique, la branche par un
# seul `branch -f`. Pas de `branch -D` — ni ici ni ailleurs dans ce fichier : le
# plan § 11 l'exclut, et un `-D` suivi d'un `-b` ouvrirait une fenêtre où la
# branche n'existe plus, qu'un échec du second geste rendrait permanente.
T2976_RESET_FUNC=$(sed -n '/^_reset_spent_branch()/,/^}/p' "$DISPATCH_LIB")
assert_contains "mika#2976: le scan de la réinitialisation a du corps (bonne foi)" \
    'origin/main' "$T2976_RESET_FUNC"
assert_contains "mika#2976: la réinitialisation délègue le retrait au geste unique" \
    '_stash_and_remove_worktree "$repo_dir" "$worktree_dir" "$worktree_dir" "$branch" set_up_worktree_spent' \
    "$T2976_RESET_FUNC"
assert_contains "mika#2976: la branche est posée par un seul branch -f" \
    'git -C "$repo_dir" branch -f "$branch" origin/main' "$T2976_RESET_FUNC"
assert_not_contains "mika#2976: aucun branch -D dans dispatch-lib (plan § 11)" \
    'branch -D' "$(cat "$DISPATCH_LIB")"

# Les sites d'appel, scannés depuis l'autre bout. Les scans de corps ci-dessus
# passeraient sur un geste correct que personne n'appelle ; ceux-ci ferment
# l'invariant mika#2449 — le troisième argument est le worktree CANONIQUE, et
# jamais `$SUB_REPO_DIR`, qui est le checkout de déploiement.
T2976_CALLS=$(grep -n '_stash_and_remove_worktree ' "$DISPATCH_LIB" | grep -v '^[0-9]*:_stash_and_remove_worktree()' || true)
T2976_CALL_COUNT=$(printf '%s\n' "$T2976_CALLS" | grep -c . || true)
if [ "$T2976_CALL_COUNT" -ge 2 ]; then
    PASS=$((PASS + 1)); echo "  ✓ mika#2976: le geste unique a ses deux sites d'appel (relic + périmée)"
else
    FAIL=$((FAIL + 1)); echo "  ✗ mika#2976: le geste unique devrait avoir ≥2 sites d'appel, trouvé $T2976_CALL_COUNT"
    echo "    actual: $T2976_CALLS"
fi
assert_not_contains "mika#2976: aucun site ne nomme SUB_REPO_DIR comme cible de récupération (mika#2449)" \
    'SUB_REPO_DIR" "$SUB_REPO_DIR' "$T2976_CALLS"
assert_contains "mika#2976: le site du relic nomme le worktree canonique" \
    '_stash_and_remove_worktree "$SUB_REPO_DIR" "$existing_wt" "$WORKTREE_DIR" "$BRANCH" set_up_worktree_relic' \
    "$T2976_CALLS"

# Le site de la porte : `exit 1` et non `|| true`. Avec `|| true`, la halte de
# l'AC3 poserait `RESULT` et le dispatch continuerait quand même sur la branche
# qu'elle vient de déclarer en péril — un message d'arrêt sans arrêt.
T2976_SET_UP=$(sed -n '/^_set_up_worktree()/,/^}/p' "$DISPATCH_LIB")
assert_contains "mika#2976: le site de la porte arrête le dispatch sur la halte" \
    'if ! _branch_reuse_gate "$SUB_REPO_DIR" "$REPO" "$BRANCH" "$WORKTREE_DIR" "$ISSUE_NUM"; then' \
    "$T2976_SET_UP"
assert_not_contains "mika#2976: la porte n'est pas appelée en || true" \
    '_branch_reuse_gate "$SUB_REPO_DIR" "$REPO" "$BRANCH" "$WORKTREE_DIR" "$ISSUE_NUM" || true' \
    "$T2976_SET_UP"
# Le troisième bras du bloc reprise-ou-création est EXPLICITE : sans lui, la
# correction serait héritée de la seconde tentative d'un repli écrit pour le
# diagnostic de double échec de mika#1472, donc perdue au premier refactor.
assert_contains "mika#2976: le bloc reprise-ou-création a un troisième bras explicite" \
    'if [ "${BRANCH_SPENT:-0}" = "1" ]; then' "$T2976_SET_UP"
assert_contains "mika#2976: une branche réinitialisée ne reprend pas un worktree" \
    '[ "${BRANCH_SPENT:-0}" != "1" ] && [ -d "$WORKTREE_DIR" ]' "$T2976_SET_UP"

# Harnais : `_fixture_setup` (bare file:// + clone) étendu d'une RACINE DE
# WORKTREES portant le segment géré `/.claude/worktrees/`. Sans ce segment, le
# terme T4 de `_assert_removable_worktree_path` (mika#1943) refuse tout retrait
# et les six cas mesureraient la garde au lieu de la porte.
_t2976_fixture() {
    _fixture_setup
    _assert_fixture_is_local || return 1
    T2976_ROOT=$(mktemp -d)
    T2976_WT_ROOT="$T2976_ROOT/.claude/worktrees"
    mkdir -p "$T2976_WT_ROOT"
}

_t2976_cleanup() {
    _fixture_cleanup
    rm -rf "$T2976_ROOT" 2>/dev/null || true
}

# `_t2976_commit <fichier> <contenu> <sujet>` — un commit sur la branche courante.
_t2976_commit() {
    printf '%s\n' "$2" > "$FIXTURE_CLONE/$1"
    git -C "$FIXTURE_CLONE" add "$1" >/dev/null 2>&1
    git -C "$FIXTURE_CLONE" commit -q -m "$3"
}

# Les DEUX refs en une chaîne, pour l'assertion « avant / après ». Une seule ref
# lue laisserait passer un effet de bord sur l'autre — c'est précisément le
# troisième cas du ticket, où la ref locale `origin/…` pointait sur un sha que
# le distant ne portait plus.
_t2976_refs() {
    printf '%s|%s' \
        "$(git -C "$FIXTURE_CLONE" rev-parse --verify --quiet "refs/heads/$1" || echo none)" \
        "$(git -C "$FIXTURE_CLONE" rev-parse --verify --quiet "refs/remotes/origin/$1" || echo none)"
}

# --- T1 (AC2a) : branche LOCALE seule, PR mergée, tête absorbée par un squash --
#
# Le second cas du ticket : origin avait supprimé la branche au merge de la PR,
# la branche locale et son worktree sont restés sur la tête approuvée.
test_t2976_local_spent() {
    _t2976_fixture || { echo "FAIL: fixture"; return 0; }
    local br="fix/2976/t1" wt="$T2976_WT_ROOT/fix-2976-t1"

    git -C "$FIXTURE_CLONE" checkout -q -b "$br"
    _t2976_commit plan.md "plan du vol 1" "docs(plans): groom mika#2976"
    local tip; tip=$(git -C "$FIXTURE_CLONE" rev-parse HEAD)
    git -C "$FIXTURE_CLONE" checkout -q main
    # Le squash : `main` reçoit le MÊME patch sous un autre sha. C'est ce que
    # `rev-list --count` ne sait pas voir et que `--cherry-mark` voit.
    # `-x` et non un cherry-pick nu : sur le même parent, dans la même seconde et
    # sous la même identité, un cherry-pick nu rend le MÊME sha que `$tip`. Ce
    # n'est plus un squash mais un fast-forward, la tête de branche est déjà
    # `origin/main`, et l'assertion « la branche repart de origin/main » passe
    # sans que rien n'ait bougé. La ligne `(cherry picked from …)` change le sha
    # et laisse le patch-id intact. Même raison aux trois autres fixtures.
    git -C "$FIXTURE_CLONE" cherry-pick -x "$tip" >/dev/null 2>&1
    git -C "$FIXTURE_CLONE" push -q origin main
    git -C "$FIXTURE_CLONE" worktree add -q "$wt" "$br" >/dev/null 2>&1
    # La branche n'a JAMAIS été poussée : origin ne la porte pas.
    if [ "$(git -C "$FIXTURE_CLONE" rev-parse main)" = "$tip" ]; then
        _t2976_cleanup
        echo "FAIL: fixture: le squash a rendu le sha de la branche, la scène n'est plus un squash"
        return 0
    fi

    gh() { printf '[{"number":2971,"state":"MERGED"}]\n'; }

    local before after gate_log rc=0
    before=$(_t2976_refs "$br")
    BRANCH_SPENT=0; RESULT=""
    _branch_reuse_gate "$FIXTURE_CLONE" mika "$br" "$wt" 2976 2>"$T2976_ROOT/t1.err" || rc=$?
    after=$(_t2976_refs "$br")
    gate_log=$(cat "$T2976_ROOT/t1.err" 2>/dev/null || true)

    local failures=""
    grep -qF -- 'verdict=spent' <<<"$gate_log" || failures="${failures}verdict should be spent, log: $gate_log; "
    grep -qF -- 'unmerged=0' <<<"$gate_log" || failures="${failures}unmerged should be 0; "
    grep -qF -- 'pr=#2971 MERGED' <<<"$gate_log" || failures="${failures}pr field should name the merged PR; "
    # La ref lue est la ref LOCALE : origin n'a jamais porté cette branche.
    grep -qF -- 'tips=refs/heads/' <<<"$gate_log" || failures="${failures}tips should name the local ref; "
    # L'EFFET (AC1) : la branche repart de `origin/main`, et son worktree a été
    # retiré. Le jeton seul laisserait passer une décision juste sans effet.
    grep -qF -- 'action=reset' <<<"$gate_log" || failures="${failures}action should be reset; "
    [ "${BRANCH_SPENT:-x}" = "1" ] || failures="${failures}BRANCH_SPENT should be 1; "
    local main_sha; main_sha=$(git -C "$FIXTURE_CLONE" rev-parse refs/remotes/origin/main)
    [ "$after" = "$main_sha|none" ] || failures="${failures}branch should be reset to origin/main (got $after, want $main_sha|none, was $before); "
    [ ! -d "$wt" ] || failures="${failures}spent worktree should be removed; "
    [ "$rc" = "0" ] || failures="${failures}a reset must not halt (rc=$rc); "

    _t2976_cleanup
    if [ -z "$failures" ]; then echo "PASS"; else echo "FAIL: $failures"; fi
}

# --- T2 (AC2b) : branche SUR ORIGIN, PR mergée, en retard sur main ------------
#
# Le premier cas du ticket (mika#1727), sous forme réduite : la branche est à
# deux commits de retard au lieu de 584. Le bras sous test est
# `_remote_branch_exists`, pas le NOMBRE de commits de retard.
test_t2976_remote_spent() {
    _t2976_fixture || { echo "FAIL: fixture"; return 0; }
    local br="fix/2976/t2"

    git -C "$FIXTURE_CLONE" checkout -q -b "$br"
    _t2976_commit feature.txt "v1" "feat(2976): le vol 1"
    local tip; tip=$(git -C "$FIXTURE_CLONE" rev-parse HEAD)
    git -C "$FIXTURE_CLONE" push -q origin "$br"
    git -C "$FIXTURE_CLONE" checkout -q main
    git -C "$FIXTURE_CLONE" cherry-pick -x "$tip" >/dev/null 2>&1
    _t2976_commit other.txt "suite" "chore: un commit de plus sur main"
    git -C "$FIXTURE_CLONE" push -q origin main
    # La ref LOCALE est retirée : la branche ne vit plus que sur origin.
    # `update-ref -d` et non `branch -D` — la permission-policy du pilote refuse
    # cette seconde forme d'un refus TERMINAL (plan mika#2976 § 11).
    git -C "$FIXTURE_CLONE" update-ref -d "refs/heads/$br"

    gh() { printf '[{"number":1728,"state":"MERGED"}]\n'; }

    local before after gate_log rc=0
    before=$(_t2976_refs "$br")
    BRANCH_SPENT=0; RESULT=""
    _branch_reuse_gate "$FIXTURE_CLONE" mika "$br" "$T2976_WT_ROOT/fix-2976-t2" 1727 2>"$T2976_ROOT/t2.err" || rc=$?
    after=$(_t2976_refs "$br")
    gate_log=$(cat "$T2976_ROOT/t2.err" 2>/dev/null || true)

    local failures=""
    grep -qF -- 'verdict=spent' <<<"$gate_log" || failures="${failures}verdict should be spent, log: $gate_log; "
    grep -qF -- 'unmerged=0' <<<"$gate_log" || failures="${failures}unmerged should be 0; "
    # La ref lue est la ref DISTANTE : la locale n'existe plus. C'est la moitié
    # de la population qu'une lecture à une seule ref manquerait.
    grep -qF -- 'tips=refs/remotes/origin/' <<<"$gate_log" || failures="${failures}tips should name the remote ref; "
    case "$before" in none\|*) ;; *) failures="${failures}fixture should have no local ref ($before); " ;; esac
    grep -qF -- 'action=reset' <<<"$gate_log" || failures="${failures}action should be reset; "
    [ "${BRANCH_SPENT:-x}" = "1" ] || failures="${failures}BRANCH_SPENT should be 1; "
    # La ref locale est POSÉE sur `origin/main` — et la ref DISTANTE n'a pas
    # bougé. La réinitialisation est locale : rien ne pousse, rien ne supprime
    # sur origin, et c'est `git push --force-with-lease` du post-vol qui tranchera
    # au moment où il y aura quelque chose à pousser.
    [ "$after" = "$(git -C "$FIXTURE_CLONE" rev-parse refs/remotes/origin/main)|${before#none|}" ] \
        || failures="${failures}local ref should be origin/main and remote ref unmoved (got $after, was $before); "
    [ "$rc" = "0" ] || failures="${failures}a reset must not halt (rc=$rc); "

    _t2976_cleanup
    if [ -z "$failures" ]; then echo "PASS"; else echo "FAIL: $failures"; fi
}

# --- T3 (AC2c, contrôle négatif) : une PR OUVERTE se reprend ------------------
#
# Le cas NOMINAL de reprise d'un vol en cours. Si ce test rougit, la porte a
# cessé d'être une porte.
test_t2976_open_pr_live() {
    _t2976_fixture || { echo "FAIL: fixture"; return 0; }
    local br="fix/2976/t3" wt="$T2976_WT_ROOT/fix-2976-t3"

    git -C "$FIXTURE_CLONE" checkout -q -b "$br"
    _t2976_commit wip.txt "travail en cours" "feat(2976): vol en cours"
    git -C "$FIXTURE_CLONE" push -q origin "$br"
    git -C "$FIXTURE_CLONE" checkout -q main
    git -C "$FIXTURE_CLONE" worktree add -q "$wt" "$br" >/dev/null 2>&1

    # Deux PR sur le même head : une FERMÉE, une OUVERTE. C'est la population
    # que le terme positif « il existe une PR mergée ou fermée » déclarerait
    # périmée à tort, et c'est pourquoi le prédicat est formulé en négatif.
    gh() { printf '[{"number":2900,"state":"CLOSED"},{"number":2983,"state":"OPEN"}]\n'; }

    local before after gate_log rc=0
    before=$(_t2976_refs "$br")
    BRANCH_SPENT=0; RESULT=""
    _branch_reuse_gate "$FIXTURE_CLONE" mika "$br" "$wt" 2976 2>"$T2976_ROOT/t3.err" || rc=$?
    after=$(_t2976_refs "$br")
    gate_log=$(cat "$T2976_ROOT/t3.err" 2>/dev/null || true)

    local failures=""
    grep -qF -- 'verdict=live' <<<"$gate_log" || failures="${failures}verdict should be live, log: $gate_log; "
    grep -qF -- 'action=reuse' <<<"$gate_log" || failures="${failures}action should be reuse; "
    [ "$before" = "$after" ] || failures="${failures}branch refs moved ($before -> $after); "
    [ "${BRANCH_SPENT:-x}" = "0" ] || failures="${failures}BRANCH_SPENT should stay 0; "
    [ "$rc" = "0" ] || failures="${failures}gate should not halt (rc=$rc); "
    [ -d "$wt" ] || failures="${failures}worktree should be intact; "

    _t2976_cleanup
    if [ -z "$failures" ]; then echo "PASS"; else echo "FAIL: $failures"; fi
}

# --- T4 (AC2c bis, second contrôle négatif) : AUCUNE PR se reprend ------------
#
# La branche de groom poussée avec son plan et pas encore implémentée. La traiter
# comme périmée détruirait ce plan : le faux positif le plus coûteux du ticket.
test_t2976_no_pr_live() {
    _t2976_fixture || { echo "FAIL: fixture"; return 0; }
    local br="fix/2976/t4" wt="$T2976_WT_ROOT/fix-2976-t4"

    git -C "$FIXTURE_CLONE" checkout -q -b "$br"
    _t2976_commit plan.md "le plan, jamais implémenté" "docs(plans): groom mika#2976"
    git -C "$FIXTURE_CLONE" push -q origin "$br"
    git -C "$FIXTURE_CLONE" checkout -q main
    git -C "$FIXTURE_CLONE" worktree add -q "$wt" "$br" >/dev/null 2>&1

    gh() { printf '[]\n'; }

    local before after gate_log rc=0
    before=$(_t2976_refs "$br")
    BRANCH_SPENT=0; RESULT=""
    _branch_reuse_gate "$FIXTURE_CLONE" mika "$br" "$wt" 2976 2>"$T2976_ROOT/t4.err" || rc=$?
    after=$(_t2976_refs "$br")
    gate_log=$(cat "$T2976_ROOT/t4.err" 2>/dev/null || true)

    local failures=""
    grep -qF -- 'verdict=live' <<<"$gate_log" || failures="${failures}verdict should be live, log: $gate_log; "
    grep -qF -- 'action=reuse' <<<"$gate_log" || failures="${failures}action should be reuse; "
    grep -qF -- 'pr=none' <<<"$gate_log" || failures="${failures}pr field should be none; "
    [ "$before" = "$after" ] || failures="${failures}branch refs moved ($before -> $after); "
    [ -d "$wt" ] || failures="${failures}worktree should be intact; "

    _t2976_cleanup
    if [ -z "$failures" ]; then echo "PASS"; else echo "FAIL: $failures"; fi
}

# --- T5 (AC3) : PR mergée, MAIS un patch absent de main ⇒ halte ---------------
#
# Une PR mergée ne prouve pas que TOUT ce que porte la branche est dans `main` :
# un commit poussé après l'approbation, ou le résidu d'un `wip()` de la chaîne de
# secours, y vit encore. C'est la population que la porte ne peut pas disposer
# sans risque de perte.
test_t2976_unmerged_work_halts() {
    _t2976_fixture || { echo "FAIL: fixture"; return 0; }
    local br="fix/2976/t5" wt="$T2976_WT_ROOT/fix-2976-t5"

    git -C "$FIXTURE_CLONE" checkout -q -b "$br"
    _t2976_commit plan.md "le plan, mergé" "docs(plans): groom mika#2976"
    local merged_tip; merged_tip=$(git -C "$FIXTURE_CLONE" rev-parse HEAD)
    _t2976_commit rescue.txt "rescapé" "wip(2976): rescapé de la chaîne de secours"
    local lost; lost=$(git -C "$FIXTURE_CLONE" rev-parse HEAD)
    git -C "$FIXTURE_CLONE" push -q origin "$br"
    git -C "$FIXTURE_CLONE" checkout -q main
    # SEUL le plan atterrit sur main : le `wip()` n'y est pas.
    git -C "$FIXTURE_CLONE" cherry-pick -x "$merged_tip" >/dev/null 2>&1
    git -C "$FIXTURE_CLONE" push -q origin main
    git -C "$FIXTURE_CLONE" worktree add -q "$wt" "$br" >/dev/null 2>&1

    gh() { printf '[{"number":2977,"state":"MERGED"}]\n'; }

    local before after gate_log stashes rc=0
    before=$(_t2976_refs "$br")
    stashes=$(git -C "$FIXTURE_CLONE" stash list 2>/dev/null | grep -c . || true)
    BRANCH_SPENT=0; RESULT=""
    _branch_reuse_gate "$FIXTURE_CLONE" mika "$br" "$wt" 2976 2>"$T2976_ROOT/t5.err" || rc=$?
    after=$(_t2976_refs "$br")
    gate_log=$(cat "$T2976_ROOT/t5.err" 2>/dev/null || true)

    local failures=""
    grep -qF -- 'verdict=unmerged_work' <<<"$gate_log" || failures="${failures}verdict should be unmerged_work, log: $gate_log; "
    grep -qF -- 'unmerged=1' <<<"$gate_log" || failures="${failures}unmerged should be 1; "
    # Le commit en péril est NOMMÉ, et pas seulement compté : c'est ce que
    # l'opérateur lira pour le récupérer.
    grep -qF -- "$lost" <<<"${_BRANCH_REUSE_COMMITS:-}" \
        || failures="${failures}the unmerged commit should be named ($lost not in '${_BRANCH_REUSE_COMMITS:-}'); "
    # L'effet, autant que le message : rien n'a bougé, rien n'a été stashé.
    [ "$before" = "$after" ] || failures="${failures}branch refs moved ($before -> $after); "
    [ "$stashes" = "$(git -C "$FIXTURE_CLONE" stash list 2>/dev/null | grep -c . || true)" ] \
        || failures="${failures}a stash entry was created; "
    [ -d "$wt" ] || failures="${failures}worktree should be untouched; "
    # La HALTE : un statut neuf, le sha en péril dans le corps, et la phrase sur
    # l'effet — que le placement du site d'appel, en amont du nettoyage du relic,
    # rend vraie.
    grep -qF -- 'action=halt' <<<"$gate_log" || failures="${failures}action should be halt; "
    [ "$rc" = "1" ] || failures="${failures}gate should halt the dispatch (rc=$rc); "
    grep -qF -- 'STATUS=BRANCH_HAS_UNMERGED_WORK' <<<"${RESULT:-}" \
        || failures="${failures}RESULT should carry the new status, got '${RESULT:-<empty>}'; "
    grep -qF -- "$lost" <<<"${RESULT:-}" || failures="${failures}RESULT should name the unmerged sha; "
    grep -qF -- '#2977 MERGED' <<<"${RESULT:-}" || failures="${failures}RESULT should name the terminal PR; "
    grep -qF -- 'Nothing was reset, nothing was removed, nothing was stashed.' <<<"${RESULT:-}" \
        || failures="${failures}RESULT should state its own non-effect; "
    [ "${BRANCH_SPENT:-x}" = "0" ] || failures="${failures}BRANCH_SPENT should stay 0 on halt; "

    _t2976_cleanup
    if [ -z "$failures" ]; then echo "PASS"; else echo "FAIL: $failures"; fi
}

# --- T6 (non-mesure) : `gh` muet sur une branche par ailleurs périmée ---------
#
# Sépare « la porte ne mord sur rien » de « la porte ne mesure rien ». Le régime
# attendu de cette population est VIDE ; un non-zéro en production rougit le
# relevé de l'AC4 plutôt que de passer pour une reprise nominale.
test_t2976_undetermined() {
    _t2976_fixture || { echo "FAIL: fixture"; return 0; }
    local br="fix/2976/t6" wt="$T2976_WT_ROOT/fix-2976-t6"

    git -C "$FIXTURE_CLONE" checkout -q -b "$br"
    _t2976_commit plan.md "plan du vol 1" "docs(plans): groom mika#2976"
    local tip; tip=$(git -C "$FIXTURE_CLONE" rev-parse HEAD)
    git -C "$FIXTURE_CLONE" checkout -q main
    git -C "$FIXTURE_CLONE" cherry-pick -x "$tip" >/dev/null 2>&1
    git -C "$FIXTURE_CLONE" push -q origin main
    git -C "$FIXTURE_CLONE" worktree add -q "$wt" "$br" >/dev/null 2>&1

    # Aucune sortie réseau depuis le harness, et la mesure ÉCHOUE. `gh` n'est
    # jamais invoqué via `command`, donc la fonction l'emporte (précédent
    # `_t2492_recovery_probe`).
    gh() { return 1; }

    local before after gate_log rc=0
    before=$(_t2976_refs "$br")
    BRANCH_SPENT=0; RESULT=""
    _branch_reuse_gate "$FIXTURE_CLONE" mika "$br" "$wt" 2976 2>"$T2976_ROOT/t6.err" || rc=$?
    after=$(_t2976_refs "$br")
    gate_log=$(cat "$T2976_ROOT/t6.err" 2>/dev/null || true)

    local failures=""
    grep -qF -- 'verdict=undetermined' <<<"$gate_log" || failures="${failures}verdict should be undetermined, log: $gate_log; "
    grep -qF -- 'action=reuse_unmeasured' <<<"$gate_log" || failures="${failures}action should be reuse_unmeasured; "
    [ "$before" = "$after" ] || failures="${failures}branch refs moved ($before -> $after); "
    [ "${BRANCH_SPENT:-x}" = "0" ] || failures="${failures}BRANCH_SPENT should stay 0; "
    [ "$rc" = "0" ] || failures="${failures}non-measure must not halt (rc=$rc); "

    _t2976_cleanup
    if [ -z "$failures" ]; then echo "PASS"; else echo "FAIL: $failures"; fi
}

# ═════════════════════════════════════════════════════════════════════════════
# mika#2976 vol 2 — T7 à T12 (plan § 13.5)
#
# Trois défauts du vol 1, relevés par la sonde d'AC4 : un squash de plusieurs
# commits jugé `unmerged_work` (AC6, AC7), le plan du groom courant pris pour un
# travail laissé derrière (AC8), une ref de suivi périmée lue comme vivante
# (AC9). Chaque cas porte son contrôle négatif DANS LA MÊME FONCTION, sur la même
# fixture : un vert du positif sans le rouge du négatif ne prouverait que la
# complaisance de la porte.
#
# Les dates sont POSÉES, pas subies : la partition de l'AC8 lit la date de
# commit contre `mergedAt`, et un test qui dépendrait de l'horloge de la machine
# mesurerait l'horloge. Antérieur = 1700000000 (+ décalage), merge = 1700001000
# (2023-11-14T22:30:00Z), postérieur = 1700002000.
T2976_ANTE=1700000000
T2976_MERGED_ISO="2023-11-14T22:30:00Z"
T2976_POST=1700002000

# `_t2976_commit_at <epoch> <fichier> <contenu> <sujet>` — un commit daté.
_t2976_commit_at() {
    printf '%s\n' "$3" > "$FIXTURE_CLONE/$2"
    git -C "$FIXTURE_CLONE" add "$2" >/dev/null 2>&1
    GIT_COMMITTER_DATE="@$1 +0000" GIT_AUTHOR_DATE="@$1 +0000" \
        git -C "$FIXTURE_CLONE" commit -q -m "$4"
}

# La PR précédente, MERGÉE, avec son instant de fermeture.
_t2976_gh_merged() {
    gh() { printf '[{"number":2985,"state":"MERGED","mergedAt":"%s","closedAt":"%s"}]\n' \
        "$T2976_MERGED_ISO" "$T2976_MERGED_ISO"; }
}

# `_t2976_run_gate <branche> <worktree> <tag>` — exerce la PRODUCTION et relève
# l'avant, l'après, le journal, le rc et le compte de stash.
_t2976_run_gate() {
    T2976_BEFORE=$(_t2976_refs "$1")
    T2976_STASHES=$(git -C "$FIXTURE_CLONE" stash list 2>/dev/null | grep -c . || true)
    BRANCH_SPENT=0; RESULT=""; T2976_RC=0
    _branch_reuse_gate "$FIXTURE_CLONE" mika "$1" "$2" 2976 2>"$T2976_ROOT/$3.err" || T2976_RC=$?
    T2976_AFTER=$(_t2976_refs "$1")
    T2976_LOG=$(cat "$T2976_ROOT/$3.err" 2>/dev/null || true)
}

# Les assertions d'une halte : verdict, action, rc, sha nommé, et rien n'a bougé.
# Écrit les manquements sur stdout, préfixés de `$2`.
_t2976_assert_halt() {
    local named="$1" tag="$2" f=""
    grep -qF -- 'verdict=unmerged_work' <<<"$T2976_LOG" || f="${f}${tag}: verdict should be unmerged_work, log: $T2976_LOG; "
    grep -qF -- 'action=halt' <<<"$T2976_LOG" || f="${f}${tag}: action should be halt; "
    [ "$T2976_RC" = "1" ] || f="${f}${tag}: gate should halt (rc=$T2976_RC); "
    grep -qF -- 'STATUS=BRANCH_HAS_UNMERGED_WORK' <<<"${RESULT:-}" || f="${f}${tag}: RESULT should carry the halt status; "
    grep -qF -- "$named" <<<"${RESULT:-}" || f="${f}${tag}: RESULT should name $named; "
    [ "$T2976_BEFORE" = "$T2976_AFTER" ] || f="${f}${tag}: refs moved ($T2976_BEFORE -> $T2976_AFTER); "
    [ "$T2976_STASHES" = "$(git -C "$FIXTURE_CLONE" stash list 2>/dev/null | grep -c . || true)" ] \
        || f="${f}${tag}: a stash entry was created; "
    [ "${BRANCH_SPENT:-x}" = "0" ] || f="${f}${tag}: BRANCH_SPENT should stay 0; "
    printf '%s' "$f"
}

# Les assertions d'une réinitialisation : la branche repart de origin/main.
_t2976_assert_reset() {
    local br="$1" wt="$2" tag="$3" f="" main_sha
    main_sha=$(git -C "$FIXTURE_CLONE" rev-parse refs/remotes/origin/main)
    grep -qF -- 'verdict=spent' <<<"$T2976_LOG" || f="${f}${tag}: verdict should be spent, log: $T2976_LOG; "
    grep -qF -- 'action=reset' <<<"$T2976_LOG" || f="${f}${tag}: action should be reset; "
    [ "${BRANCH_SPENT:-x}" = "1" ] || f="${f}${tag}: BRANCH_SPENT should be 1; "
    [ "${T2976_AFTER%%|*}" = "$main_sha" ] || f="${f}${tag}: local ref should be origin/main (got $T2976_AFTER); "
    [ ! -d "$wt" ] || f="${f}${tag}: spent worktree should be removed; "
    [ "$T2976_RC" = "0" ] || f="${f}${tag}: a reset must not halt (rc=$T2976_RC); "
    printf '%s' "$f"
}

# --- T7 : UN commit squashé, et son contrôle négatif --------------------------
#
# Le cas que le vol 1 savait déjà juger (E1), refait par un vrai `merge --squash`
# et daté : il ne doit pas régresser. Négatif : la même branche portant en plus
# un commit d'AVANT le merge, absent de `main`.
test_t2976_single_squash() {
    _t2976_fixture || { echo "FAIL: fixture"; return 0; }
    local br="fix/2976/t7" neg="fix/2976/t7-neg" wt="$T2976_WT_ROOT/fix-2976-t7"

    git -C "$FIXTURE_CLONE" checkout -q -b "$br"
    _t2976_commit_at "$T2976_ANTE" plan.md "plan du vol 1" "docs(plans): groom mika#2976"
    git -C "$FIXTURE_CLONE" checkout -q -b "$neg"
    _t2976_commit_at "$((T2976_ANTE + 20))" lost.txt "jamais mergé" "wip(2976): resté derrière"
    local lost; lost=$(git -C "$FIXTURE_CLONE" rev-parse HEAD)
    git -C "$FIXTURE_CLONE" checkout -q main
    git -C "$FIXTURE_CLONE" merge -q --squash "$br" >/dev/null 2>&1
    git -C "$FIXTURE_CLONE" commit -q -m "docs(plans): groom mika#2976 (#2985)"
    git -C "$FIXTURE_CLONE" push -q origin main
    git -C "$FIXTURE_CLONE" worktree add -q "$wt" "$br" >/dev/null 2>&1
    _t2976_gh_merged

    local failures=""
    _t2976_run_gate "$br" "$wt" t7
    failures="${failures}$(_t2976_assert_reset "$br" "$wt" positif)"
    grep -qF -- 'containment=per_commit' <<<"$T2976_LOG" || failures="${failures}positif: containment should be per_commit; "
    grep -qF -- 'current=0' <<<"$T2976_LOG" || failures="${failures}positif: current should be 0; "

    _t2976_run_gate "$neg" "$T2976_WT_ROOT/fix-2976-t7-neg" t7neg
    failures="${failures}$(_t2976_assert_halt "$lost" négatif)"
    grep -qF -- 'containment=work' <<<"$T2976_LOG" || failures="${failures}négatif: containment should be work; "

    _t2976_cleanup
    if [ -z "$failures" ]; then echo "PASS"; else echo "FAIL: $failures"; fi
}

# --- T8 (AC6) : plan + code squashés en UN commit, et son contrôle négatif ----
#
# La fixture que le vol 1 n'avait pas. `merge --squash`, jamais deux
# `cherry-pick -x` : des cherry-picks garderaient les patch-ids individuels, E1
# absorberait la branche et le test mesurerait le vol 1 (plan § 10, piège 2). La
# fixture assertionne donc sa propre scène avant de mesurer.
test_t2976_multi_squash() {
    _t2976_fixture || { echo "FAIL: fixture"; return 0; }
    local br="fix/2976/t8" neg="fix/2976/t8-neg" wt="$T2976_WT_ROOT/fix-2976-t8"

    local mb; mb=$(git -C "$FIXTURE_CLONE" rev-parse main)
    git -C "$FIXTURE_CLONE" checkout -q -b "$br"
    _t2976_commit_at "$T2976_ANTE" plan.md "plan du vol 1" "docs(plans): groom mika#2976"
    local plan_sha; plan_sha=$(git -C "$FIXTURE_CLONE" rev-parse HEAD)
    _t2976_commit_at "$((T2976_ANTE + 10))" code.txt "le code du vol 1" "fix(2976): le code du vol 1"
    local code_sha; code_sha=$(git -C "$FIXTURE_CLONE" rev-parse HEAD)
    git -C "$FIXTURE_CLONE" checkout -q -b "$neg"
    _t2976_commit_at "$((T2976_ANTE + 20))" lost.txt "jamais mergé" "wip(2976): resté derrière"
    local lost; lost=$(git -C "$FIXTURE_CLONE" rev-parse HEAD)
    git -C "$FIXTURE_CLONE" checkout -q main
    git -C "$FIXTURE_CLONE" merge -q --squash "$br" >/dev/null 2>&1
    git -C "$FIXTURE_CLONE" commit -q -m "fix(2976): le vol 1 (#2985)"
    git -C "$FIXTURE_CLONE" push -q origin main
    git -C "$FIXTURE_CLONE" worktree add -q "$wt" "$br" >/dev/null 2>&1
    _t2976_gh_merged

    local failures=""
    # La scène : UN commit de plus que la merge-base sur main, et aucun des deux
    # commits de la branche n'y est.
    [ "$(git -C "$FIXTURE_CLONE" rev-list --count "$mb..main")" = "1" ] \
        || failures="${failures}scène: main should carry exactly one squash commit; "
    if git -C "$FIXTURE_CLONE" merge-base --is-ancestor "$plan_sha" main \
        || git -C "$FIXTURE_CLONE" merge-base --is-ancestor "$code_sha" main; then
        failures="${failures}scène: a branch commit reached main, this is not a squash; "
    fi

    _t2976_run_gate "$br" "$wt" t8
    failures="${failures}$(_t2976_assert_reset "$br" "$wt" positif)"
    grep -qF -- 'containment=cumulative' <<<"$T2976_LOG" || failures="${failures}positif: containment should be cumulative (E2), log: $T2976_LOG; "
    grep -qF -- 'unmerged=0' <<<"$T2976_LOG" || failures="${failures}positif: unmerged should be 0; "

    _t2976_run_gate "$neg" "$T2976_WT_ROOT/fix-2976-t8-neg" t8neg
    failures="${failures}$(_t2976_assert_halt "$lost" négatif)"
    grep -qF -- 'containment=work' <<<"$T2976_LOG" || failures="${failures}négatif: containment should be work; "
    grep -qF -- '(not_found)' <<<"${RESULT:-}" || failures="${failures}négatif: RESULT should give the E2 reason; "

    _t2976_cleanup
    if [ -z "$failures" ]; then echo "PASS"; else echo "FAIL: $failures"; fi
}

# --- T9 (AC7) : la topologie mesurée, avec le retard de `main` ----------------
#
# Le cas réel est `59010336a` contre le squash `fcb5148fd` (mika#2958) : patch
# cumulé `9d6c12257..59010336a` et squash au même patch-id `402470424f…`. Sa
# branche a été supprimée, donc un clone de CI ne porte pas l'objet ; la fixture
# reproduit ce qui FAIT le cas : un commit tiers sur main touche un fichier de la
# branche avant le squash, et main réécrit encore ce fichier après. Les deux
# critères écartés par le plan (§ 1.2 et 1.3) sont épinglés : leur
# réintroduction rougit ici, motif en clair.
test_t2976_measured_topology() {
    _t2976_fixture || { echo "FAIL: fixture"; return 0; }
    local br="fix/2976/t9" neg="fix/2976/t9-neg" wt="$T2976_WT_ROOT/fix-2976-t9"

    printf '%s\n' l1 l2 l3 l4 l5 l6 l7 l8 l9 l10 l11 l12 > "$FIXTURE_CLONE/shared.txt"
    git -C "$FIXTURE_CLONE" add shared.txt >/dev/null 2>&1
    git -C "$FIXTURE_CLONE" commit -q -m "chore: shared.txt"
    git -C "$FIXTURE_CLONE" push -q origin main

    git -C "$FIXTURE_CLONE" checkout -q -b "$br"
    _t2976_commit_at "$T2976_ANTE" plan.md "plan du vol" "docs(plans): groom mika#2958"
    sed -i 's/^l2$/branche-2/' "$FIXTURE_CLONE/shared.txt"
    git -C "$FIXTURE_CLONE" add shared.txt >/dev/null 2>&1
    GIT_COMMITTER_DATE="@$((T2976_ANTE + 10)) +0000" GIT_AUTHOR_DATE="@$((T2976_ANTE + 10)) +0000" \
        git -C "$FIXTURE_CLONE" commit -q -m "feat(2958): le code"
    local tip; tip=$(git -C "$FIXTURE_CLONE" rev-parse HEAD)
    git -C "$FIXTURE_CLONE" checkout -q -b "$neg"
    _t2976_commit_at "$((T2976_ANTE + 20))" lost.txt "jamais mergé" "wip(2958): resté derrière"
    local lost; lost=$(git -C "$FIXTURE_CLONE" rev-parse HEAD)

    git -C "$FIXTURE_CLONE" checkout -q main
    # Le tiers (le rôle de `milestone_read_audit`) : un fichier de la branche,
    # et DANS le contexte de son hunk (l5 est à trois lignes de l2). C'est ce
    # qui change le patch-id du squash en `-U3` : sans cette proximité, la scène
    # ne mesurerait pas le défaut relevé par la revue du vol 2.
    sed -i 's/^l5$/tiers-5/' "$FIXTURE_CLONE/shared.txt"
    git -C "$FIXTURE_CLONE" commit -q -am "feat: un autre ticket touche shared.txt"
    local mb; mb=$(git -C "$FIXTURE_CLONE" merge-base main "$tip")
    git -C "$FIXTURE_CLONE" merge -q --squash "$br" >/dev/null 2>&1
    git -C "$FIXTURE_CLONE" commit -q -m "feat(2958): le vol (#2975)"
    local sq_u3 cum_u3
    sq_u3=$(git -C "$FIXTURE_CLONE" show HEAD | git -C "$FIXTURE_CLONE" patch-id --stable | awk '{print $1}')
    cum_u3=$(git -C "$FIXTURE_CLONE" diff "$mb" "$tip" | git -C "$FIXTURE_CLONE" patch-id --stable | awk '{print $1}')
    # main avance encore sur les lignes de la branche (le rôle du conflit de
    # `merge-tree` mesuré au § 1.3).
    sed -i 's/^branche-2$/main-2-reecrit/' "$FIXTURE_CLONE/shared.txt"
    git -C "$FIXTURE_CLONE" commit -q -am "refactor: main réécrit la ligne"
    git -C "$FIXTURE_CLONE" push -q origin main
    git -C "$FIXTURE_CLONE" worktree add -q "$wt" "$br" >/dev/null 2>&1
    _t2976_gh_merged

    local failures=""
    # La scène : avec le contexte, le patch cumulé et le squash DIFFÈRENT. C'est
    # ce qui rend ce cas plus dur que T8, et ce qui oblige E2 à travailler en -U0.
    [ -n "$sq_u3" ] && [ "$sq_u3" != "$cum_u3" ] \
        || failures="${failures}scène: the -U3 patch-ids should differ (squash=$sq_u3 cumul=$cum_u3); "
    # Critère écarté n°1 : le diff restreint aux fichiers n'est pas vide ici.
    [ -n "$(git -C "$FIXTURE_CLONE" diff origin/main "$tip" -- shared.txt plan.md)" ] \
        || failures="${failures}scène: the restricted diff should be non-empty (§ 1.2); "
    # Critère écarté n°2 : merge-tree ne rend pas l'arbre de origin/main.
    local mt; mt=$(git -C "$FIXTURE_CLONE" merge-tree --write-tree origin/main "$tip" 2>/dev/null | head -1 || true)
    [ "$mt" != "$(git -C "$FIXTURE_CLONE" rev-parse 'origin/main^{tree}')" ] \
        || failures="${failures}scène: merge-tree should not yield origin/main's tree (§ 1.3); "

    _t2976_run_gate "$br" "$wt" t9
    failures="${failures}$(_t2976_assert_reset "$br" "$wt" positif)"
    grep -qF -- 'containment=cumulative' <<<"$T2976_LOG" || failures="${failures}positif: containment should be cumulative, log: $T2976_LOG; "

    _t2976_run_gate "$neg" "$T2976_WT_ROOT/fix-2976-t9-neg" t9neg
    failures="${failures}$(_t2976_assert_halt "$lost" négatif)"

    _t2976_cleanup
    if [ -z "$failures" ]; then echo "PASS"; else echo "FAIL: $failures"; fi
}

# --- T10 (non-mesure) : la fenêtre dépassée ne vaut pas absorption ------------
#
# La scène positive de T8, plafond à 0 : `window_too_large`. Sépare, pour le
# relevé d'AC4, « du travail réel » (`work`) de « on n'a pas su » (`unmeasured`).
# C'est aussi l'anti-vacuité de T8 : un plafond non lu ferait passer ce cas en
# `cumulative`. Contrôle négatif : le même cas, plafond par défaut, se réinitialise.
test_t2976_window_unmeasured() {
    _t2976_fixture || { echo "FAIL: fixture"; return 0; }
    local br="fix/2976/t10" wt="$T2976_WT_ROOT/fix-2976-t10"

    git -C "$FIXTURE_CLONE" checkout -q -b "$br"
    _t2976_commit_at "$T2976_ANTE" plan.md "plan du vol 1" "docs(plans): groom mika#2976"
    _t2976_commit_at "$((T2976_ANTE + 10))" code.txt "le code du vol 1" "fix(2976): le code du vol 1"
    git -C "$FIXTURE_CLONE" checkout -q main
    git -C "$FIXTURE_CLONE" merge -q --squash "$br" >/dev/null 2>&1
    git -C "$FIXTURE_CLONE" commit -q -m "fix(2976): le vol 1 (#2985)"
    git -C "$FIXTURE_CLONE" push -q origin main
    git -C "$FIXTURE_CLONE" worktree add -q "$wt" "$br" >/dev/null 2>&1
    _t2976_gh_merged

    local failures="" head_sha
    head_sha=$(git -C "$FIXTURE_CLONE" rev-parse "$br")
    local _BRANCH_REUSE_WINDOW_MAX=0
    _t2976_run_gate "$br" "$wt" t10
    failures="${failures}$(_t2976_assert_halt "$head_sha" plafond)"
    grep -qF -- 'containment=unmeasured' <<<"$T2976_LOG" || failures="${failures}plafond: containment should be unmeasured, log: $T2976_LOG; "
    grep -qF -- '(window_too_large)' <<<"${RESULT:-}" || failures="${failures}plafond: RESULT should name window_too_large; "
    [ -d "$wt" ] || failures="${failures}plafond: worktree should be untouched; "

    _BRANCH_REUSE_WINDOW_MAX=1000
    _t2976_run_gate "$br" "$wt" t10neg
    failures="${failures}$(_t2976_assert_reset "$br" "$wt" défaut)"

    _t2976_cleanup
    if [ -z "$failures" ]; then echo "PASS"; else echo "FAIL: $failures"; fi
}

# --- T11 (AC8) : le plan du groom courant laisse partir dev-pilot -------------
#
# Le cas mesuré sur ce ticket : la branche recréée depuis `main` après le merge
# de #2985 ne porte que le plan `0c9203aaf`, daté après le merge, et dev-pilot
# `0be4647a` s'est arrêté dessus. Le plan est le vol COURANT : `live`, rien ne
# bouge — surtout pas une réinitialisation, qui détruirait le plan. Négatif : la
# même branche portant en plus un commit d'avant le merge, absent de `main`.
test_t2976_current_flight() {
    _t2976_fixture || { echo "FAIL: fixture"; return 0; }
    local old="fix/2976/t11-vol1" br="fix/2976/t11" neg="fix/2976/t11-neg"
    local wt="$T2976_WT_ROOT/fix-2976-t11"

    git -C "$FIXTURE_CLONE" checkout -q -b "$old"
    _t2976_commit_at "$T2976_ANTE" plan.md "plan du vol 1" "docs(plans): groom mika#2976"
    _t2976_commit_at "$((T2976_ANTE + 10))" code.txt "le code du vol 1" "fix(2976): le vol 1"
    git -C "$FIXTURE_CLONE" checkout -q main
    git -C "$FIXTURE_CLONE" merge -q --squash "$old" >/dev/null 2>&1
    git -C "$FIXTURE_CLONE" commit -q -m "fix(2976): le vol 1 (#2985)"
    git -C "$FIXTURE_CLONE" push -q origin main

    # Le re-groom : branche recréée depuis origin/main, un seul commit de plan,
    # poussé. Le contrôle négatif part du même point.
    git -C "$FIXTURE_CLONE" checkout -q -b "$br" origin/main
    _t2976_commit_at "$T2976_POST" plan2.md "plan du vol 2" "docs(plans): groom mika#2976 vol 2"
    git -C "$FIXTURE_CLONE" push -q origin "$br"
    git -C "$FIXTURE_CLONE" checkout -q -b "$neg" origin/main
    _t2976_commit_at "$((T2976_ANTE + 20))" lost.txt "jamais mergé" "wip(2976): resté derrière"
    local lost; lost=$(git -C "$FIXTURE_CLONE" rev-parse HEAD)
    _t2976_commit_at "$T2976_POST" plan2.md "plan du vol 2" "docs(plans): groom mika#2976 vol 2"
    local neg_plan; neg_plan=$(git -C "$FIXTURE_CLONE" rev-parse HEAD)
    git -C "$FIXTURE_CLONE" checkout -q main
    git -C "$FIXTURE_CLONE" worktree add -q "$wt" "$br" >/dev/null 2>&1
    _t2976_gh_merged

    local failures=""
    _t2976_run_gate "$br" "$wt" t11
    grep -qF -- 'verdict=live' <<<"$T2976_LOG" || failures="${failures}positif: verdict should be live, log: $T2976_LOG; "
    grep -qF -- 'action=reuse' <<<"$T2976_LOG" || failures="${failures}positif: action should be reuse; "
    grep -qF -- 'current=1' <<<"$T2976_LOG" || failures="${failures}positif: current should be 1; "
    [ "$T2976_BEFORE" = "$T2976_AFTER" ] || failures="${failures}positif: refs moved ($T2976_BEFORE -> $T2976_AFTER); "
    [ "${BRANCH_SPENT:-x}" = "0" ] || failures="${failures}positif: BRANCH_SPENT should stay 0; "
    [ "$T2976_RC" = "0" ] || failures="${failures}positif: gate should not halt (rc=$T2976_RC); "
    [ -d "$wt" ] || failures="${failures}positif: worktree should be intact; "

    _t2976_run_gate "$neg" "$T2976_WT_ROOT/fix-2976-t11-neg" t11neg
    failures="${failures}$(_t2976_assert_halt "$lost" négatif)"
    grep -qF -- 'current=1' <<<"$T2976_LOG" || failures="${failures}négatif: current should still count the plan; "
    # Le plan du vol courant n'est PAS désigné comme travail en péril.
    if grep -qF -- "$neg_plan" <<<"${RESULT:-}"; then
        failures="${failures}négatif: the current-flight plan must not be named as unmerged; "
    fi

    _t2976_cleanup
    if [ -z "$failures" ]; then echo "PASS"; else echo "FAIL: $failures"; fi
}

# --- T12 (AC9) : une ref de suivi périmée ne fait pas buter la porte ----------
#
# Un `git fetch` sans `--prune` ne retire jamais `refs/remotes/origin/<b>` : la
# branche supprimée sur origin, la ref reste sur l'ancienne tête. Ici elle porte
# même un travail absent de `main` — le pire cas — et la porte ne doit pas la
# lire, puisque le distant répond que la branche n'existe plus. Négatif : la
# même scène, branche VIVANTE sur origin, s'arrête.
test_t2976_stale_tracking_ref() {
    _t2976_fixture || { echo "FAIL: fixture"; return 0; }
    local br="fix/2976/t12" neg="fix/2976/t12-neg"

    git -C "$FIXTURE_CLONE" checkout -q -b "$br"
    _t2976_commit_at "$T2976_ANTE" stale.txt "vieille tête" "wip(2976): vieille tête"
    local stale_sha; stale_sha=$(git -C "$FIXTURE_CLONE" rev-parse HEAD)
    git -C "$FIXTURE_CLONE" push -q origin "$br"
    git -C "$FIXTURE_CLONE" branch -q "$neg"
    git -C "$FIXTURE_CLONE" push -q origin "$neg"
    git -C "$FIXTURE_CLONE" checkout -q main
    # Suppression sur origin, puis la ref de suivi remise là où un fetch sans
    # --prune l'aurait laissée. Les refs locales partent par update-ref.
    git -C "$FIXTURE_CLONE" push -q origin --delete "$br" >/dev/null 2>&1
    git -C "$FIXTURE_CLONE" update-ref "refs/remotes/origin/$br" "$stale_sha"
    git -C "$FIXTURE_CLONE" update-ref -d "refs/heads/$br"
    git -C "$FIXTURE_CLONE" update-ref -d "refs/heads/$neg"
    _t2976_gh_merged

    local failures=""
    [ -z "$(git -C "$FIXTURE_CLONE" ls-remote origin "refs/heads/$br")" ] \
        || failures="${failures}scène: the branch should be gone from origin; "
    _t2976_run_gate "$br" "$T2976_WT_ROOT/fix-2976-t12" t12
    grep -qF -- "stale=refs/remotes/origin/$br" <<<"$T2976_LOG" || failures="${failures}positif: stale should name the tracking ref, log: $T2976_LOG; "
    grep -qF -- 'verdict=unmerged_work' <<<"$T2976_LOG" && failures="${failures}positif: a stale ref must not halt the gate; "
    grep -qF -- 'tips=none' <<<"$T2976_LOG" || failures="${failures}positif: the stale ref should not be read; "
    [ "$T2976_RC" = "0" ] || failures="${failures}positif: gate should not halt (rc=$T2976_RC); "
    [ "$T2976_BEFORE" = "$T2976_AFTER" ] || failures="${failures}positif: refs moved ($T2976_BEFORE -> $T2976_AFTER); "

    _t2976_run_gate "$neg" "$T2976_WT_ROOT/fix-2976-t12-neg" t12neg
    failures="${failures}$(_t2976_assert_halt "$stale_sha" négatif)"
    grep -qF -- "tips=refs/remotes/origin/$neg" <<<"$T2976_LOG" || failures="${failures}négatif: the live tracking ref should be read; "
    grep -qF -- 'stale=none' <<<"$T2976_LOG" || failures="${failures}négatif: stale should be none; "

    _t2976_cleanup
    if [ -z "$failures" ]; then echo "PASS"; else echo "FAIL: $failures"; fi
}

# Scans de bonne foi (plan § 6) : E2 a son instrument, la ligne porte ses champs,
# le plafond se lit dans sa constante nommée.
T2976_E2_FUNC=$(sed -n '/^_branch_cumulative_absorbed()/,/^}/p' "$DISPATCH_LIB")
assert_contains "mika#2976 vol 2: E2 compare par patch-id --stable" 'patch-id --stable' "$T2976_E2_FUNC"
assert_contains "mika#2976 vol 2: E2 balaie --no-merges" '--no-merges' "$T2976_E2_FUNC"
assert_contains "mika#2976 vol 2: E2 lit le plafond dans sa constante" '_BRANCH_REUSE_WINDOW_MAX' "$T2976_E2_FUNC"
assert_not_contains "mika#2976 vol 2: aucun littéral 1000 dans le corps d'E2" '1000' "$T2976_E2_FUNC"
assert_contains "mika#2976 vol 2: la ligne porte containment=" 'containment=${_BRANCH_REUSE_CONTAINMENT' "$T2976_GATE_FUNC"
assert_contains "mika#2976 vol 2: la ligne porte current=" 'current=${_BRANCH_REUSE_CURRENT' "$T2976_GATE_FUNC"
assert_contains "mika#2976 vol 2: la ligne porte stale=" 'stale=${_BRANCH_REUSE_STALE' "$T2976_GATE_FUNC"

for _t2976_case in \
    "T1 (AC2a) branche locale d'un vol mergé: reset sur origin/main, worktree retiré|test_t2976_local_spent" \
    "T2 (AC2b) branche sur origin d'un vol mergé: reset local, ref distante intacte|test_t2976_remote_spent" \
    "T3 (AC2c) contrôle négatif — PR ouverte: verdict=live, rien ne bouge|test_t2976_open_pr_live" \
    "T4 (AC2c bis) contrôle négatif — aucune PR: verdict=live, rien ne bouge|test_t2976_no_pr_live" \
    "T5 (AC3) patch absent de main: halte sur BRANCH_HAS_UNMERGED_WORK|test_t2976_unmerged_work_halts" \
    "T6 non-mesure — gh muet: verdict=undetermined, rien ne bouge|test_t2976_undetermined" \
    "T7 un commit squashé: spent/per_commit ; négatif: commit antérieur absent, halte|test_t2976_single_squash" \
    "T8 (AC6) plan + code squashés en un: spent/cumulative/reset ; négatif: halte|test_t2976_multi_squash" \
    "T9 (AC7) topologie mesurée, critères écartés épinglés: spent/cumulative ; négatif: halte|test_t2976_measured_topology" \
    "T10 non-mesure — fenêtre dépassée: unmeasured, halte ; négatif: plafond par défaut, reset|test_t2976_window_unmeasured" \
    "T11 (AC8) plan postérieur au merge: live/reuse ; négatif: commit antérieur absent, halte|test_t2976_current_flight" \
    "T12 (AC9) ref de suivi périmée non lue ; négatif: ref vivante, halte|test_t2976_stale_tracking_ref"; do
    _t2976_label="${_t2976_case%%|*}"
    _t2976_fn="${_t2976_case##*|}"
    _t2976_out=$("$_t2976_fn" 2>/dev/null || echo "FAIL: harness aborted")
    if [ "$_t2976_out" = "PASS" ]; then
        PASS=$((PASS + 1)); echo "  ✓ mika#2976 $_t2976_label"
    else
        FAIL=$((FAIL + 1)); echo "  ✗ mika#2976 $_t2976_label: $_t2976_out"
    fi
done

# --- Summary ---

echo ""
echo "========================================"
echo "Results: $PASS passed, $FAIL failed, SKIPPED: $SKIPPED"
echo "========================================"

if [ "$FAIL" -gt 0 ]; then
    exit 1
fi
exit 0
