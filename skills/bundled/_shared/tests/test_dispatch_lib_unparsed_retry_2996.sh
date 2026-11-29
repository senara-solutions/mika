#!/bin/bash
# Chaque relance UNPARSED porte le plan en revue — extrait de
# test-dispatch-lib.sh par mika#3178, vol 6.
# La garde d'ancrage de mika#2037 ne s'arme qu'au-dessus d'un plancher de
# caractères : une relance de ~380 laissait passer sans preuve la disposition qui
# fait avancer la chaîne (trace `15ea28bd`, un `READY-after-retry` sur la revue
# d'un AUTRE plan). Ce bloc épingle le CÂBLAGE sur les trois sites de relance de
# `_iterate_groom_loop` — le vrai loop tourne, `_arch_ask` stubbé au bord de
# processus, le plan doit être à l'octet entre les deux marqueurs (mika#2996).
#
# Plage d'origine : lignes 17702–18751 de skills/bundled/_shared/test-dispatch-lib.sh
# à la base 1d86254e. Corps et queue extraits par `sed -n 'N,Mp'` (mika#3178
# D1(a), permission claude-pilot#325) : mot pour mot par construction.
set -euo pipefail
_SUITE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-dispatch-lib-suite.sh
source "$_SUITE_DIR/lib-dispatch-lib-suite.sh"
# `_t2178_after` (agrégat l. 7419-7431, famille 9) est lue à la l. 18527, et le
# corpus `M2194_*` vient de l'ossature (promu au vol 5).
# shellcheck source=lib-dispatch-lib-shared-probes-fixtures.sh
source "$_SUITE_DIR/lib-dispatch-lib-shared-probes-fixtures.sh"
# ===========================================================================
# mika#2996 — chaque relance UNPARSED porte le plan en revue
#
# La garde d'ancrage de mika#2037 vérifie les citations de l'architecte contre
# le brief du tour, et ne s'arme qu'au-dessus de `review_anchor_min_brief_chars`.
# Une relance de ~380 caractères laissait donc passer sans preuve la disposition
# qui fait avancer la chaîne — mesuré le 2026-10-31, trace `15ea28bd`, un
# `READY-after-retry` sur la revue d'un autre plan.
#
# Le correctif fait porter le plan à la relance, entre deux lignes-marqueurs que
# le moteur reconnaît (`review_anchor::anchor_reference`). Ce bloc épingle le
# CÂBLAGE, sur les trois sites de relance de `_iterate_groom_loop` : le vrai
# loop tourne, `_arch_ask` est stubbé au bord de processus, et le message de la
# relance doit contenir le plan À L'OCTET entre les deux marqueurs. Le jugement
# de la garde sur ce message est testé côté moteur, avec les mêmes fonctions
# shell, par `tests/eval/grounding_regressions/review_anchor_unparsed_retry_2996.rs`.
# ===========================================================================

echo ""
echo "Test: chaque relance UNPARSED porte le plan en revue (mika#2996)"
echo "------------------------------------------------------------"

T2996_BEGIN='----- BEGIN PLAN UNDER REVIEW (mika#2996) -----'
T2996_END='----- END PLAN UNDER REVIEW (mika#2996) -----'

# $1 = site : first | second-ready | second-iterate
# Imprime `arch_calls=`, `retry_call=`, puis le message de la relance entre
# RETRY_BEGIN / RETRY_END, et le plan entre PLAN_BEGIN / PLAN_END.
_groom_retry_plan_probe_2996() {
    local site="$1" tmp wt plan retry_call
    tmp=$(mktemp -d)
    wt="$tmp/wt"
    mkdir -p "$wt/docs/plans"
    plan="$wt/docs/plans/2026-10-31-001-fix-2996-relance-plan.md"
    {
        echo "# Plan rejouant la relance de mika#2996"
        echo "**Ticket:** mika issue#2996"
        for i in $(seq 1 40); do
            echo "Ligne de corps $i — la relance doit porter ce plan, à l'octet près."
        done
    } > "$plan"
    case "$site" in
        first) retry_call=2 ;;
        *)     retry_call=3 ;;
    esac

    (
        # shellcheck disable=SC1090
        source "$DISPATCH_LIB" 2>/dev/null || true
        export MIKA_ARCH_ASK_RETRY=0
        ARCH_CALLS="$tmp/arch-calls"
        printf '0' > "$ARCH_CALLS"

        _arch_ask() {
            local n body
            n=$(cat "$ARCH_CALLS")
            n=$((n + 1))
            printf '%s' "$n" > "$ARCH_CALLS"
            cp -- "$2" "$tmp/prompt-$n" 2>/dev/null || true
            case "$site:$n" in
                first:1)          body="$UNPARSED_1772" ;;
                first:2)          body='Disposition: READY' ;;
                second-ready:1)   body='Disposition: READY' ;;
                second-iterate:1) body='F1: un constat de première passe.

Disposition: ITERATE' ;;
                second-*:2)       body="$M2641_UNREADABLE" ;;
                *)                body='Verdict: GROOMED' ;;
            esac
            jq -n --arg c "$body" \
                '{content:$c, metadata:{session_id:"probe-session-2996"}}'
        }
        _write_canonical_callout() { return 0; }
        _launch_revise_pilot() { return 0; }

        WORKTREE_DIR="$wt" ISSUE_NUM="2996" REPO="mika" BRANCH="probe-2996"
        _iterate_groom_loop >/dev/null 2>&1 || true

        printf 'arch_calls=%s\n' "$(cat "$ARCH_CALLS")"
        printf 'retry_call=%s\n' "$retry_call"
        printf 'RETRY_BEGIN\n'
        cat -- "$tmp/prompt-$retry_call" 2>/dev/null || true
        printf 'RETRY_END\n'
    )
    rm -rf "$tmp"
}

# Le plan tel que la relance le porte : les lignes strictement entre les deux
# marqueurs. Vide si l'un des deux manque.
_t2996_enveloped_plan() {
    awk -v b="$T2996_BEGIN" -v e="$T2996_END" '
        $0 == b { inside = 1; seen_b = 1; next }
        $0 == e { if (inside) { seen_e = 1 }; inside = 0; next }
        inside  { buf = buf $0 "\n" }
        END     { if (seen_b && seen_e) printf "%s", buf }'
}

T2996_EXPECTED_PLAN=$(
    echo "# Plan rejouant la relance de mika#2996"
    echo "**Ticket:** mika issue#2996"
    for i in $(seq 1 40); do
        echo "Ligne de corps $i — la relance doit porter ce plan, à l'octet près."
    done
)

for _t2996_site in first second-ready second-iterate; do
    _t2996_out=$(_groom_retry_plan_probe_2996 "$_t2996_site") || _t2996_out=""
    _t2996_retry=$(printf '%s\n' "$_t2996_out" | sed -n '/^RETRY_BEGIN$/,/^RETRY_END$/p' | sed '1d;$d')
    # Anti-vacuité : sur les trois sites, la relance est suivie d'un appel, donc
    # trois appels architecte veulent dire que la relance a eu lieu.
    assert_contains "mika#2996 ($_t2996_site): la sonde a mené la boucle jusqu'à la relance" \
        "arch_calls=3" "$_t2996_out"
    assert_contains "mika#2996 ($_t2996_site): le message est toujours le prompt correctif" \
        "missing the required" "$_t2996_retry"
    # Le cœur : le plan entier, à l'octet, entre les deux marqueurs.
    _t2996_carried=$(printf '%s\n' "$_t2996_retry" | _t2996_enveloped_plan)
    assert_eq "mika#2996 ($_t2996_site): la relance porte le plan à l'octet entre les marqueurs" \
        "$T2996_EXPECTED_PLAN" "$_t2996_carried"
done

# Un plan devenu illisible ne donne pas une relance sans plan : la construction
# échoue, et la boucle s'arrête au lieu de relancer sous le seuil de la garde.
for _t2996_fn in _first_pass_retry_prompt _second_pass_retry_prompt; do
    _t2996_rc=$(
        # shellcheck disable=SC1090
        source "$DISPATCH_LIB" 2>/dev/null || true
        if _t2996_f=$("$_t2996_fn" "/nonexistent/mika-2996-plan.md"); then
            rm -f -- "$_t2996_f"; echo 0
        else
            echo 1
        fi
    )
    assert_eq "mika#2996: $_t2996_fn refuse un plan illisible (pas de relance sans plan)" \
        "1" "$_t2996_rc"
done

# ===========================================================================
# mika#2996 — un refus du LECTEUR de disposition arrête le groom, sans relance
#
# Depuis la bascule du vol 5 de mika#2194, `_parse_disposition` et
# `_parse_verdict` délèguent à `mika arch-disposition`. Sur un code `≥2` — ou sur
# un `mktemp`/une écriture en échec dans l'enveloppe — elles écrivent un motif
# dans `$_ARCH_DISPOSITION_REFUSAL_FILE` et rendent un jeton VIDE avec le code 0.
# Les trois sites de lecture de `_iterate_groom_loop` ne distinguaient pas ce
# vide d'un UNPARSED de l'architecte : ils payaient une relance, puis nommaient
# `architect_unreadable` une cause qui est locale (classe mika#1772).
#
# Deux blocs ci-dessous, et il en faut deux :
#   - le CANAL, mesuré sur les enveloppes elles-mêmes : le refus est par APPEL et
#     non par processus, donc chaque enveloppe vide le fichier en tête ;
#   - les TROIS SITES, mesurés sur le vrai `_iterate_groom_loop`, avec le
#     contrôle négatif dans le même corps. Sans ce contrôle, « ne relance plus
#     sur refus » et « ne relance plus du tout » se liraient pareil (AC-R3).
# ===========================================================================

echo ""
echo "Test: le canal de refus est par appel, pas par processus (mika#2996)"
echo "------------------------------------------------------------"

# Le prédicat `_arch_disposition_refused` doit dire « CET appel a refusé », donc
# un refus au tour n ne doit pas survivre au tour n+1. Mesuré directement sur
# l'enveloppe : dans la boucle, un refus est terminal, donc AUCUN appel ne le
# suit jamais — la remise à zéro n'y serait pas observable, et une assertion
# qui ne peut pas rougir ne prouve rien.
_m2996c_channel_probe() {
    # $1 = code rendu au premier appel (passe `first`), $2 = au second (`second`).
    #
    # Le stub dispatche sur la PASSE et non sur un compteur : `mika` est invoqué
    # dans un `$(...)`, donc un compteur posé par le stub mourrait avec la
    # substitution et les deux appels liraient la même valeur.
    (
        # shellcheck disable=SC1090
        source "$DISPATCH_LIB" 2>/dev/null || true
        M2996C_RC1="$1"
        M2996C_RC2="$2"
        mika() {
            if [ "$3" = "first" ]; then return "$M2996C_RC1"; fi
            return "$M2996C_RC2"
        }
        printf 'une réponse d architecte' | _parse_disposition >/dev/null 2>&1
        if _arch_disposition_refused; then printf 'first=refused\n'; else printf 'first=clean\n'; fi
        printf 'une réponse d architecte' | _parse_verdict >/dev/null 2>&1
        if _arch_disposition_refused; then printf 'second=refused\n'; else printf 'second=clean\n'; fi
    )
}

# Un refus, puis un UNPARSED : le second appel n'a PAS refusé, et c'est tout
# l'objet de la remise à zéro en tête d'enveloppe.
_m2996c_out=$(_m2996c_channel_probe 3 1) || _m2996c_out=""
assert_contains "mika#2996: un code ≥2 arme le prédicat de refus" \
    "first=refused" "$_m2996c_out"
assert_contains "mika#2996: l'appel SUIVANT ne porte pas le refus du précédent (remise à zéro par appel)" \
    "second=clean" "$_m2996c_out"

# Symétrique : un UNPARSED n'arme rien, et un refus plus tard s'arme quand même.
_m2996c_out=$(_m2996c_channel_probe 1 3) || _m2996c_out=""
assert_contains "mika#2996: un UNPARSED (code 1) n'est pas un refus" \
    "first=clean" "$_m2996c_out"
assert_contains "mika#2996: _parse_verdict arme le prédicat sur son propre refus" \
    "second=refused" "$_m2996c_out"

echo ""
echo "Test: un refus du lecteur arrête le groom aux trois sites, sans relance (mika#2996)"
echo "------------------------------------------------------------"

# $1 = site : first | second-ready | second-iterate
# $2 = polarité : refuse (le lecteur rend 3) | unparsed (il rend 1)
#
# Imprime `arch_calls=`, le `RESULT` entre RESULT_BEGIN/RESULT_END, le motif
# d'échec de boucle entre REASON_BEGIN/REASON_END, et le trail de verdicts entre
# TRAIL_BEGIN/TRAIL_END.
_groom_reader_refusal_probe_2996() {
    local site="$1" polarity="$2" tmp wt plan
    tmp=$(mktemp -d)
    wt="$tmp/wt"
    mkdir -p "$wt/docs/plans"
    plan="$wt/docs/plans/2026-11-03-001-fix-2996-refus-lecteur-plan.md"
    {
        echo "# Plan rejouant le refus du lecteur de disposition (mika#2996)"
        echo "**Ticket:** mika issue#2996"
        for i in $(seq 1 40); do
            echo "Ligne de corps $i — un refus local ne redemande rien à l'architecte."
        done
    } > "$plan"

    (
        # shellcheck disable=SC1090
        source "$DISPATCH_LIB" 2>/dev/null || true
        export MIKA_ARCH_ASK_RETRY=0
        RESULT=""
        GROOM_LOOP_FAILURE_REASON=""
        ARCH_CALLS="$tmp/arch-calls"
        printf '0' > "$ARCH_CALLS"

        # La passe sur laquelle le lecteur bute, et le jeton que la PREMIÈRE
        # passe rend quand ce n'est pas elle qui bute — c'est lui qui amène la
        # boucle jusqu'au site mesuré.
        case "$site" in
            first)          M2996R_AT="first";  M2996R_TOKEN1="" ;;
            second-ready)   M2996R_AT="second"; M2996R_TOKEN1="READY" ;;
            *)              M2996R_AT="second"; M2996R_TOKEN1="ITERATE" ;;
        esac
        # `refuse` → 3, membre de la famille `≥2` (« je n'ai pas pu regarder »).
        # `unparsed` → 1, qui EST le chemin de relance de mika#1823/mika#2641.
        M2996R_RC=3
        [ "$polarity" = "refuse" ] || M2996R_RC=1

        # Stub SÉLECTIF du lecteur, et sélectif par nécessité : un `return 3`
        # inconditionnel ferait buter la première passe sur les trois sites, donc
        # la boucle n'atteindrait jamais les deux sites de seconde passe.
        # $1 = arch-disposition, $2 = --pass, $3 = first|second.
        mika() {
            if [ "$3" = "$M2996R_AT" ]; then
                return "$M2996R_RC"
            fi
            printf '%s\n1\n' "$M2996R_TOKEN1"
            return 0
        }

        _arch_ask() {
            local n body
            n=$(cat "$ARCH_CALLS")
            n=$((n + 1))
            printf '%s' "$n" > "$ARCH_CALLS"
            # Le contenu ne décide de rien ici — le stub du lecteur décide — mais
            # il doit rester inerte pour les DEUX reconnaisseurs que la queue
            # commune de `_escalate_groom` fait tourner dessus :
            # `_second_pass_explicit_iterate` (qui prendrait le terminal
            # `verdict`) et `_engine_escalation_line` (qui écraserait
            # `GROOM_LOOP_FAILURE_REASON`, mika#2338).
            case "$site:$n" in
                second-ready:1)   body='Disposition: READY' ;;
                second-iterate:1) body='F1: un constat de première passe.

Disposition: ITERATE' ;;
                *)                body="$M2641_UNREADABLE" ;;
            esac
            jq -n --arg c "$body" \
                '{content:$c, metadata:{session_id:"probe-refus-2996"}}'
        }
        _write_canonical_callout() { return 0; }
        _launch_revise_pilot() { return 0; }

        WORKTREE_DIR="$wt" ISSUE_NUM="2996" REPO="mika" BRANCH="probe-2996"
        _iterate_groom_loop >/dev/null 2>&1 || true
        # La sonde ne traverse pas `_deliver_callback`, qui est le seul appelant
        # de l'annexe en production : elle l'appelle donc elle-même, au même
        # point du fil (après le terminal, avant la lecture du `RESULT`).
        _annex_arch_disposition_refusal || true

        printf 'arch_calls=%s\n' "$(cat "$ARCH_CALLS")"
        printf 'RESULT_BEGIN\n%s\nRESULT_END\n' "$RESULT"
        printf 'REASON_BEGIN\n%s\nREASON_END\n' "${GROOM_LOOP_FAILURE_REASON:-}"
        printf 'TRAIL_BEGIN\n'
        cat -- "$wt/.claude/groom-verdict-trail.log" 2>/dev/null || true
        printf 'TRAIL_END\n'
    )
    rm -rf "$tmp"
}

# L'ordre des polarités n'est pas libre : `refuse` D'ABORD. Le canal de refus est
# un fichier porté par `$$`, que bash ne change PAS dans un sous-shell, donc les
# six invocations se partagent le même chemin. Un refus qui fuirait vers la
# polarité suivante y serait vu (le `rm -f` de chargement de la bibliothèque le
# couvre déjà, et cet ordre refuse de s'en remettre à lui).
for _m2996r_site in first second-ready second-iterate; do
    case "$_m2996r_site" in
        first) _m2996r_calls_refuse=1; _m2996r_calls_unparsed=2 ;;
        *)     _m2996r_calls_refuse=2; _m2996r_calls_unparsed=3 ;;
    esac
    case "$_m2996r_site" in
        first) _m2996r_stage="first-pass" ;;
        second-ready) _m2996r_stage="second-pass-after-ready" ;;
        *)     _m2996r_stage="second-pass-after-iterate" ;;
    esac

    # ── Polarité `refuse` : AC-R1, AC-R2, AC-R4 ──────────────────────────────
    _m2996r_out=$(_groom_reader_refusal_probe_2996 "$_m2996r_site" refuse) || _m2996r_out=""
    _m2996r_result=$(printf '%s\n' "$_m2996r_out" | sed -n '/^RESULT_BEGIN$/,/^RESULT_END$/p' | sed '1d;$d')
    _m2996r_reason=$(printf '%s\n' "$_m2996r_out" | sed -n '/^REASON_BEGIN$/,/^REASON_END$/p' | sed '1d;$d')
    _m2996r_trail=$(printf '%s\n' "$_m2996r_out" | sed -n '/^TRAIL_BEGIN$/,/^TRAIL_END$/p' | sed '1d;$d')

    # AC-R1 — aucune relance : le compte d'appels architecte est celui du refus,
    # pas celui du refus suivi d'un tour de remède de format.
    assert_contains "mika#2996 ($_m2996r_site/refuse): aucune relance architecte sur un refus du lecteur" \
        "arch_calls=$_m2996r_calls_refuse" "$_m2996r_out"
    # AC-R2 — la cause nommée, avec son étape, sur la ligne ancrée.
    assert_contains "mika#2996 ($_m2996r_site/refuse): RESULT porte la cause et l'étape" \
        "Groom-halt-cause: disposition_reader_refused $_m2996r_stage" "$_m2996r_result"
    assert_contains "mika#2996 ($_m2996r_site/refuse): RESULT porte l'annexe du motif" \
        "REFUSED (arch-disposition, mika#2194) subcommand_error" "$_m2996r_result"
    assert_not_contains "mika#2996 ($_m2996r_site/refuse): RESULT n'accuse pas l'architecte" \
        "architect_unreadable" "$_m2996r_result"
    assert_not_contains "mika#2996 ($_m2996r_site/refuse): le motif de boucle n'accuse pas l'architecte" \
        "the architect never emitted" "$_m2996r_result
$_m2996r_reason"
    # AC-R4 — le trail : un jeton distinct, et pas de `-after-retry`.
    assert_contains "mika#2996 ($_m2996r_site/refuse): le trail porte REFUSED-reader" \
        "REFUSED-reader" "$_m2996r_trail"
    assert_not_contains "mika#2996 ($_m2996r_site/refuse): le trail ne porte pas UNPARSED" \
        "UNPARSED" "$_m2996r_trail"
    assert_not_contains "mika#2996 ($_m2996r_site/refuse): aucune entrée -after-retry après un refus" \
        "-after-retry" "$_m2996r_trail"

    # ── Polarité `unparsed` : AC-R3, le contrôle négatif ─────────────────────
    _m2996r_out=$(_groom_reader_refusal_probe_2996 "$_m2996r_site" unparsed) || _m2996r_out=""
    _m2996r_result=$(printf '%s\n' "$_m2996r_out" | sed -n '/^RESULT_BEGIN$/,/^RESULT_END$/p' | sed '1d;$d')
    _m2996r_reason=$(printf '%s\n' "$_m2996r_out" | sed -n '/^REASON_BEGIN$/,/^REASON_END$/p' | sed '1d;$d')
    _m2996r_trail=$(printf '%s\n' "$_m2996r_out" | sed -n '/^TRAIL_BEGIN$/,/^TRAIL_END$/p' | sed '1d;$d')

    assert_contains "mika#2996 ($_m2996r_site/unparsed): un UNPARSED réel relance toujours" \
        "arch_calls=$_m2996r_calls_unparsed" "$_m2996r_out"
    assert_contains "mika#2996 ($_m2996r_site/unparsed): le trail porte l'entrée -after-retry" \
        "UNPARSED-after-retry" "$_m2996r_trail"
    assert_not_contains "mika#2996 ($_m2996r_site/unparsed): aucun REFUSED-reader au trail" \
        "REFUSED-reader" "$_m2996r_trail"
    assert_not_contains "mika#2996 ($_m2996r_site/unparsed): aucune cause de refus dans RESULT" \
        "disposition_reader_refused" "$_m2996r_result"
    assert_not_contains "mika#2996 ($_m2996r_site/unparsed): aucune annexe de refus dans RESULT" \
        "REFUSED (arch-disposition, mika#2194)" "$_m2996r_result"
    # La cause d'un double UNPARSED reste celle de mika#2641 — sauf en première
    # passe, dont le terminal (l. 11480) n'appelle pas `_escalate_groom` et ne
    # pose donc aucune ligne de cause : son motif de boucle en tient lieu.
    if [ "$_m2996r_site" = "first" ]; then
        assert_contains "mika#2996 ($_m2996r_site/unparsed): le terminal de première passe est inchangé" \
            "the architect never emitted a parsable 'Disposition:' line" "$_m2996r_reason"
    else
        assert_contains "mika#2996 ($_m2996r_site/unparsed): la cause architect_unreadable est inchangée" \
            "Groom-halt-cause: architect_unreadable $_m2996r_stage" "$_m2996r_result"
    fi
done

# ─────────────────────────────────────────────────────────────────────────────
# mika#3030 — l'allowlist du worktree est construite par dispatch-lib, plus
# copiée de l'allowlist de la session de l'opérateur.
#
# Le défaut fermé : `cp "$PLATFORM_DIR/.claude/settings.local.json"` rendait au
# worktree les jokers de famille `Bash(gh pr:*)` / `Bash(gh issue:*)`. Une règle
# allow des réglages court-circuite `can_use_tool`, donc la politique de
# claude-pilot n'est JAMAIS interrogée pour la sous-commande couverte. mika#3024
# a été ouvert par cette porte sans qu'aucune ligne de décision existe nulle
# part. Rejoué hors ligne contre la politique installée, le geste rend `deny`.
#
# La sonde est FONCTIONNELLE : elle source dispatch-lib.sh, bâtit une fixture
# qui porte ce que le ticket a mesuré, appelle `_seed_worktree_settings_allowlist`
# et lit le fichier produit.
# ─────────────────────────────────────────────────────────────────────────────

echo ""
echo "Test: mika#3030 — allowlist du worktree filtrée au seeding"

# L'AC énonce une COUVERTURE (« aucune règle allow ne couvre une commande de
# L »), pas une absence de sous-chaîne. Un `grep -v 'gh issue'` passerait sur
# `Bash(gh issue *)` tout en manquant `Bash(gh:*)`. Ce matcher implémente la
# sémantique de préfixe de Claude Code : `Bash(X)` → X ; X terminé par `:*` →
# préfixe, donc le glob `X*` ; puis glob bash natif. `[[ ]]` ne fait pas de
# word-splitting, donc un motif à espaces tient sans quoting.
_t3030_covers() {
    local entry=$1 cmd=$2 pat
    case "$entry" in Bash\(*\)) pat=${entry#Bash(}; pat=${pat%)} ;; *) return 1 ;; esac
    case "$pat" in *:\*) pat="${pat%:\*}*" ;; esac
    # shellcheck disable=SC2053  # le glob est voulu : c'est le motif d'allowlist
    [[ $cmd == $pat ]]
}

# Vrai si au moins une entrée de la liste (une par ligne, sur stdin) couvre $1.
_t3030_any_covers() {
    local cmd=$1 entry
    while IFS= read -r entry; do
        [ -n "$entry" ] || continue
        if _t3030_covers "$entry" "$cmd"; then return 0; fi
    done
    return 1
}

# La liste L du ticket : ce qu'aucune règle allow du worktree ne doit couvrir.
_T3030_FORBIDDEN=(
    "gh issue create --title x"
    "gh issue close 1"
    "gh issue edit 1 --add-label ready"
    "gh issue comment 1 --body x"
    "gh pr merge 1"
    "gh pr review 1 --approve"
    "gh pr close 1"
    "gh repo delete x"
    "gh label create x"
)

# AC2 : les gestes du pipeline qui passaient par le joker copié restent permis.
# `gh pr ready` n'y est PAS, et c'est délibéré — le contrat draft de mika
# (#1613, #1682, #2624) interdit au pilote de rendre prête une PR ; voir le
# contrôle négatif plus bas.
_T3030_ALLOWED=(
    "gh pr create --title x --body-file pr-body.md"
    "gh pr view 1"
    "gh pr edit 1 --add-label origin:loop"
    "gh pr list --state open"
    "gh pr diff 1"
    "gh pr checks 1"
    "gh issue view 3030"
    "gh issue list --search x"
)

# Les entrées non-`gh` de l'allowlist de l'opérateur doivent SURVIVRE. Sans
# cette famille, la famille « refus » passerait trivialement sur un filtre qui
# jette tout — et on aurait livré un rétrécissement général en croyant livrer
# un filtre.
_T3030_PRESERVED=(
    "Bash(cargo clippy:*)"
    "Bash(ls:*)"
    "Read(//home/x/**)"
    "WebSearch"
)

# Écrit la fixture `platform/.claude/settings.local.json` sous $1.
_t3030_write_fixture() {
    local platform_dir=$1
    mkdir -p "$platform_dir/.claude"
    cat > "$platform_dir/.claude/settings.local.json" <<'T3030_FIXTURE'
{
  "permissions": {
    "allow": [
      "Bash(gh pr:*)",
      "Bash(gh issue:*)",
      "Bash(gh repo:*)",
      "Bash(gh issue *)",
      "Bash(gh label *)",
      "Bash(gh issue view:*)",
      "Bash(cargo clippy:*)",
      "Bash(ls:*)",
      "Read(//home/x/**)",
      "WebSearch"
    ]
  }
}
T3030_FIXTURE
}

# Lance le seeding et imprime les entrées allow produites, une par ligne.
# $3 = mode : "normal", "no-src" (source absente), "no-jq" (PATH sans jq).
_t3030_seed_and_read() {
    local base_dir=$1 mode=$2
    local platform_dir="$base_dir/platform" worktree_dir="$base_dir/worktree"
    mkdir -p "$worktree_dir/.claude"
    [ "$mode" = "no-src" ] || _t3030_write_fixture "$platform_dir"
    mkdir -p "$platform_dir/.claude"

    (
        # shellcheck disable=SC1091
        source "$DISPATCH_LIB"
        if [ "$mode" = "no-jq" ]; then
            # Un PATH qui ne contient aucun jq : le repli doit s'armer.
            PATH="$base_dir/empty-path"
            mkdir -p "$PATH"
            export PATH
        fi
        _seed_worktree_settings_allowlist "$platform_dir" "$worktree_dir" 2>/dev/null
    )

    local produced="$worktree_dir/.claude/settings.local.json"
    [ -f "$produced" ] || { echo "__MISSING__"; return 0; }
    # Lecture par jq quand il est là (le cas normal), sinon par un grep de
    # forme — le repli écrit une entrée par ligne, entre guillemets.
    if command -v jq >/dev/null 2>&1; then
        jq -r '.permissions.allow[]?' "$produced" 2>/dev/null
    else
        sed -n 's/^ *"\(.*\)",\{0,1\}$/\1/p' "$produced"
    fi
}

# ── Cas normal : jq présent, source présente ─────────────────────────────────
_t3030_base=$(mktemp -d)
_t3030_entries=$(_t3030_seed_and_read "$_t3030_base" normal)

assert_not_contains "mika#3030: le seeding normal produit un fichier" \
    "__MISSING__" "$_t3030_entries"

# Famille 1 — refus (AC1). Aucune entrée produite ne couvre une commande de L.
for _t3030_cmd in "${_T3030_FORBIDDEN[@]}"; do
    if printf '%s\n' "$_t3030_entries" | _t3030_any_covers "$_t3030_cmd"; then
        _t3030_verdict="COUVERTE"
    else
        _t3030_verdict="non couverte"
    fi
    assert_eq "mika#3030 AC1: le worktree ne couvre pas \`$_t3030_cmd\`" \
        "non couverte" "$_t3030_verdict"
done

# Famille 2 — témoin positif (AC2). Un par geste du pipeline.
for _t3030_cmd in "${_T3030_ALLOWED[@]}"; do
    if printf '%s\n' "$_t3030_entries" | _t3030_any_covers "$_t3030_cmd"; then
        _t3030_verdict="couverte"
    else
        _t3030_verdict="NON COUVERTE"
    fi
    assert_eq "mika#3030 AC2: le worktree couvre encore \`$_t3030_cmd\`" \
        "couverte" "$_t3030_verdict"
done

# Famille 3 — contrôle négatif d'AC1 : une entrée de LECTURE reste présente.
# Elle y est par RÉINJECTION (le filtre jette toutes les entrées `gh` avant
# d'ajouter la liste close), pas par préservation. L'AC porte sur l'observable
# — « reste présente dans le worktree » — et l'observable est identique. Noté
# ici pour qu'une relecture n'y lise pas un contournement.
assert_contains "mika#3030 AC1 (contrôle négatif): Bash(gh issue view:*) est dans le worktree" \
    "Bash(gh issue view:*)" "$_t3030_entries"

# Le contrat draft : aucune entrée ne rend prête une PR (#1613, #1682, #2624).
# Le corps du ticket le dit explicitement — « Aucune entrée `gh pr ready` n'est
# écrite ».
if printf '%s\n' "$_t3030_entries" | _t3030_any_covers "gh pr ready 1"; then
    _t3030_verdict="COUVERTE"
else
    _t3030_verdict="non couverte"
fi
assert_eq "mika#3030 AC2: aucune entrée ne couvre \`gh pr ready\` (contrat draft)" \
    "non couverte" "$_t3030_verdict"

# Famille 4 — contrôle positif du filtrage (R3). Les entrées non-`gh` de
# l'allowlist de l'opérateur survivent : le vol n'est pas un rétrécissement
# général.
for _t3030_entry in "${_T3030_PRESERVED[@]}"; do
    assert_contains "mika#3030 R3: l'entrée non-gh \`$_t3030_entry\` survit au filtre" \
        "$_t3030_entry" "$_t3030_entries"
done

# Et aucun joker de famille `gh` ne subsiste.
for _t3030_wild in "Bash(gh pr:*)" "Bash(gh issue:*)" "Bash(gh repo:*)" \
                   "Bash(gh issue *)" "Bash(gh label *)"; do
    assert_not_contains "mika#3030 AC1: le joker \`$_t3030_wild\` a disparu du worktree" \
        "$_t3030_wild" "$_t3030_entries"
done

rm -rf "$_t3030_base"

# ── Les deux cas de repli : fail-closed ──────────────────────────────────────
# Chacun doit rendre un fichier qui porte la liste étroite, ne couvre aucune
# commande de L, et ne porte AUCUNE entrée de la fixture — la preuve que le
# repli n'a pas copié la source.
for _t3030_mode in no-src no-jq; do
    _t3030_base=$(mktemp -d)
    _t3030_fb=$(_t3030_seed_and_read "$_t3030_base" "$_t3030_mode")

    assert_not_contains "mika#3030 R5 ($_t3030_mode): le repli produit tout de même un fichier" \
        "__MISSING__" "$_t3030_fb"
    assert_contains "mika#3030 R5 ($_t3030_mode): le repli porte la liste étroite" \
        "Bash(gh pr create:*)" "$_t3030_fb"

    for _t3030_cmd in "${_T3030_FORBIDDEN[@]}"; do
        if printf '%s\n' "$_t3030_fb" | _t3030_any_covers "$_t3030_cmd"; then
            _t3030_verdict="COUVERTE"
        else
            _t3030_verdict="non couverte"
        fi
        assert_eq "mika#3030 R5 ($_t3030_mode): le repli ne couvre pas \`$_t3030_cmd\`" \
            "non couverte" "$_t3030_verdict"
    done

    # La preuve du fail-closed : rien de la fixture n'a été recopié. Un repli
    # naïf (`jq … || cp "$src" "$dst"`) reconstituerait le défaut, silencieusement,
    # le jour où jq manque.
    for _t3030_entry in "${_T3030_PRESERVED[@]}"; do
        assert_not_contains "mika#3030 R5 ($_t3030_mode): le repli n'a pas copié \`$_t3030_entry\`" \
            "$_t3030_entry" "$_t3030_fb"
    done

    rm -rf "$_t3030_base"
done

# ── Le matcher lui-même, sur ses trois formes réelles ────────────────────────
# Un matcher faux rendrait toutes les assertions ci-dessus vertes pour la
# mauvaise raison.
_t3030_matcher_case() {
    if _t3030_covers "$1" "$2"; then echo couvre; else echo "ne couvre pas"; fi
}
assert_eq "mika#3030 matcher: Bash(gh pr:*) couvre gh pr merge 1" \
    "couvre" "$(_t3030_matcher_case 'Bash(gh pr:*)' 'gh pr merge 1')"
assert_eq "mika#3030 matcher: Bash(gh issue *) couvre gh issue create --title x" \
    "couvre" "$(_t3030_matcher_case 'Bash(gh issue *)' 'gh issue create --title x')"
assert_eq "mika#3030 matcher: Bash(gh pr edit:*) couvre gh pr edit 1 --add-label origin:loop" \
    "couvre" "$(_t3030_matcher_case 'Bash(gh pr edit:*)' 'gh pr edit 1 --add-label origin:loop')"
assert_eq "mika#3030 matcher: Bash(gh pr edit:*) ne couvre PAS gh pr merge 1" \
    "ne couvre pas" "$(_t3030_matcher_case 'Bash(gh pr edit:*)' 'gh pr merge 1')"
assert_eq "mika#3030 matcher: Bash(gh:*) couvre gh issue create (le cas qu'un grep manque)" \
    "couvre" "$(_t3030_matcher_case 'Bash(gh:*)' 'gh issue create --title x')"
assert_eq "mika#3030 matcher: une entrée non-Bash ne couvre aucune commande" \
    "ne couvre pas" "$(_t3030_matcher_case 'Read(//home/x/**)' 'gh issue create')"

# ── AC4 — aucun `cp` d'un fichier de réglages vers le worktree ───────────────
# La cible est le GESTE, pas la mention : les commentaires de scaffold nomment
# `settings.local.json` sans `cp` devant, et le pathspec d'exclusion du rescue
# non plus. Le `^[^#]*` écarte une ligne de commentaire ; le `[^;&|]*` borne la
# lecture au segment du `cp`, de sorte qu'un `cp a b && echo settings.local.json`
# ne compte pas.
#
# L'assertion est une ÉGALITÉ STRICTE à 0, jamais un `<= N`. Un seuil est une
# exception sans date d'expiration : le registre d'exceptions de ce vol est vide
# et doit le rester (Fire-Disposition, option (a)).
_t3030_cp_count=$(grep -cE '^[^#]*\bcp\b[^;&|]*settings\.local\.json' "$DISPATCH_LIB" || true)
assert_eq "mika#3030 AC4: aucun cp d'un settings.local.json dans dispatch-lib.sh" \
    "0" "$_t3030_cp_count"

# ── AC1, seconde porte — la source `project` tient par une ABSENCE ───────────
# Le filtre ne tient AC1 que pour la source `local`. `.claude/settings.json` est
# tracké par le dépôt et ne porte aujourd'hui que la clé `hooks` ; rien ne garde
# cette absence. Un `permissions.allow` ajouté là rendrait `Bash(gh issue:*)` au
# worktree par l'autre porte, avec le dépôt pour véhicule et le filtre
# impuissant. Son propre `$comment` déclare déjà l'invariant — « noms de
# fichiers distincts ET clés disjointes » ; ici on l'épingle du côté qui compte.
assert_eq "mika#3030 AC1: le settings.json tracké (source project) ne porte aucune permission" \
    "null" "$(jq -r '.permissions // "null"' "$REPO_ROOT/.claude/settings.json" 2>/dev/null)"

echo ""
echo 'Test: mika#3122 — une décision réservée à l`opérateur (OR1–OR7)'
echo "-----------------------------------------------------------------------"

# Le défaut mesuré : deux fois en deux semaines, une décision que le substrat
# réserve à l'opérateur a été tranchée par la boucle, et les deux passes de
# `mika-arch` l'ont ratifiée. 03/11 — un plan a prévu de contourner trois refus
# de politique de permission par un programme jetable (mika#3024 / PR #3029).
# 17/11 — une révision a pratiqué la coupe que la tête du vol réservait à
# l'opérateur, en citant mika#2636 et mika#2693 (mika#1727, vol V3c-2b).
#
# Un invariant, un texte, trois sites : les deux producteurs (le groomeur par
# son `PROMPT`, le réviseur par son findings-file) et le juge (les deux passes
# architecte). Les sept groupes ci-dessous tiennent chacun un site ou une
# propriété de position, et chacun a été vu ROUGE avant d'être vu vert.

T3122_LIB_SRC=$(cat "$DISPATCH_LIB")
T3122_SUW_SRC=$(sed -n '/^_set_up_worktree() {/,/^}/p' "$DISPATCH_LIB")

# Réplique le site d'injection de `_set_up_worktree` dans son ORDRE réel :
# règle de corps de PR (inconditionnelle), règle du scratch (inconditionnelle),
# puis les trois conditionnées au skill — mika#2306, mika#2636, mika#3122. OR2 et
# OR3 assertent sur CETTE chaîne ; l'assertion de fidélité de miroir d'OR2 tient
# la réplique contre la dérive (patron mika#2178 T3 / mika#2306 T4).
_t3122_inject() {
    local skill="$1" repo="${2:-mika}" issue_num="${3:-3122}"
    local prompt="${repo}#${issue_num}"
    prompt=$(printf '%s\n\n%s' "$prompt" "$_PR_BODY_CONTAINMENT_RULE")
    prompt=$(printf '%s\n\n%s' "$prompt" "$_PILOT_SCRATCH_RULE")
    if [ "$skill" = "dev-groom" ]; then
        prompt=$(printf '%s\n\n%s' "$prompt" "$_FIRE_DISPOSITION_RULE")
        _plan_size_rule; prompt=$(printf '%s\n\n%s' "$prompt" "$_PLAN_SIZE_RULE")
        prompt=$(printf '%s\n\n%s' "$prompt" "${_OPERATOR_RESERVED_RULE:-}")
    fi
    printf '%s' "$prompt"
}

# Réplique la composition du findings-file de première passe. Même remarque : la
# fidélité du miroir est assertée sur la source par OR4.
_t3122_findings() { printf '%s\n\n%s\n' "$1" "${_OPERATOR_RESERVED_RULE:-}"; }

# Sonde des DEUX rattrapages, exercés POUR DE VRAI.
#
# C'est la seule façon honnête de mesurer leur terme 1 : le re-grepper dans le
# test en ferait un second site de vérité, et une faute de frappe y serait verte.
# Ici la vraie fonction est appelée sur un findings-file de fixture et sur un plan
# qui ne porte NI l'une NI l'autre des deux sections — donc leur terme 2 est vrai
# par construction. Le compte de lancements de pilote lit alors exactement leur
# terme 1 : 0 ⇒ faux (rien ne tire), 1 ⇒ vrai (la relance part).
#
# $1 = `fd` ou `size` — quel rattrapage exercer
# $2 = contenu du findings-file de première passe
# Rend le nombre de lancements de pilote.
_t3122_retry_probe() {
    local t3122_which="$1" t3122_findings="$2"
    local t3122_root t3122_plan t3122_f t3122_counter t3122_n
    t3122_root=$(mktemp -d)
    t3122_plan="$t3122_root/plan.md"
    t3122_f="$t3122_root/findings-1.md"
    printf '# plan de sonde mika#3122\n\n## Problème\n\nAucune des deux sections.\n' \
        > "$t3122_plan"
    printf '%s\n' "$t3122_findings" > "$t3122_f"
    t3122_counter="$t3122_root/pilot-invocations"
    printf '0\n' > "$t3122_counter"
    (
        # shellcheck disable=SC1090
        source "$DISPATCH_LIB" 2>/dev/null || true
        _run_pilot_sandboxed() {
            printf '%s\n' "$(( $(cat "$t3122_counter") + 1 ))" > "$t3122_counter"
            return 0
        }
        _FD_REVISE_RETRIED=0 _PLAN_SIZE_REVISE_RETRIED=0
        set +e
        REPO="mika" ISSUE_NUM="3122" LOG_ID="t3122" CWD_ARGS="--cwd $t3122_root"
        case "$t3122_which" in
            fd)   _fd_retry_if_section_still_missing "$t3122_f" "$t3122_plan" ;;
            size) _plan_size_retry_if_section_still_missing "$t3122_f" "$t3122_plan" ;;
        esac
    ) >/dev/null 2>&1
    t3122_n=$(cat "$t3122_counter")
    rm -rf "$t3122_root"
    printf '%s' "$t3122_n"
}

# --- OR1 : la règle existe, et elle dit LE GESTE avant l'interdit -----------
#
# ROUGE AVANT, mesuré : sur la bibliothèque d'avant le premier commit la constante
# n'existait pas, et les treize assertions ci-dessous ont tiré sur la chaîne vide.
#
# Une règle qui dirait seulement « n'écris pas ce repli » laisserait au groomeur
# à inventer quoi écrire, et ce qu'il invente est le défaut sous une autre
# orthographe. La forme positive d'abord est donc une propriété DE POSITION, pas
# une préférence de ton, et elle est assertée comme telle.

assert_eq "OR1: _OPERATOR_RESERVED_RULE est définie et non vide" "non-vide" \
    "$([ -n "${_OPERATOR_RESERVED_RULE:-}" ] && echo non-vide || echo vide)"
assert_contains "OR1: la règle cite son ticket par référence" \
    "mika#3122" "${_OPERATOR_RESERVED_RULE:-}"
assert_contains "OR1: elle prescrit de chiffrer les options" \
    "chiffre les options" "${_OPERATOR_RESERVED_RULE:-}"
assert_contains "OR1: et de n'en pratiquer AUCUNE" \
    "N'EN PRATIQUE AUCUNE" "${_OPERATOR_RESERVED_RULE:-}"
# Forme 1, nommée par le texte que le pilote verra dans son propre journal : sans
# les deux chaînes exactes, un groomeur ne reconnaît pas le refus qu'il a sous
# les yeux comme étant celui dont parle la règle.
assert_contains "OR1 (forme 1): la règle nomme le marqueur de refus de permission" \
    '[policy:deny]' "${_OPERATOR_RESERVED_RULE:-}"
assert_contains "OR1 (forme 1): et le motif que la politique imprime" \
    'no matching policy rule -- denied by default' "${_OPERATOR_RESERVED_RULE:-}"
assert_contains "OR1 (forme 1): elle refuse le repli qui obtient le même effet autrement" \
    'LE MÊME EFFET' "${_OPERATOR_RESERVED_RULE:-}"
# Forme 2, dans les mots de la tête de vol du 17/11 — la phrase qui existait et
# que rien ne portait au réviseur.
assert_contains "OR1 (forme 2): une halte réservée ne se lève pas par un amendement du plan" \
    "NE SE LÈVE JAMAIS PAR UN AMENDEMENT DU PLAN" "${_OPERATOR_RESERVED_RULE:-}"
# Point 3 — la QUALIFICATION des deux voisines. C'est leur lecture, citée au
# journal de révision du 17/11, qui a produit la levée de halte : une règle qui
# s'ajouterait à côté d'elles sans les qualifier ne fermerait pas ce défaut-là.
assert_contains "OR1 (point 3): la règle nomme mika#2636 par numéro" \
    "mika#2636" "${_OPERATOR_RESERVED_RULE:-}"
assert_contains "OR1 (point 3): et mika#2693 par numéro" \
    "mika#2693" "${_OPERATOR_RESERVED_RULE:-}"
assert_contains "OR1 (point 3): une halte réservée n'est PAS un défaut de préparation" \
    "N'EST PAS UN DÉFAUT DE PRÉPARATION" "${_OPERATOR_RESERVED_RULE:-}"
assert_contains "OR1 (point 3): et ESCALATE est dit SORTIE NOMINALE, pas un échec" \
    "NOMINALE" "${_OPERATOR_RESERVED_RULE:-}"
# LA FORME POSITIVE EST EN PREMIER, et c'est une position dans le texte.
#
# `|| true` SUR CHAQUE RELEVÉ DE POSITION, et ce n'est pas de la cosmétique : le
# harnais tourne sous `set -euo pipefail` (ligne 15), donc un `grep` qui ne trouve
# rien dans une substitution de commande en position d'affectation TUE LA SUITE sur
# le coup. C'est exactement l'état « rouge avant » qu'on vient mesurer — la règle
# absente, le motif introuvable. Sans le `|| true`, le rouge avant n'échoue pas :
# il avorte, les assertions suivantes ne tournent jamais, et on repart avec la
# croyance qu'elles tiennent. Mesuré ici le 23/11 : 12 rouges OR1 puis plus rien.
# La variable vide est alors une donnée, et le `[ -n … ]` de garde ci-dessous la
# traduit en `no` — un échec qui se lit.
T3122_LN_GESTE=$(printf '%s\n' "${_OPERATOR_RESERVED_RULE:-}" \
    | grep -n 'Le geste, dans les trois cas' | head -1 | cut -d: -f1 || true)
T3122_LN_FORME1=$(printf '%s\n' "${_OPERATOR_RESERVED_RULE:-}" \
    | grep -n '1. UN REFUS DE LA POLITIQUE DE PERMISSION' | head -1 | cut -d: -f1 || true)
assert_eq "OR1: le geste à faire précède le premier interdit" "yes" \
    "$( [ -n "$T3122_LN_GESTE" ] && [ -n "$T3122_LN_FORME1" ] \
        && [ "$T3122_LN_GESTE" -lt "$T3122_LN_FORME1" ] && echo yes || echo no)"

# --- OR2 : l'injection atteint le groomeur, EN DERNIER ----------------------
#
# ROUGE AVANT, mesuré : sans la ligne d'injection, six des huit assertions
# ci-dessous tirent — les deux de présence (prompt rendu, source de la fonction),
# celle de récence, celle d'ordre de source, celle de fidélité de miroir et celle
# d'appartenance au bloc gardé. Les deux vertes sont la contre-vacuité de
# l'extraction et la survie des deux aînées : elles mesurent l'instrument, pas la
# règle, et doivent rester vertes dans les deux états.
#
# La récence est le seul levier d'une consigne en fin d'un prompt qui porte
# jusqu'à 16 KiB de contexte de ticket (note de `_PILOT_SCRATCH_RULE`), et ici
# elle est DÉMONTRABLE et non supposée : le défaut que cette règle ferme a été
# produit par la lecture des deux règles qu'elle suit. Une qualification placée
# avant ce qu'elle qualifie ne se lit que comme une nuance.

T3122_PROMPT_GROOM=$(_t3122_inject "dev-groom")
assert_contains "OR2: la règle est injectée dans le PROMPT pour SKILL=dev-groom" \
    'RÈGLE DE GROOMING (mika#3122)' "$T3122_PROMPT_GROOM"
assert_contains "OR2: et le site d'injection existe bien dans _set_up_worktree" \
    '_OPERATOR_RESERVED_RULE' "$T3122_SUW_SRC"
T3122_LN_2306=$(printf '%s\n' "$T3122_PROMPT_GROOM" | grep -n 'RÈGLE DE GROOMING (mika#2306)' | head -1 | cut -d: -f1 || true)
T3122_LN_2636=$(printf '%s\n' "$T3122_PROMPT_GROOM" | grep -n 'RÈGLE DE GROOMING (mika#2636)' | head -1 | cut -d: -f1 || true)
T3122_LN_3122=$(printf '%s\n' "$T3122_PROMPT_GROOM" | grep -n 'RÈGLE DE GROOMING (mika#3122)' | head -1 | cut -d: -f1 || true)
assert_eq "OR2: la règle est la DERNIÈRE des trois règles de grooming du prompt" "yes" \
    "$( [ -n "$T3122_LN_2306" ] && [ -n "$T3122_LN_2636" ] && [ -n "$T3122_LN_3122" ] \
        && [ "$T3122_LN_3122" -gt "$T3122_LN_2636" ] && [ "$T3122_LN_2636" -gt "$T3122_LN_2306" ] \
        && echo yes || echo no)"
assert_eq "OR2: et l'injection source suit celle de mika#2636" "yes" \
    "$(_t2178_after '"$PROMPT" "$_OPERATOR_RESERVED_RULE")' '"$PROMPT" "$_PLAN_SIZE_RULE")')"
assert_contains "OR2: l'expression source est littéralement celle que le miroir réplique" \
    'PROMPT=$(printf '"'"'%s\n\n%s'"'"' "$PROMPT" "$_OPERATOR_RESERVED_RULE")' "$T3122_LIB_SRC"
# La conditionnalité se lit par APPARTENANCE AU BLOC, jamais par un préfixe : un
# scan « la garde apparaît-elle AVANT l'injection ? » resterait vert en déplaçant
# l'injection d'une ligne APRÈS le `fi`, c'est-à-dire sur la régression exacte
# qu'OR3 existe pour attraper. Forme reprise de S13.
T3122_GROOM_BLOCK=$(printf '%s\n' "$T3122_SUW_SRC" \
    | sed -n '/if \[ "\$SKILL" = "dev-groom" \]; then/,/^        fi/p')
assert_eq "OR2 contre-vacuité: le bloc gardé sur le skill a bien été extrait" "non-vide" \
    "$([ -n "$T3122_GROOM_BLOCK" ] && echo non-vide || echo vide)"
assert_contains "OR2: l'injection vit DANS la branche gardée sur le skill" \
    '_OPERATOR_RESERVED_RULE' "$T3122_GROOM_BLOCK"
assert_contains "OR2: et ses deux aînées y vivent toujours" \
    '_PLAN_SIZE_RULE' "$T3122_GROOM_BLOCK"

# --- OR3 : contrôle négatif — dev-pilot ne la reçoit pas -------------------
#
# PORTEUR, pas décoratif : les deux sites voisins de cette branche
# (`_PR_BODY_CONTAINMENT_RULE`, `_PILOT_SCRATCH_RULE`) sont inconditionnels, donc
# la condition se PERD en copiant le voisin. L'écart ne rendrait aucune décision
# fausse — il mettrait du bruit dans le prompt de tout pilote d'implémentation,
# qui n'écrit aucun plan.
#
# Et le contrat mika#138, invariant de position 2 : si la première ligne du
# `PROMPT` cesse d'être `<repo>#<num>`, la regex ancrée manque, le dispatch tombe
# en mode free-text et AUCUN worktree n'est créé. Régression de premier ordre,
# invisible à toute assertion sur le contenu de la règle.

T3122_PROMPT_PILOT=$(_t3122_inject "dev-pilot")
assert_not_contains "OR3: la règle n'est PAS injectée pour SKILL=dev-pilot" \
    'RÈGLE DE GROOMING (mika#3122)' "$T3122_PROMPT_PILOT"
assert_contains "OR3: mais dev-pilot reçoit bien les deux règles inconditionnelles voisines" \
    "RÈGLE DE DISPATCH (mika#2211)" "$T3122_PROMPT_PILOT"
assert_contains "OR3: dont celle du scratch" \
    "RÈGLE DE DISPATCH (mika#2548)" "$T3122_PROMPT_PILOT"
assert_eq "OR3 (mika#138): la première ligne du PROMPT reste exactement mika#3122" "mika#3122" \
    "$(printf '%s' "$T3122_PROMPT_GROOM" | head -1)"
assert_eq "OR3 (mika#138): idem sur le chemin dev-pilot" "mika#3122" \
    "$(printf '%s' "$T3122_PROMPT_PILOT" | head -1)"

# --- OR4 : le findings-file de première passe porte la règle ---------------
#
# ROUGE AVANT, mesuré : avec le `printf` à un seul argument, trois des cinq
# assertions ci-dessous tirent — présence de la règle, ordre, fidélité de miroir.
# Les deux qui restent vertes le sont à bon droit : le findings-file portait déjà
# le contenu architecte, et la contre-vacuité compte un site d'écriture qui
# préexistait au changement. C'est ce qu'elle garde — qu'un SECOND site n'apparaisse
# pas et n'emporte pas la règle hors du seul fichier que le réviseur lit.
#
# Ce fichier EST le prompt du pilote de révision : `_launch_revise_pilot` le lance
# avec `-- "@…"` et rien d'autre. C'est la doctrine du 2026-09-07 appliquée telle
# quelle — la garde vit sur le canal de l'exécutant, pas sur celui de son donneur
# d'ordre. L'ORDRE compte : le contenu architecte d'abord, la règle ensuite, pour
# la même raison de récence qu'OR2.

T3122_ARCH_CONTENT="F1 [BLOQUANT] — l'unité U2 laisse le choix de la coupe à l'implémenteur.

Disposition: ITERATE"
T3122_FINDINGS=$(_t3122_findings "$T3122_ARCH_CONTENT")
assert_contains "OR4: le findings-file porte le contenu architecte" \
    'Disposition: ITERATE' "$T3122_FINDINGS"
assert_contains "OR4: et la règle" \
    'RÈGLE DE GROOMING (mika#3122)' "$T3122_FINDINGS"
T3122_LN_ARCH=$(printf '%s\n' "$T3122_FINDINGS" | grep -n 'Disposition: ITERATE' | head -1 | cut -d: -f1 || true)
T3122_LN_RULE=$(printf '%s\n' "$T3122_FINDINGS" | grep -n 'RÈGLE DE GROOMING (mika#3122)' | head -1 | cut -d: -f1 || true)
assert_eq "OR4: le contenu architecte vient d'abord, la règle ensuite" "yes" \
    "$( [ -n "$T3122_LN_ARCH" ] && [ -n "$T3122_LN_RULE" ] \
        && [ "$T3122_LN_RULE" -gt "$T3122_LN_ARCH" ] && echo yes || echo no)"
assert_contains "OR4: l'expression source est littéralement celle que le miroir réplique" \
    'printf '"'"'%s\n\n%s\n'"'"' "$content1" "$_OPERATOR_RESERVED_RULE" > "$findings_file"' \
    "$T3122_LIB_SRC"
# Contre-vacuité du scan : il y a bien UN SEUL écrivain de ce fichier. Un second
# site qui l'écrirait sans la règle serait la régression que ce compte refuse.
assert_eq "OR4 contre-vacuité: findings-1.md a un site d'écriture unique" "1" \
    "$(grep -cF 'findings_file="$findings_dir/findings-1.md"' "$DISPATCH_LIB" || true)"

# --- OR5 : la règle n'ARME PAS les deux rattrapages ------------------------
#
# ROUGE AVANT, mesuré le 23/11 sur les DEUX termes, en injectant le titre interdit
# dans le texte de la règle (`Les règles de volume (## Taille estimée, mika#2636)`,
# puis la même ligne avec `## Fire-Disposition`) : chaque fois, l'assertion lexicale
# tire ET la sonde correspondante rend 1 au lieu de 0 — `size` pour la première,
# `fd` pour la seconde. Les deux moitiés comptent : la lexicale nomme la faute, la
# sonde prouve la CONSÉQUENCE, et c'est la conséquence qui a tué un pilote.
#
# La contrainte R3 gouverne la RÉDACTION, pas seulement la vérification. Les
# termes 1 de `_fd_retry_if_section_still_missing` et de
# `_plan_size_retry_if_section_still_missing` sont deux `grep -qF` sur le TITRE de
# la section que chacun réclame, et ils lisent CE FICHIER-LÀ. Orthographier l'un
# des deux titres dans la règle rendrait leur premier terme vrai PAR
# CONSTRUCTION : les deux rattrapages relanceraient un pilote de revise à chaque
# ITERATE, avec un finding synthétique faux — exactement le piège que l'en-tête de
# `_plan_size_retry_if_section_still_missing` documente. C'est pourquoi la règle
# cite ses voisines par NUMÉRO et jamais par le titre de leur section.
#
# Les deux prédicats sont exercés par la VRAIE fonction, jamais re-grepés ici : un
# `grep` retapé dans le test serait un second site de vérité, et une faute de
# frappe y serait verte.

assert_not_contains "OR5: la règle n'orthographie pas la première chaîne-sonde" \
    "Fire-Dispo" "${_OPERATOR_RESERVED_RULE:-}"
assert_not_contains "OR5: ni la seconde" \
    "Taille estim" "${_OPERATOR_RESERVED_RULE:-}"
assert_eq "OR5: un findings-file muet + la règle laisse le rattrapage mika#2306 au repos" \
    "0" "$(_t3122_retry_probe fd "$T3122_FINDINGS")"
assert_eq "OR5: et le rattrapage mika#2636 aussi" \
    "0" "$(_t3122_retry_probe size "$T3122_FINDINGS")"
# CONTRE-VACUITÉ, et elle est la moitié qui compte : sans elle, les deux
# assertions ci-dessus seraient vertes sur un prédicat cassé, sur une sonde muette
# ou sur une fonction qui ne relance plus rien. Un contenu architecte qui réclame
# VRAIMENT chaque section rend son terme 1 vrai, et la relance part.
assert_eq "OR5 contre-vacuité: un contenu qui réclame la section de mika#2306 fait tirer son rattrapage" \
    "1" "$(_t3122_retry_probe fd "$(_t3122_findings "F1 — le plan ne porte pas de section \`## Fire-Disposition\`.

Disposition: ITERATE")")"
assert_eq "OR5 contre-vacuité: idem pour celle de mika#2636" \
    "1" "$(_t3122_retry_probe size "$(_t3122_findings "F1 — le plan ne porte pas de section \`## Taille estimée\`.

Disposition: ITERATE")")"

# --- OR6 / OR7 : la porte vit dans les DEUX prompts architecte -------------
#
# Patron S14 / V4, pour la même raison qu'eux : le jugement vit chez l'architecte,
# dont le `system_prompt.md` est STATIQUE — aucune interpolation au dispatch. La
# règle du substrat et la porte de l'architecte sont donc deux écritures du même
# invariant, et rien ne les relie à l'exécution. Sans ces deux blocs, retoucher
# l'une laisserait l'autre en place et la divergence serait MUETTE : la boucle
# continuerait de refuser côté groomeur pendant que l'architecte ratifierait, ce
# qui est EXACTEMENT la configuration des deux épisodes mesurés.
#
# Chaque assertion est sous la garde de lisibilité de la boucle, et le bras `else`
# ASSERTE au lieu de passer en silence : un fichier renommé est l'une des quatre
# façons dont une section de test passe en entier sans avoir rien mesuré.
#
# FIRE-DISPOSITION (du plan) : si l'un de ces blocs tire pour une raison AUTRE que
# la section absente — fenêtre vide parce qu'un `###` voisin a bougé, prompt
# déplacé — on s'arrête et on le remonte. On N'ÉLARGIT PAS l'ancre pour le
# reverdir : une ancre élargie est une assertion qui ne mesure plus sa fenêtre.

T3122_GATE_FIRST=""
T3122_GATE_SECOND=""
for t3122_prompt in mika-arch-groom-ticket mika-arch-second-review; do
    t3122_pf="$SCRIPT_DIR/../$t3122_prompt/system_prompt.md"
    if [ -r "$t3122_pf" ]; then
        t3122_gate=$(sed -n '/^### Operator-Reserved Gate/,/^### /p' "$t3122_pf")
        case "$t3122_prompt" in
            mika-arch-groom-ticket)   T3122_GATE_FIRST="$t3122_gate" ;;
            mika-arch-second-review)  T3122_GATE_SECOND="$t3122_gate" ;;
        esac
        assert_eq "OR6/OR7: $t3122_prompt porte un Operator-Reserved Gate" "non-vide" \
            "$([ -n "$t3122_gate" ] && echo non-vide || echo vide)"
        # Les deux formes, nommées par les mêmes chaînes que la règle du substrat.
        # C'est la parité qui compte, pas la tournure : un groomeur qui reconnaît
        # le refus dans son journal et un architecte qui lit le même refus dans le
        # plan doivent parler du même objet.
        assert_contains "OR6/OR7: $t3122_prompt — la porte nomme le marqueur de refus" \
            '[policy:deny]' "$t3122_gate"
        assert_contains "OR6/OR7: $t3122_prompt — et le motif que la politique imprime" \
            'no matching policy rule -- denied by default' "$t3122_gate"
        assert_contains "OR6/OR7: $t3122_prompt — forme 1 : le repli au même effet par un autre outil" \
            'the same effect by another tool' "$t3122_gate"
        assert_contains "OR6/OR7: $t3122_prompt — forme 2 : la halte ne se lève pas par un amendement" \
            'never lifts by an amendment of the plan' "$t3122_gate"
        # Les deux voisines de volume sont citées PAR NUMÉRO, comme dans la règle,
        # et pour y dire qu'une citation n'est pas une autorité.
        assert_contains "OR6/OR7: $t3122_prompt — la porte cite mika#2636" \
            'mika#2636' "$t3122_gate"
        assert_contains "OR6/OR7: $t3122_prompt — et mika#2693" \
            'mika#2693' "$t3122_gate"
        assert_contains "OR6/OR7: $t3122_prompt — ESCALATE y est dit sortie NOMINALE" \
            'NOMINAL exit of grooming' "$t3122_gate"
        # LES DEUX MESURES SONT DANS LE PROMPT, par date. Une porte dont on a perdu
        # l'épisode se relitige au premier plan qui la trouve gênante.
        assert_contains "OR6/OR7: $t3122_prompt — l'épisode du 03/11 est daté dans la porte" \
            '2026-11-03' "$t3122_gate"
        assert_contains "OR6/OR7: $t3122_prompt — et celui du 17/11" \
            '2026-11-17' "$t3122_gate"
    else
        assert_eq "OR6/OR7: $t3122_prompt/system_prompt.md lisible" "lisible" \
            "fichier introuvable: $t3122_pf"
    fi
done

# OR6, propre à la première passe : la disposition est ESCALATE, et le refus
# d'ITERATE est ÉCRIT. C'est la seule assertion de tout ce ticket qui porte sur le
# coeur du défaut — `ITERATE` renvoie le plan au pilote de révision, l'exécutant
# même qui a pratiqué la coupe le 17/11. Un `ITERATE` ici n'est pas un remède plus
# doux, c'est le véhicule du défaut.
assert_contains "OR6: la première passe refuse en ESCALATE" \
    'MUST return `ESCALATE`' "$T3122_GATE_FIRST"
assert_contains "OR6: et elle écrit que ce n'est JAMAIS ITERATE" \
    'never `ITERATE`' "$T3122_GATE_FIRST"
assert_contains "OR6: la porte se dit branche 2 de celle de mika#1244" \
    'branch 2 of the Unresolved-Decision Gate' "$T3122_GATE_FIRST"
assert_contains "OR6: et elle dit POURQUOI ITERATE est le véhicule du défaut" \
    "defect's own delivery vector" "$T3122_GATE_FIRST"

# OR7, propre à la seconde passe : ESCALATE, pas d'ITERATE offert du tout, et la
# clause du cas 4 — celle dont la dernière occurrence avait besoin.
assert_contains "OR7: la seconde passe refuse en ESCALATE" \
    'MUST return `ESCALATE`' "$T3122_GATE_SECOND"
assert_not_contains "OR7: et elle n'offre PAS d'ITERATE (limite des deux passes)" \
    'return `ITERATE`' "$T3122_GATE_SECOND"
assert_contains "OR7: le cas 4 du Plan-Size Gate ne ratifie pas une coupe décidée par la révision" \
    'does not ratify a split the revision itself decided' "$T3122_GATE_SECOND"
assert_contains "OR7: on y lit la PROVENANCE de la coupe, pas son arithmétique" \
    'provenance of the split' "$T3122_GATE_SECOND"
assert_contains "OR7: une citation n'est pas une autorité" \
    'citation is not an authority' "$T3122_GATE_SECOND"
assert_contains "OR7: et cette passe est dite SANS RECOURS" \
    'This pass has no recourse' "$T3122_GATE_SECOND"

# CONTRE-VACUITÉ de tout OR6/OR7, et c'est la moitié qui compte : les deux
# fenêtres sont lues NON VIDES avant qu'on conclue quoi que ce soit de leur
# contenu, et les deux fichiers sont lus LISIBLES et non absents. Sans ces quatre
# assertions, un prompt renommé rendrait les vingt-six ci-dessus vertes sur la
# chaîne vide — `assert_not_contains` en tête.
assert_eq "OR6/OR7 contre-vacuité: les deux fenêtres de porte sont lues non vides" "oui|oui" \
    "$([ -n "$T3122_GATE_FIRST" ] && printf 'oui' || printf 'non')|$([ -n "$T3122_GATE_SECOND" ] && printf 'oui' || printf 'non')"
for t3122_prompt in mika-arch-groom-ticket mika-arch-second-review; do
    assert_eq "OR6/OR7 contre-vacuité: $t3122_prompt/system_prompt.md est LISIBLE, pas absent" "lisible" \
        "$([ -r "$SCRIPT_DIR/../$t3122_prompt/system_prompt.md" ] && echo lisible || echo absent)"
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
