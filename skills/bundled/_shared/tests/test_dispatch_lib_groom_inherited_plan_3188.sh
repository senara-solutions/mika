#!/bin/bash
# mika#3188, vol 2 — un plan hérité de `main` n'est pas le produit de ce groom :
# le post-vol et la boucle de groom, sur de vraies fixtures (AC2, AC3).
#
# Le vol 1 (#3192, `9dfd2df0`) a posé `_plan_is_inherited_unchanged`,
# `_fip_discard_if_inherited` aux trois paliers de `_find_issue_plan` et
# l'armement au seul bras `dev-groom` de `dispatch_claude_pilot`. Il l'a mesuré
# sur `_find_issue_plan` seule (`tests/test_find_issue_plan.sh`). Ce fichier
# mesure ce que le défaut produisait EN AVAL : le `RESULT` du post-vol, et la
# boucle de groom qui certifiait GROOMED un groom n'ayant rien produit.
#
# Gabarit : `tests/test_dispatch_lib_launch_gate_3121.sh`. Chaque cas monte un
# couple bare + clone local, y fabrique la forme exacte à mesurer, puis appelle
# la fonction de PRODUCTION.
#
# ─────────────────────────────────────────────────────────────────────────────
# DEUX RÈGLES DE FORME, héritées de mika#3121 et de mika#2038, et toutes deux
# payées par un test qui mesurait le vide :
#
#   (a) Les globales sont posées DIRECTEMENT, jamais en préfixe `VAR=val func`.
#       Un préfixe d'affectation fait une variable d'environnement d'appel, que
#       le corps ne lit pas — et il ne ramène pas au-dehors ce que la fonction
#       a posé.
#   (b) Le relevé part dans un FICHIER, jamais par `$( )` autour de l'appel.
#       Une substitution de commande fait tourner l'appel dans un sous-shell :
#       le `RESULT` et les registres `FIND_ISSUE_PLAN_*` qu'il pose meurent
#       avec lui. C'est précisément la raison pour laquelle `PLAN_REFUTED_NOTE`
#       était inerte depuis mika#2038, et pourquoi le vol 1 a ajouté
#       `FIND_ISSUE_PLAN_PATH`. Les mesures de ce fichier sortent donc par des
#       fichiers de la fixture, écrits dans le MÊME shell que l'appel.
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail
_SUITE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-dispatch-lib-suite.sh
source "$_SUITE_DIR/lib-dispatch-lib-suite.sh"
# shellcheck source=lib-dispatch-lib-shared-probes-fixtures.sh
source "$_SUITE_DIR/lib-dispatch-lib-shared-probes-fixtures.sh"
# shellcheck source=lib-dispatch-lib-groom-gate-fixtures.sh
source "$_SUITE_DIR/lib-dispatch-lib-groom-gate-fixtures.sh"

echo ""
echo "Test mika#3188: un plan hérité de main n'est pas le produit de ce groom (post-vol, boucle)"
echo "------------------------------------------------------------------------------------------"

# La fixture est celle de la porte de grooming : `$FOREIGN_PLAN_REL` sur `main`,
# et au-dessus une branche qui n'ajoute que du code. C'est mot pour mot la forme
# du 2026-11-28 sur mika#3178 — le plan d'un vol précédent, hérité sans
# changement, et un groom qui n'écrit rien.
#
# Le numéro de ticket est celui que l'en-tête du plan revendique
# (`issue: senara-solutions/mika#1887`), donc le candidat n'est RÉFUTÉ par aucun
# palier : il est retenu par le palier 3 (référence large dans les 50 premières
# lignes) et c'est bien le filtre d'héritage, et lui seul, qui l'écarte. Un
# numéro que l'en-tête ne revendique pas aurait fait verdir ces cas par
# réfutation, c'est-à-dire pour rien.
T3188_ISSUE=1887
T3188_BRANCH='feat/1887/research-peer-b'

# --- Le relevé du post-vol -----------------------------------------------------
#
# `$1` = armed | disarmed  — `FIND_ISSUE_PLAN_REQUIRE_PRODUCED`, l'unique
#        interrupteur du vol 1. Chaque cas lance les DEUX, parce qu'un cas qui
#        ne mesure que la position armée ne distingue pas « le filtre décide »
#        de « la fixture rend ce verdict de toute façon ».
# `$2` = first | second — laquelle des deux chaînes de classe C est ouverte. La
#        première (`:8737`) exige `PRE_RUN_HEAD` et `REPO` ; la seconde
#        (`:8964`) n'en dépend pas. Les deux portent la garde `[ -z
#        "$VALID_PLAN" ]`, donc les deux étaient sautées par le défaut.
# `$3` = deny | nodeny — un `[policy:deny] … (terminal)` dans le `.stderr` du
#        pilote, ou rien. Les deux chaînes sont des `if/elif` : la branche de
#        classe C et les trois branches qui portent `${PLAN_INHERITED_NOTE}`
#        sont MUTUELLEMENT EXCLUSIVES. Le refus terminal et la note se mesurent
#        donc sur deux lancements de la même fixture, jamais dans un seul
#        `RESULT`.
#
# L'ardoise du pilote vit sous `$FIXTURE_BARE`, hors du worktree du clone, et
# c'est structurel : sous `$FIXTURE_CLONE` elle le salirait, et
# `_rescue_dirty_worktree` (`:8802`, atteint dès que la première chaîne est
# ouverte) la commiterait — la prémisse « HEAD inchangé » du cas tomberait avec.
_t3188_run_post_flight() {
    local arming="$1" chain="$2" deny="$3"
    local probe="$FIXTURE_BARE/t3188-probe"
    local logs="$probe/pilot-logs" out="$probe/out"
    rm -rf "$probe" 2>/dev/null || true
    mkdir -p "$logs" "$out"
    if [ "$deny" = "deny" ]; then
        # La forme documentée à `dispatch-lib.sh:8569` : le `[rule-id]` est le
        # dernier jeton ENTRE CROCHETS, le marqueur de létalité le suit.
        printf '%s\n' '[policy:deny] Bash: curl -sS https://crates.io/api/v1/crates/rand [tier1-egress] (terminal)' \
            > "$logs/t3188.stderr"
    fi
    # Aucun `.log` n'est écrit : `CE_PLAN_INVOKED` vaut alors "unknown", ce qui
    # est la forme mesurée des deux sessions du 2026-11-28 (ni l'une ni l'autre
    # n'a créé son fichier de log).
    (
        # `exec 9>` : `_normalize_committed_rust` et `_rescue_dirty_worktree`
        # écrivent sur le descripteur 9, que `_run_claude_pilot` ouvre en
        # production. Sans lui le post-vol meurt en « Bad file descriptor » dès
        # que la première chaîne est ouverte.
        exec 9>>"$out/postflight.log"

        SKILL="dev-groom"
        WORKTREE_DIR="$FIXTURE_CLONE"
        ISSUE_NUM="$T3188_ISSUE"
        REPO="mika"
        # `BRANCH` vide ferme l'unique `gh pr list` du post-vol (`_pr_list_url`,
        # `:3296`) : sans elle la suite sortirait sur le réseau. Le seul effet
        # est le motif `branch_unset` de `_classify_no_pr_reason` (`:3280`).
        BRANCH=""
        LOG_ID="t3188"
        SESSION_ID="t3188"
        PILOT_LOG_DIR="$logs"
        PILOT_EXIT=1
        STATUS="failed"
        RESCUED_DIRTY_WORKTREE=0
        PR_URL=""
        RESULT="claude-pilot completed (status: failed)."
        if [ "$chain" = "first" ]; then
            PRE_RUN_HEAD=$(git -C "$FIXTURE_CLONE" rev-parse HEAD)
            POST_RUN_HEAD="$PRE_RUN_HEAD"
        else
            PRE_RUN_HEAD=""
            POST_RUN_HEAD=""
        fi
        if [ "$arming" = "armed" ]; then
            FIND_ISSUE_PLAN_REQUIRE_PRODUCED=1
        else
            FIND_ISSUE_PLAN_REQUIRE_PRODUCED=""
        fi

        local rc=0
        _post_flight_recovery 2>>"$out/postflight.log" || rc=$?
        printf '%s' "$RESULT" > "$out/result"
        printf '%s' "${VALID_PLAN:-}" > "$out/valid_plan"
        printf '%s' "${FIND_ISSUE_PLAN_INHERITED:-}" > "$out/inherited"
        printf '%s' "$rc" > "$out/rc"
    )
    T3188_RESULT=$(cat "$out/result")
    T3188_VALID_PLAN=$(cat "$out/valid_plan")
    T3188_INHERITED=$(cat "$out/inherited")
    T3188_CENSUS=$(cat "$out/postflight.log")
}

# --- Cas 1 (AC2) : la seconde chaîne de classe C, celle du défaut ------------
#
# `dispatch-lib.sh:8964`. C'est la branche qui a produit le ticket : avec un
# `VALID_PLAN` non vide elle était sautée, et le `RESULT` disait « the plan …
# is already committed. Architect pass will determine outcome » — le refus qui
# avait tué la session n'était pas nommé.
test_3188_classe_c_sur_la_seconde_chaine() {
    _fixture_setup
    _assert_fixture_is_local || return 1
    _fixture_foreign_plan_on_main "$FOREIGN_PLAN_REL" "$T3188_ISSUE" "$T3188_BRANCH"

    _t3188_run_post_flight armed second deny
    local armed_result="$T3188_RESULT" armed_plan="$T3188_VALID_PLAN"
    local armed_inherited="$T3188_INHERITED" armed_census="$T3188_CENSUS"

    # Même fixture, même armement, SANS refus : la branche de classe C ne tire
    # plus et c'est la branche `_find_issue_plan returned empty` qui prend, avec
    # `${PLAN_INHERITED_NOTE}` dedans. Les deux ne peuvent pas cohabiter dans un
    # `RESULT` — un `if/elif` n'a qu'une branche vraie.
    _t3188_run_post_flight armed second nodeny
    local note_result="$T3188_RESULT"

    # ANTI-VACUITÉ : le même montage, filtre DÉSARMÉ. Le palier 3 rend le plan
    # hérité, `VALID_PLAN` est non vide, la classe C est sautée et la cascade
    # d'issue (`:9082`) certifie `PLAN_COMMITTED` sur un plan que ce groom n'a
    # pas écrit. C'est le défaut, reproduit dans le même fichier que son
    # correctif.
    _t3188_run_post_flight disarmed second deny
    local off_result="$T3188_RESULT" off_plan="$T3188_VALID_PLAN"

    _fixture_cleanup

    local classe_c='PIPELINE FAILURE: dev-groom session halted by claude-pilot policy deny — not LLM drift'

    if ! grep -qF -- "$classe_c" <<<"$armed_result"; then
        echo "FAIL: armé, refus terminal — le texte de classe C manque; got: $armed_result"
    elif ! grep -qF -- 'Halt event:' <<<"$armed_result"; then
        echo "FAIL: la classe C ne porte pas l'événement de halte; got: $armed_result"
    elif ! grep -qF -- 'tier1-egress' <<<"$armed_result"; then
        echo "FAIL: l'événement de halte ne porte pas le [rule-id] lu dans le .stderr; got: $armed_result"
    elif ! grep -qF -- 'Outcome: PIPELINE_INCOMPLETE — manual recovery needed.' <<<"$armed_result"; then
        echo "FAIL: la cascade d'issue ne classe pas la session en PIPELINE_INCOMPLETE; got: $armed_result"
    elif grep -qF -- 'is already committed' <<<"$armed_result"; then
        echo "FAIL: le RESULT dit encore « already committed » — c'est le texte du défaut; got: $armed_result"
    elif [ -n "$armed_plan" ]; then
        echo "FAIL: VALID_PLAN devait rester vide, got: $armed_plan"
    elif [ "$armed_inherited" != "${FOREIGN_PLAN_REL##*/}" ]; then
        echo "FAIL: le registre FIND_ISSUE_PLAN_INHERITED ne nomme pas le plan écarté, got: '$armed_inherited'"
    elif ! grep -qF -- 'identical to its version on origin/main' <<<"$armed_census"; then
        echo "FAIL: le relevé ne dit pas pourquoi le candidat a été écarté; got: $armed_census"
    elif ! grep -qF -- 'PIPELINE FAILURE: dev-groom: _find_issue_plan returned empty' <<<"$note_result"; then
        echo "FAIL: armé sans refus — la branche d'échec de découverte ne prend pas; got: $note_result"
    elif ! grep -qF -- 'it is identical to its version on origin/main, so it is not the product of this groom' <<<"$note_result"; then
        echo "FAIL: PLAN_INHERITED_NOTE absente du RESULT — la note du vol 1 est inerte; got: $note_result"
    elif grep -qF -- "$classe_c" <<<"$off_result"; then
        echo "FAIL (anti-vacuité): désarmé, la classe C tire quand même — le filtre ne décide rien"
    elif ! grep -qF -- "Outcome: PLAN_COMMITTED — " <<<"$off_result"; then
        echo "FAIL (anti-vacuité): désarmé, la cascade ne certifie plus PLAN_COMMITTED — la fixture ne reproduit plus le défaut; got: $off_result"
    elif [ -z "$off_plan" ]; then
        echo "FAIL (anti-vacuité): désarmé, VALID_PLAN est vide — le plan hérité n'est plus trouvé du tout"
    else
        echo "PASS"
    fi
}

# --- Cas 2 (AC2) : la première chaîne, celle de « HEAD unchanged » -----------
#
# `dispatch-lib.sh:8746`. Elle n'est ouverte que si `PRE_RUN_HEAD` et `REPO`
# sont posés et que HEAD n'a pas bougé — la forme du groom de 14:04Z, qui a
# rendu `HEAD unchanged` après un refus terminal. Même garde `[ -z
# "$VALID_PLAN" ]`, même issue, autre site : le corriger à un seul des deux
# aurait laissé la moitié du défaut.
test_3188_classe_c_sur_la_premiere_chaine() {
    _fixture_setup
    _assert_fixture_is_local || return 1
    _fixture_foreign_plan_on_main "$FOREIGN_PLAN_REL" "$T3188_ISSUE" "$T3188_BRANCH"

    _t3188_run_post_flight armed first deny
    local armed_result="$T3188_RESULT"

    # ANTI-VACUITÉ, et c'est ici que vit l'assertion `is already committed` :
    # le texte ne peut naître QUE dans cette chaîne (`:8771`), à l'intérieur du
    # bloc que `PRE_RUN_HEAD` ouvre.
    _t3188_run_post_flight disarmed first deny
    local off_result="$T3188_RESULT"

    _fixture_cleanup

    local classe_c='PIPELINE FAILURE: claude-pilot session halted by policy deny — not generic exit'

    if ! grep -qF -- "$classe_c" <<<"$armed_result"; then
        echo "FAIL: armé, HEAD inchangé + refus terminal — le texte de classe C de la première chaîne manque; got: $armed_result"
    elif grep -qF -- 'is already committed' <<<"$armed_result"; then
        echo "FAIL: le RESULT dit encore « already committed »; got: $armed_result"
    elif ! grep -qF -- 'Outcome: PIPELINE_INCOMPLETE — manual recovery needed.' <<<"$armed_result"; then
        echo "FAIL: la cascade d'issue ne classe pas la session en PIPELINE_INCOMPLETE; got: $armed_result"
    elif grep -qF -- "$classe_c" <<<"$off_result"; then
        echo "FAIL (anti-vacuité): désarmé, la classe C tire quand même sur la première chaîne"
    elif ! grep -qF -- 'is already committed' <<<"$off_result"; then
        echo "FAIL (anti-vacuité): désarmé, le RESULT ne dit plus « already committed » — la fixture ne reproduit plus le défaut; got: $off_result"
    else
        echo "PASS"
    fi
}

# --- Cas 3 (AC3, première moitié) : la boucle sort à sa garde d'entrée -------
#
# « Aucune passe d'architecte ni aucun callout GROOMED ne part sur un plan que
# ce groom n'a ni écrit ni modifié. » La preuve ne se fait pas sur le texte du
# `RESULT` mais sur deux ABSENCES, et ces absences se mesurent par des fichiers
# témoins que des souches posent.
#
# `_iterate_groom_loop` appelle `_find_issue_plan` à sa garde d'entrée
# (`:12343`) ; le premier `_arch_ask_with_retry` est à `:12368`, donc APRÈS. La
# boucle n'atteint jamais `_parse_disposition`, et ce cas ne dépend donc pas du
# binaire `mika` — contrairement aux sondes voisines qui conduisent la boucle
# jusqu'à sa seconde passe.
test_3188_la_boucle_sort_a_sa_garde() {
    _fixture_setup
    _assert_fixture_is_local || return 1
    _fixture_foreign_plan_on_main "$FOREIGN_PLAN_REL" "$T3188_ISSUE" "$T3188_BRANCH"

    local probe="$FIXTURE_BARE/t3188-loop"
    mkdir -p "$probe/armed" "$probe/disarmed"

    _t3188_loop_probe() {
        local arming="$1" tmp="$2"
        (
            # Les deux souches sont des TÉMOINS : elles ne simulent rien, elles
            # consignent qu'on les a atteintes. `_arch_ask_with_retry` rend 1,
            # ce qui fait sortir la boucle immédiatement après — la suite du
            # corps passerait par `_parse_disposition`, donc par le binaire
            # `mika`, et ce cas n'a rien à y mesurer.
            _arch_ask_with_retry() { : > "$tmp/arch-called"; return 1; }
            _write_canonical_callout() { : > "$tmp/callout-written"; return 0; }

            WORKTREE_DIR="$FIXTURE_CLONE"
            ISSUE_NUM="$T3188_ISSUE"
            REPO="mika"
            BRANCH="$T3188_BRANCH"
            RESULT=""
            if [ "$arming" = "armed" ]; then
                FIND_ISSUE_PLAN_REQUIRE_PRODUCED=1
            else
                FIND_ISSUE_PLAN_REQUIRE_PRODUCED=""
            fi

            local rc=0
            _iterate_groom_loop >/dev/null 2>"$tmp/err" || rc=$?
            printf '%s' "$rc" > "$tmp/rc"
        )
    }

    _t3188_loop_probe armed "$probe/armed"
    # ANTI-VACUITÉ : désarmée, la garde laisse passer le plan hérité et la
    # boucle appelle l'architecte. Sans ce lancement, « arch-called absent » ne
    # distingue pas « la garde a tenu » de « la souche n'est jamais câblée ».
    _t3188_loop_probe disarmed "$probe/disarmed"

    local armed_rc armed_err
    armed_rc=$(cat "$probe/armed/rc")
    armed_err=$(cat "$probe/armed/err")
    local arch_armed=no callout_armed=no arch_off=no
    [ -e "$probe/armed/arch-called" ] && arch_armed=yes
    [ -e "$probe/armed/callout-written" ] && callout_armed=yes
    [ -e "$probe/disarmed/arch-called" ] && arch_off=yes

    _fixture_cleanup

    if [ "$armed_rc" = "0" ]; then
        echo "FAIL: la boucle a convergé sur un plan hérité (rc=0)"
    elif [ "$arch_armed" = "yes" ]; then
        echo "FAIL: une passe d'architecte est partie sur un plan que ce groom n'a pas écrit"
    elif [ "$callout_armed" = "yes" ]; then
        echo "FAIL: un callout canonique a été écrit sur un plan hérité"
    elif ! grep -qF -- 'no issue-scoped plan file' <<<"$armed_err"; then
        echo "FAIL: la boucle n'a pas sorti à sa garde d'entrée — le motif n'est pas celui du plan absent; got: $armed_err"
    elif [ "$arch_off" != "yes" ]; then
        echo "FAIL (anti-vacuité): désarmée, la boucle n'appelle toujours pas l'architecte — la souche ne mesure rien"
    else
        echo "PASS"
    fi
}

# --- Cas 4 (AC3, seconde moitié, KTD1) : décrire n'est pas décider ----------
#
# `_plan_provenance` DÉCRIT la provenance ; elle ne décide rien. Le filtre
# d'héritage appartient au PRODUCTEUR du callout, jamais à la porte de
# grooming, qui garde sa question et son fail-open. Ce cas tient les deux moitiés
# du contrat dans le MÊME shell, sous le MÊME armement : la provenance dit
# « hérité », et c'est le producteur — et lui seul — qui en tire un refus.
#
# Entièrement en git : aucun appel au binaire `mika` (c'est le cas 5 qui le
# demande). La ref de porte est amorcée comme `_committed_plan_on_branch`
# l'amorce, exactement comme le fait déjà le cas 10 des fixtures partagées.
test_3188_provenance_decrit_le_producteur_decide() {
    _fixture_setup
    _assert_fixture_is_local || return 1
    _fixture_foreign_plan_on_main "$FOREIGN_PLAN_REL" "$T3188_ISSUE" "$T3188_BRANCH"

    local probe="$FIXTURE_BARE/t3188-ktd1"
    mkdir -p "$probe"

    git -C "$FIXTURE_CLONE" fetch --quiet --force origin \
        "refs/heads/${T3188_BRANCH}:refs/dispatch-gate/${T3188_BRANCH}" 2>/dev/null

    (
        WORKTREE_DIR="$FIXTURE_CLONE"
        ISSUE_NUM="$T3188_ISSUE"
        REPO="mika"
        FIND_ISSUE_PLAN_REQUIRE_PRODUCED=1

        _plan_provenance "$FIXTURE_CLONE" "$T3188_BRANCH" "$FOREIGN_PLAN_REL" \
            > "$probe/provenance"

        local rc=0
        _find_issue_plan > "$probe/fip-out" 2>"$probe/fip-err" || rc=$?
        printf '%s' "$rc" > "$probe/fip-rc"
        printf '%s' "${FIND_ISSUE_PLAN_INHERITED:-}" > "$probe/inherited"
    )
    # ANTI-VACUITÉ : même fixture, même shell d'appel, filtre DÉSARMÉ. Le
    # producteur retrouve le plan hérité — donc le refus ci-dessus vient de
    # l'armement, pas de la fixture.
    (
        WORKTREE_DIR="$FIXTURE_CLONE"
        ISSUE_NUM="$T3188_ISSUE"
        REPO="mika"
        FIND_ISSUE_PLAN_REQUIRE_PRODUCED=""

        local rc=0
        _find_issue_plan > "$probe/off-out" 2>/dev/null || rc=$?
        printf '%s' "$rc" > "$probe/off-rc"
    )

    local provenance fip_rc fip_out inherited off_rc off_out
    provenance=$(cat "$probe/provenance")
    fip_rc=$(cat "$probe/fip-rc")
    fip_out=$(cat "$probe/fip-out")
    inherited=$(cat "$probe/inherited")
    off_rc=$(cat "$probe/off-rc")
    off_out=$(cat "$probe/off-out")

    _fixture_cleanup

    if [ "$provenance" != "inherited unchanged from main, not committed on this branch" ]; then
        echo "FAIL: _plan_provenance ne décrit plus l'héritage, got: '$provenance'"
    elif [ "$fip_rc" = "0" ]; then
        echo "FAIL: armé, le producteur rend encore le plan hérité (rc=0, '$fip_out')"
    elif [ -n "$fip_out" ]; then
        echo "FAIL: armé, le producteur a imprimé un chemin malgré son refus, got: '$fip_out'"
    elif [ "$inherited" != "${FOREIGN_PLAN_REL##*/}" ]; then
        echo "FAIL: le registre ne nomme pas le plan écarté, got: '$inherited'"
    elif [ "$off_rc" != "0" ]; then
        echo "FAIL (anti-vacuité): désarmé, le producteur ne trouve plus rien (rc=$off_rc) — la fixture ne reproduit plus le défaut"
    elif [ "$off_out" != "$FIXTURE_CLONE/$FOREIGN_PLAN_REL" ]; then
        echo "FAIL (anti-vacuité): désarmé, le chemin rendu n'est pas le plan hérité, got: '$off_out'"
    else
        echo "PASS"
    fi
}

# --- Cas 5 (AC3, seconde moitié, KTD1 en fonctionnel) -----------------------
#
# La porte `already_groomed` se comporte comme avant sur un ticket groomé
# normalement : elle TIRE, avec le chemin, sous le même armement qui fait
# refuser le producteur. C'est l'autre bord de KTD1 — l'armement n'a pas fui
# jusqu'à la porte.
#
# `_committed_plan_on_branch` délègue à `_extract_plan_path`, donc à
# `mika plan-callout` (`:14387`). Sans le binaire ce cas ne mesure RIEN, et le
# dire est le contrat de la troisième colonne (mika#2149) : `mika_bin_or_skip`
# compte un SKIP bruyant hors CI, et un ÉCHEC en CI, où `cargo test` l'a
# construit avant.
test_3188_la_porte_already_groomed_tire_toujours() {
    _fixture_setup
    _assert_fixture_is_local || return 1
    _fixture_foreign_plan_on_main "$FOREIGN_PLAN_REL" "$T3188_ISSUE" "$T3188_BRANCH"

    local probe="$FIXTURE_BARE/t3188-gate"
    mkdir -p "$probe"

    (
        WORKTREE_DIR="$FIXTURE_CLONE"
        ISSUE_NUM="$T3188_ISSUE"
        REPO="mika"
        FIND_ISSUE_PLAN_REQUIRE_PRODUCED=1

        local rc=0
        _committed_plan_on_branch "$FIXTURE_CLONE" "$T3188_BRANCH" \
            "$FOREIGN_PLAN_BODY" "mika" "$T3188_ISSUE" \
            > "$probe/gate-out" 2>"$probe/gate-err" || rc=$?
        printf '%s' "$rc" > "$probe/gate-rc"
    )

    local gate_rc gate_out
    gate_rc=$(cat "$probe/gate-rc")
    gate_out=$(cat "$probe/gate-out")

    _fixture_cleanup

    if [ "$gate_rc" != "0" ]; then
        echo "FAIL: la porte de grooming ne tire plus sous l'armement du producteur (rc=$gate_rc) — l'armement a fui jusqu'à elle (KTD1)"
    elif [ "$gate_out" != "$FOREIGN_PLAN_REL" ]; then
        echo "FAIL: la porte ne rend plus le chemin du plan, got: '$gate_out'"
    else
        echo "PASS"
    fi
}

for _t3188_case in \
    "test_3188_classe_c_sur_la_seconde_chaine|AC2: classe C sur la seconde chaîne, et la note d'héritage (:8964)" \
    "test_3188_classe_c_sur_la_premiere_chaine|AC2: classe C sur la première chaîne, HEAD inchangé (:8746)" \
    "test_3188_la_boucle_sort_a_sa_garde|AC3: ni passe d'architecte ni callout sur un plan hérité" \
    "test_3188_provenance_decrit_le_producteur_decide|AC3/KTD1: la provenance décrit, le producteur décide" \
; do
    _t3188_fn="${_t3188_case%%|*}"
    _t3188_label="${_t3188_case#*|}"
    _t3188_out=$("$_t3188_fn" 2>/dev/null) || _t3188_out="ABORTED (rc=$?)"
    if [ "$_t3188_out" = "PASS" ]; then
        PASS=$((PASS + 1)); echo "  ✓ $_t3188_label"
    else
        FAIL=$((FAIL + 1)); echo "  ✗ $_t3188_label: $_t3188_out"
    fi
done

# Le cas 5 est à part parce que sa condition d'armement est à part : il demande
# le binaire, et un bloc de porte qui n'a pas pu s'armer ne doit pas se lire
# comme un vert.
if mika_bin_or_skip "mika#3188 AC3/KTD1 — la porte already_groomed sous armement (1 cas)"; then
    _t3188_gate_out=$(test_3188_la_porte_already_groomed_tire_toujours 2>/dev/null) \
        || _t3188_gate_out="ABORTED (rc=$?)"
    if [ "$_t3188_gate_out" = "PASS" ]; then
        PASS=$((PASS + 1)); echo "  ✓ AC3/KTD1: la porte already_groomed tire toujours (fonctionnel)"
    else
        FAIL=$((FAIL + 1)); echo "  ✗ AC3/KTD1: la porte already_groomed tire toujours (fonctionnel): $_t3188_gate_out"
    fi
fi

# --- La forme du site d'armement (AC3, le garde-fou de portée) --------------
#
# L'armement est opt-in à UN seul site, et sa position dans
# `dispatch_claude_pilot` est ce qui le rend effectif : posé APRÈS l'appel à
# `_iterate_groom_loop`, il serait écrit, grep-visible, revu — et sans effet sur
# la boucle. Les cas ci-dessus arment la variable eux-mêmes et ne pourraient pas
# voir cette inversion.
T3188_DCP_SRC=$(sed -n '/^dispatch_claude_pilot()/,/^}/p' "$DISPATCH_LIB")
T3188_ARM_N=$(printf '%s\n' "$T3188_DCP_SRC" | grep -c -F -- 'FIND_ISSUE_PLAN_REQUIRE_PRODUCED=1' || true)
assert_eq "mika#3188: l'armement est écrit exactement une fois dans dispatch_claude_pilot" \
    "1" "$T3188_ARM_N"

T3188_ARM_LN=$(printf '%s\n' "$T3188_DCP_SRC" \
    | grep -n -F -- 'FIND_ISSUE_PLAN_REQUIRE_PRODUCED=1' | head -1 | cut -d: -f1)
T3188_LOOP_LN=$(printf '%s\n' "$T3188_DCP_SRC" \
    | grep -n -F -- 'if _iterate_groom_loop; then' | head -1 | cut -d: -f1)
assert_eq "mika#3188: l'appel à _iterate_groom_loop est localisé dans la même fonction" \
    "yes" "$(if [ -n "$T3188_LOOP_LN" ]; then printf 'yes'; else printf 'no'; fi)"
assert_eq "mika#3188: l'armement PRÉCÈDE l'appel à _iterate_groom_loop (arm=$T3188_ARM_LN, loop=$T3188_LOOP_LN)" \
    "yes" "$(if [ -n "$T3188_ARM_LN" ] && [ -n "$T3188_LOOP_LN" ] && [ "$T3188_ARM_LN" -lt "$T3188_LOOP_LN" ]; then printf 'yes'; else printf 'no'; fi)"

# Le filtre reste opt-in : si l'armement devenait inconditionnel dans
# `_fip_discard_if_inherited`, `_launch_revise_pilot` et tout le chemin
# dev-pilot changeraient de comportement sans qu'un test le dise.
T3188_FIP_SRC=$(sed -n '/^_fip_discard_if_inherited()/,/^}/p' "$DISPATCH_LIB")
assert_contains "mika#3188: le filtre reste conditionné à FIND_ISSUE_PLAN_REQUIRE_PRODUCED" \
    '[ "${FIND_ISSUE_PLAN_REQUIRE_PRODUCED:-}" = "1" ] || return 1' "$T3188_FIP_SRC"

# --- Summary ---

echo ""
echo "========================================"
echo "Results: $PASS passed, $FAIL failed, SKIPPED: $SKIPPED"
echo "========================================"

if [ "$FAIL" -gt 0 ]; then
    exit 1
fi
exit 0
