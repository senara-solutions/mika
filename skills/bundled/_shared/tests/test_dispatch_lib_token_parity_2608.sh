#!/bin/bash
# La parité par site du callout `Plan` et les scans anti-copie — extrait de
# test-dispatch-lib.sh par mika#3178, vol 5.
# La parité PAR SITE des deux lecteurs bash et ses contrôles négatifs
# (mika#2608, AC3/AC4) ; le scan anti-copie des tables de tier 2 (mika#2194
# vol 5, AC4) ; celui des motifs de tier 1 (mika#2194 vol 6, AC4) ; et
# l'inventaire du jeton dans `canonical-tokens.tsv`, fermé à UNE entrée
# (mika#2608 R6).
#
# Plage d'origine : lignes 11403–12249 de skills/bundled/_shared/test-dispatch-lib.sh
# à la base 305885cd. Corps et queue extraits par `sed -n 'N,Mp'` (mika#3178
# D1(a), permission claude-pilot#325) : mot pour mot par construction.
set -euo pipefail
_SUITE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-dispatch-lib-suite.sh
source "$_SUITE_DIR/lib-dispatch-lib-suite.sh"
# `_fixture_setup` / `_fixture_cleanup` (agrégat l. 2826, famille 4) : le site 1
# de mika#2608 clone un dépôt fixture pour y committer les plans du corpus. Sans
# elles la suite meurt en `command not found` au premier cas — nommé à
# l'exécution. La bibliothèque du vol 2 les porte déjà et ne contient aucune
# assertion : la sourcer ne change aucun compteur.
# shellcheck source=lib-dispatch-lib-groom-gate-fixtures.sh
source "$_SUITE_DIR/lib-dispatch-lib-groom-gate-fixtures.sh"
# ============================================================================
# mika#2608 — PARITÉ PAR SITE (AC3) et ses contrôles négatifs (AC4)
# ============================================================================
#
# Le bloc mika#2194 ci-dessus exerce `_extract_plan_path`, c'est-à-dire le canal.
# Il ne dit RIEN des deux sites que la phase 2 bascule : un site qui cesserait
# d'appeler le canal — ou qui rétablirait son ancienne expression — le laisserait
# entièrement vert. C'est l'exigence propre à l'AC3, et c'est ce que ces deux
# passages mesurent.
#
# Les deux sites posent des questions différentes, donc chacun a sa forme :
#
#   SITE 2 (`_set_up_worktree`, le `elif`) — question BOOLÉENNE. Le site est un
#   `elif` au milieu d'une fonction de ~400 lignes qu'on ne peut pas appeler
#   isolément (elle `fetch`, `worktree add`, `gh issue view`…), donc ce qui est
#   exercé est l'EXPRESSION que le site porte, extraite de sa source. Le
#   contrôle négatif est ce qui rend ça honnête : il réintroduit le `grep -qE`
#   d'avant la bascule et EXIGE que la parité rougisse.
#
#   SITE 1 (`_committed_plan_on_branch`) — question de CHEMIN. Celui-là est
#   appelable, et il est exercé pour de vrai : contre un clone fixture où le plan
#   du corps est réellement committé sur la branche.
#
# Chaque passage nomme son compte de cas et ÉCHOUE sur zéro (anti-vacuité) : une
# parité verte sur zéro cas est le mode de panne que R4 nomme, et c'est le seul
# que ni l'un ni l'autre des lecteurs ne verrait tout seul.

echo ""
echo "Test: mika#2608 — parité PAR SITE des deux lecteurs bascules"
echo "------------------------------------------------------------"

if [ -z "$MIKA_BIN" ] || [ "$M2194_DECLARED" -eq 0 ]; then
    mika_bin_or_skip "mika#2608 parité par site" || true
else
    # ── SITE 2 — le prédicat booléen du `elif`, lu DANS la source du site.
    #
    # L'expression est extraite plutôt que recopiée : une copie littérale ici
    # resterait verte le jour où le site changerait, ce qui est exactement la
    # classe que ce ticket ferme. `M2608_SITE2_EXPR` est donc la ligne réelle.
    M2608_WT_SRC=$(sed -n '/^_set_up_worktree()/,/^}/p' "$DISPATCH_LIB")
    M2608_SITE2_EXPR=$(printf '%s\n' "$M2608_WT_SRC" \
        | grep -E '^[[:space:]]*elif .*_extract_plan_path' | head -1)

    assert_eq "mika#2608 (site 2, anti-vacuité): le \`elif\` délègue au canal" "yes" \
        "$(if [ -n "$M2608_SITE2_EXPR" ]; then printf 'yes'; else printf 'no'; fi)"

    # Le prédicat du site, isolé dans une fonction qui reproduit sa forme exacte
    # — `>/dev/null 2>&1`, donc seul le code de sortie décide.
    m2608_site2_predicate() { _extract_plan_path "$1" >/dev/null 2>&1; }

    M2608_S2_CASES=0
    M2608_S2_BAD=0
    while IFS=$'\t' read -r m_file m_rc m_raw m_norm m_parity m_phase; do
        case "$m_file" in ''|'#'*) continue ;; esac
        [ -n "${m_rc:-}" ] || continue
        [ "$m_phase" = "both" ] || continue
        m_body_file="$M2194_CORPUS/$m_file"
        [ -f "$m_body_file" ] || continue
        m_body=$(cat "$m_body_file")
        M2608_S2_CASES=$((M2608_S2_CASES + 1))

        # La colonne `rc` du TSV EST la réponse booléenne attendue : le site
        # écrit sa ligne de journal si et seulement si un callout a été lu.
        m2608_got=0
        m2608_site2_predicate "$m_body" || m2608_got=1
        m2608_want=$([ "$m_rc" = "0" ] && printf 0 || printf 1)
        if [ "$m2608_got" != "$m2608_want" ]; then
            echo "    ✗ site 2 / $m_file — attendu booléen=$m2608_want, lu $m2608_got"
            M2608_S2_BAD=$((M2608_S2_BAD + 1))
        fi
    done < "$M2194_TSV"

    assert_eq "mika#2608 (site 2): le booléen du \`elif\` == la colonne rc du TSV" \
        "0" "$M2608_S2_BAD"
    assert_eq "mika#2608 (site 2): le passage nomme son compte de cas (non nul)" "yes" \
        "$(if [ "$M2608_S2_CASES" -gt 0 ]; then printf 'yes'; else printf 'no'; fi)"
    echo "    → mika#2608 site 2 : $M2608_S2_CASES cas exercés"

    # ── CONTRÔLE NÉGATIF DU SITE 2 (AC4) — la mutation DOIT rougir.
    #
    # Le `grep -qE` d'avant la bascule, réintroduit. Il accepte
    # `gate-non-plan-path.md` (il n'exige pas `docs/plans/`) et
    # `gate-double-space.md` (son motif s'arrête avant l'espace), là où le canal
    # les refuse — donc la parité rougit sur au moins ces deux cas. Sans ce
    # contrôle, « la parité mesure le site » serait indistinguable de « la parité
    # rougit sur tout » ET de « la parité ne regarde rien » (classe mika#2205).
    m2608_site2_mutant() { grep -qE -- '^> - \*\*Plan:\*\*' <<<"$1"; }
    M2608_S2_MUT_BAD=0
    while IFS=$'\t' read -r m_file m_rc m_raw m_norm m_parity m_phase; do
        case "$m_file" in ''|'#'*) continue ;; esac
        [ -n "${m_rc:-}" ] || continue
        [ "$m_phase" = "both" ] || continue
        m_body_file="$M2194_CORPUS/$m_file"
        [ -f "$m_body_file" ] || continue
        m_body=$(cat "$m_body_file")
        m2608_got=0
        m2608_site2_mutant "$m_body" || m2608_got=1
        m2608_want=$([ "$m_rc" = "0" ] && printf 0 || printf 1)
        [ "$m2608_got" = "$m2608_want" ] || M2608_S2_MUT_BAD=$((M2608_S2_MUT_BAD + 1))
    done < "$M2194_TSV"

    assert_eq "mika#2608 (site 2, contrôle négatif): la mutation du lecteur fait rougir la parité" \
        "yes" "$(if [ "$M2608_S2_MUT_BAD" -gt 0 ]; then printf 'yes'; else printf "no ($M2608_S2_MUT_BAD écarts)"; fi)"
    echo "    → mika#2608 site 2 mutant : $M2608_S2_MUT_BAD écarts (doit être > 0)"

    # ── SITE 1 — `_committed_plan_on_branch`, exercé POUR DE VRAI contre un
    #    clone fixture où les plans du corpus sont réellement committés.
    #
    #    Un seul clone pour tous les cas : `_fixture_setup` clone un dépôt git,
    #    donc un clone par corps coûterait une vingtaine de clones pour aucune
    #    isolation utile — le site ne mute rien dans l'arbre.
    #
    #    `ISSUE_NUM=''` désactive la liaison mika#2034 : elle a ses douze cas
    #    fonctionnels à elle, et ce qui est mesuré ici est le chemin que le site
    #    rend, pas la réfutation par en-tête.
    # Rend `"<écarts> <cas>"` sur STDOUT et ses messages d'écart sur STDERR.
    #
    # Les deux moitiés de cette signature sont des pièges mesurés à
    # l'implémentation, et ce sont les mêmes deux que `_plan_provenance` documente
    # en production dans dispatch-lib : un appel en substitution de commande
    # tourne dans un SOUS-SHELL, donc (a) une assignation de variable globale
    # faite ici ne remonte PAS chez l'appelant — le compte de cas lisait 0, et
    # l'anti-vacuité rougissait sur un passage qui avait pourtant tout exercé —
    # et (b) tout ce qui va sur stdout est capturé, donc un message d'écart y
    # atterrissait DANS le compte, que `[` refusait ensuite comme non entier.
    # D'où : les deux nombres voyagent par la valeur de retour, et les messages
    # par stderr.
    m2608_site1_corpus_parity() { # $1 = étiquette (pour le message d'écart)
        local label="$1" bad=0 cases=0
        local m_file m_rc m_raw m_norm m_parity m_phase m_body out rc

        while IFS=$'\t' read -r m_file m_rc m_raw m_norm m_parity m_phase; do
            case "$m_file" in ''|'#'*) continue ;; esac
            [ -n "${m_rc:-}" ] || continue
            [ "$m_phase" = "both" ] || continue
            [ -f "$M2194_CORPUS/$m_file" ] || continue
            m_body=$(cat "$M2194_CORPUS/$m_file")
            cases=$((cases + 1))

            rc=0
            out=$(ISSUE_NUM='' _committed_plan_on_branch \
                "$FIXTURE_CLONE" "fix/2608/site1" "$m_body" "mika" 2>/dev/null) || rc=$?

            if [ "$m_rc" = "0" ]; then
                if [ "$rc" -ne 0 ] || [ "$out" != "$m_norm" ]; then
                    echo "    ✗ $label / $m_file — attendu rc=0 '$m_norm', lu rc=$rc '$out'" >&2
                    bad=$((bad + 1))
                fi
            else
                if [ "$rc" -eq 0 ]; then
                    echo "    ✗ $label / $m_file — attendu un refus, lu rc=0 '$out'" >&2
                    bad=$((bad + 1))
                fi
            fi
        done < "$M2194_TSV"

        # Le RETOUR À LA LIGNE est load-bearing : ce fichier tourne sous
        # `set -euo pipefail`, et `read` rend 1 sur une ligne non terminée — donc
        # un `printf` sans `\n` tuait le script entier au milieu de ce bloc, sans
        # résumé et sans aucune assertion en échec. Mesuré à l'implémentation.
        printf '%s %s\n' "$bad" "$cases"
    }

    _fixture_setup
    if ! _assert_fixture_is_local; then
        SKIPPED=$((SKIPPED + 1))
        echo "  ⊘ SKIP mika#2608 parité site 1 — fixture non locale."
    else
        git -C "$FIXTURE_CLONE" checkout -q -b fix/2608/site1
        mkdir -p "$FIXTURE_CLONE/docs/plans"

        # Les plans que le corpus nomme, aux chemins NORMALISÉS, plus le
        # `README.md` qui EST le faux positif latent de M3 : sans lui, le
        # contrôle négatif du site 1 ne pourrait pas diverger — l'ancien `sed`
        # extrairait `README.md` et `cat-file -t` ne rendrait pas `blob`, donc le
        # mutant refuserait comme le site, et la mutation se lirait comme
        # inoffensive alors qu'en production tout dépôt a un README.
        echo "# readme, pas un plan" > "$FIXTURE_CLONE/README.md"
        while IFS=$'\t' read -r m_file m_rc m_raw m_norm m_parity m_phase; do
            case "$m_file" in ''|'#'*) continue ;; esac
            [ "$m_rc" = "0" ] || continue
            [ "$m_phase" = "both" ] || continue
            mkdir -p "$FIXTURE_CLONE/$(dirname "$m_norm")"
            printf '# plan de corpus (aucun en-tête d'"'"'issue)\n' > "$FIXTURE_CLONE/$m_norm"
        done < "$M2194_TSV"
        # Et les deux chemins que SEUL l'ancien `sed` extrait : ils doivent
        # résoudre pour que la mutation soit visible plutôt que masquée par un
        # `cat-file` négatif.
        printf '# plan de corpus\n' > "$FIXTURE_CLONE/docs/plans/2026-09-30-001-fix-2608-deux-espaces-plan.md"
        git -C "$FIXTURE_CLONE" add -A >/dev/null 2>&1
        git -C "$FIXTURE_CLONE" commit -q -m "corpus plans for the site-1 parity pass"
        git -C "$FIXTURE_CLONE" push -q origin fix/2608/site1

        # Les écarts du passage NOMINAL doivent être visibles (stderr non
        # masqué) : ce sont eux qu'un mainteneur lira si la parité casse.
        read -r M2608_S1_BAD M2608_S1_CASES < <(m2608_site1_corpus_parity "site 1")

        assert_eq "mika#2608 (site 1): le chemin rendu == la colonne \`normalized\` du TSV" \
            "0" "$M2608_S1_BAD"
        assert_eq "mika#2608 (site 1): le passage nomme son compte de cas (non nul)" "yes" \
            "$(if [ "$M2608_S1_CASES" -gt 0 ]; then printf 'yes'; else printf 'no'; fi)"
        echo "    → mika#2608 site 1 : $M2608_S1_CASES cas exercés"

        # ── CONTRÔLE NÉGATIF DU SITE 1 (AC4) — la mutation DOIT rougir.
        #
        # `_extract_plan_path` est remplacée par le `sed` d'avant la bascule,
        # puis le VRAI site est rappelé : la mutation traverse le site réel, donc
        # ce qui est attesté est bien que la parité mesure CE SITE et pas
        # seulement le canal. Restauration par re-sourcing plutôt que par `eval`.
        #
        # Une mutation à la fois (leçon mika#2277) : seul l'extracteur change,
        # `cat-file`, la liaison et la normalisation restent ceux de production.
        _extract_plan_path() {
            local p
            p=$(printf '%s\n' "$1" \
                | sed -n 's/^> - \*\*Plan:\*\* *`\([^`]*\)`.*/\1/p' | head -1)
            [ -n "$p" ] || return 1
            printf '%s\n' "$p"
        }
        # Ici stderr EST masqué : les écarts sont ATTENDUS, et les afficher ferait
        # lire onze lignes `✗` sur une passe dont l'échec serait le vert.
        read -r M2608_S1_MUT_BAD _ \
            < <(m2608_site1_corpus_parity "site 1 MUTANT (attendu: des écarts)" 2>/dev/null)
        # shellcheck source=dispatch-lib.sh
        source "$DISPATCH_LIB" 2>/dev/null || true

        assert_eq "mika#2608 (site 1, contrôle négatif): la mutation du lecteur fait rougir la parité" \
            "yes" "$(if [ "$M2608_S1_MUT_BAD" -gt 0 ]; then printf 'yes'; else printf "no ($M2608_S1_MUT_BAD écarts)"; fi)"
        echo "    → mika#2608 site 1 mutant : $M2608_S1_MUT_BAD écarts (doit être > 0)"

        # La restauration a bien eu lieu : sans cette assertion, un re-sourcing
        # raté laisserait le mutant en place pour la suite du fichier — et le
        # motif dominant du harnais est `source … || true`, donc l'échec serait
        # muet (limite que la phase 1 nomme déjà).
        assert_contains "mika#2608: le canal est restauré après le contrôle négatif" \
            "mika plan-callout --body-file" "$(declare -f _extract_plan_path)"

        _fixture_cleanup
    fi
fi

# ── R5 — le scan anti-copie, étendu de UNE fonction à TOUT dispatch-lib.
#
# Le scan de mika#2120 couvrait `_detect_plan_on_branch` seule. Après la
# bascule, plus aucun site de dispatch-lib ne doit **lire** le callout : le
# lecteur est en Rust, et un second motif écrit ici rejouerait exactement la
# divergence que ce ticket ferme.
#
# ── PREMIER PIÈGE, déjà mesuré deux fois dans ce dépôt (mika#2050 sur le
#    Signal S, mika#2201 § R4) : ce fichier CITE le motif dans ses commentaires
#    de doctrine. Le prédicat porte donc sur les lignes de COMMANDE,
#    commentaires retirés d'abord — sans quoi il serait rouge à la naissance,
#    donc désarmé.
#
# ── SECOND PIÈGE, trouvé en exécutant ce scan : dispatch-lib **écrit** aussi le
#    callout (`_write_canonical_callout`, qui compose le corps d'issue que le
#    grooming publie). L'écrivain n'est pas un lecteur, et l'accuser rendrait ce
#    scan rouge sur du code sain — donc désarmé, donc inutile.
#
#    Ce n'est PAS une allowlist d'exemption : c'est la définition de la
#    population. Le TSV de mika#2201 fait déjà exactement cette distinction en
#    ne déclarant que des *sites de match*. La doctrine « on route, on
#    n'allowliste pas » porte sur les lecteurs ; un écrivain n'a rien à router.
#
#    Le discriminant est donc la présence d'un OUTIL DE LECTURE sur la même
#    ligne. Limite nommée : un futur lecteur écrit par expansion de paramètre
#    (`${body##*Plan:}`) passerait sous ce prédicat. Le test Rust
#    `mika2194_aucun_motif_de_callout_hors_de_ce_module` couvre l'autre moitié
#    de l'arbre, et c'est ensemble qu'ils bornent la classe.
M2194_CMD_LINES=$(grep -v '^[[:space:]]*#' "$DISPATCH_LIB" || true)
M2194_EXTRACT_SRC_EARLY=$(sed -n '/^_extract_plan_path()/,/^}/p' "$DISPATCH_LIB")

# L'aiguille couvre les DEUX écritures du motif — le littéral `**Plan:**` et sa
# forme échappée pour une regex `\*\*Plan:\*\*`. La première version de ce scan
# ne portait que la première, donc elle n'aurait PAS vu revenir le `grep -oP`
# qu'elle existe pour refuser : son propre contrôle négatif l'a montré.
M2194_NEEDLE='Plan:(\\)?\*(\\)?\*'
M2194_READER='grep|sed|awk|=~|case[[:space:]]|expr[[:space:]]'

# L'aiguille est un PARAMÈTRE depuis le vol 6 de mika#2194, et non une copie du
# pipeline : le scan de tier 1 (plus bas, AC4) pose la même question sur une
# autre aiguille. Le recopier créerait deux lecteurs de « quelles lignes de
# commande LISENT ce motif » — précisément la classe que ce ticket migre. Le
# corps, le discriminant et la sémantique de retour sont inchangés.
m2194_read_sites() { # $1 = aiguille ERE ; lit sur stdin, rend le compte des lignes de LECTURE
    grep -v '^[[:space:]]*#' \
        | grep -E -- "$1" \
        | grep -Ec -- "$M2194_READER" || true
}

# ── L'assertion est désormais un ZÉRO, et ce zéro est DEVENU atteignable.
#
#    La phase 1 comptait deux parce qu'elle gardait délibérément deux lecteurs,
#    et son commentaire disait pourquoi un zéro aurait été « rouge à la
#    naissance, donc désarmé ». La phase 2 (mika#2608) retire ces deux lecteurs :
#    `_committed_plan_on_branch` et le `elif` de `_set_up_worktree` délèguent
#    tous deux à `_extract_plan_path`. L'inventaire fermé devient donc le zéro
#    que R5 demandait — ce n'est pas un durcissement gratuit, c'est la forme que
#    le scan aurait prise si la phase 1 avait pu la prendre.
#
#    Le zéro rend les TROIS contrôles de bonne foi ci-dessous PLUS nécessaires,
#    pas moins : ce sont eux qui distinguent « zéro lecteur » de « le prédicat ne
#    regarde rien » (classe mika#2205), et sur un zéro il n'y a plus de
#    population positive pour le faire à leur place.
M2194_READ_COUNT=$(printf '%s\n' "$M2194_CMD_LINES" | m2194_read_sites "$M2194_NEEDLE")
assert_eq "mika#2608 (R7): ZÉRO lecteur bash du callout — les deux de phase 2 ont migré" \
    "0" "$M2194_READ_COUNT"

# Et ce sont bien ces deux-là qui ont migré : un zéro global ne dit pas lesquels,
# et une fonction qui aurait cessé d'exister satisferait le zéro sans avoir
# migré. Les deux assertions de la phase 1 s'INVERSENT plutôt que de disparaître.
M2194_COMMITTED_SRC=$(sed -n '/^_committed_plan_on_branch()/,/^}/p' "$DISPATCH_LIB")
assert_eq "mika#2608 (R7): _committed_plan_on_branch ne lit plus le motif" "0" \
    "$(printf '%s\n' "$M2194_COMMITTED_SRC" | m2194_read_sites "$M2194_NEEDLE")"
assert_contains "mika#2608 (R7): …et elle délègue au canal" \
    "_extract_plan_path" "$M2194_COMMITTED_SRC"
M2194_WORKTREE_SRC=$(sed -n '/^_set_up_worktree()/,/^}/p' "$DISPATCH_LIB")
assert_eq "mika#2608 (R7): _set_up_worktree ne lit plus le motif" "0" \
    "$(printf '%s\n' "$M2194_WORKTREE_SRC" | m2194_read_sites "$M2194_NEEDLE")"
assert_contains "mika#2608 (R7): …et son \`elif\` délègue au canal" \
    "_extract_plan_path" "$M2194_WORKTREE_SRC"

# Et le site que ce ticket bascule n'en est PLUS un : c'est le livrable de R3.
assert_eq "mika#2194 (R5): _extract_plan_path ne lit plus le motif" "0" \
    "$(printf '%s\n' "$M2194_EXTRACT_SRC_EARLY" | m2194_read_sites "$M2194_NEEDLE")"

# Contrôle de bonne foi n°1 : sur une fixture portant le motif ÉCHAPPÉ en
# position de lecture, le prédicat DOIT accuser. Sans lui, « aucun site » est
# indistinguable de « le prédicat ne regarde rien » (classe mika#2205) — et ce
# scan est précisément celui que R5 élargit, donc son inertie coûterait le
# livrable.
M2194_FX_PCRE='    path=$(printf "%s\n" "$body" | grep -oP "^> - \*\*Plan:\*\* `\K[^`]+")'
assert_eq "mika#2194 (R5, contrôle négatif a): le prédicat accuse un PCRE échappé" "1" \
    "$(printf '%s\n' "$M2194_FX_PCRE" | m2194_read_sites "$M2194_NEEDLE")"

# Contrôle de bonne foi n°2 : la forme NON échappée aussi (un `case` sur le
# littéral, la façon dont un futur lecteur bash le plus simple s'écrirait).
M2194_FX_LITERAL='    case "$body" in *"> - **Plan:**"*) printf yes ;; esac'
assert_eq "mika#2194 (R5, contrôle négatif b): le prédicat accuse un littéral lu" "1" \
    "$(printf '%s\n' "$M2194_FX_LITERAL" | m2194_read_sites "$M2194_NEEDLE")"

# Contrôle de bonne foi n°3 — celui qui borne la population : l'ÉCRIVAIN du
# callout porte le motif et ne doit PAS être accusé. Sans ce contrôle, la
# réparation tentante serait d'élargir le prédicat jusqu'à ce qu'il n'attrape
# plus rien.
M2194_FX_WRITER='> - **Plan:** \`${plan_relpath}\` (committed on branch @ \`${head_sha}\`)'
assert_eq "mika#2194 (R5, contrôle négatif c): l'écrivain du callout est hors population" "0" \
    "$(printf '%s\n' "$M2194_FX_WRITER" | m2194_read_sites "$M2194_NEEDLE")"

# Et l'anti-vacuité de la population elle-même : le motif DOIT encore apparaître
# dans dispatch-lib. Le seuil passe de 3 à 1 avec la phase 2, et cette
# population est désormais L'ÉCRIVAIN SEUL — `_write_canonical_callout`, qui
# compose le corps d'issue que le grooming publie. Elle est NOMMÉE parce qu'un
# jeton entièrement disparu (renommage du callout, écrivain retiré) rendrait
# zéro offender, donc un vert sur rien : le zéro de R7 ne vaut que si le motif
# existe encore quelque part.
M2194_NEEDLE_COUNT=$(printf '%s\n' "$M2194_CMD_LINES" | grep -cE -- "$M2194_NEEDLE" || true)
assert_eq "mika#2608 (R7, anti-vacuité a): le motif a une population non vide (l'écrivain)" "yes" \
    "$(if [ "$M2194_NEEDLE_COUNT" -ge 1 ]; then printf 'yes'; else printf "no ($M2194_NEEDLE_COUNT)"; fi)"
# Et c'est bien l'écrivain, nommé : un compte non nul porté par un lecteur qui
# serait revenu satisferait l'anti-vacuité tout en cassant R7, et les deux
# assertions se contrediraient sans que rien ne dise laquelle croire.
M2194_WRITER_SRC=$(sed -n '/^_write_canonical_callout()/,/^}/p' "$DISPATCH_LIB")
# Le filtre intermédiaire est matérialisé plutôt qu'enchaîné : `grep -qE` sort au
# premier match, et sous `pipefail` l'EPIPE du producteur serait promu (mika#2055,
# mika#3130). `|| true` parce que `grep -v` rend 1 sur un filtrage total.
M2194_WRITER_NOCOMMENT=$(printf '%s\n' "$M2194_WRITER_SRC" | grep -v '^[[:space:]]*#' || true)
assert_eq "mika#2608 (R7, anti-vacuité b): la population est l'écrivain _write_canonical_callout" "yes" \
    "$(if grep -qE -- "$M2194_NEEDLE" <<<"$M2194_WRITER_NOCOMMENT"; then printf 'yes'; else printf 'no'; fi)"

# Et le contrôle positif que le scan a bien vu le fichier : un dispatch-lib
# introuvable rendrait zéro ligne de commande, donc zéro offender, donc un vert
# sur rien.
assert_eq "mika#2194 (R5, anti-vacuité c): le scan a lu des lignes de commande" "yes" \
    "$(if [ "$(printf '%s\n' "$M2194_CMD_LINES" | wc -l)" -gt 100 ]; then printf 'yes'; else printf 'no'; fi)"

# Un seul lecteur : `_extract_plan_path` délègue, et `_detect_plan_on_branch`
# ne reporte pas sa propre extraction (l'assertion de mika#2120, conservée).
M2194_EXTRACT_SRC=$(sed -n '/^_extract_plan_path()/,/^}/p' "$DISPATCH_LIB")
assert_eq "mika#2194: _extract_plan_path a bien été trouvée (guards the guard)" "yes" \
    "$(if [ -n "$M2194_EXTRACT_SRC" ]; then printf 'yes'; else printf 'no'; fi)"
assert_contains "mika#2194: _extract_plan_path délègue à la sous-commande" \
    "mika plan-callout --body-file" "$M2194_EXTRACT_SRC"
assert_not_contains "mika#2194: _extract_plan_path ne porte plus de PCRE" \
    "grep -oP" "$M2194_EXTRACT_SRC"
# Le corps passe par un FICHIER : un argument ré-introduirait la classe de
# panne de portée de guillemets dans le geste qui prétend la fermer.
assert_contains "mika#2194: le corps passe par un fichier temporaire" \
    "mktemp" "$M2194_EXTRACT_SRC"

# Les trois codes de sortie sont traités, et `≥2` ne devient pas un PLAN_PATH
# vide — c'est le livrable d'AC4.
M2194_DETECT_SRC=$(sed -n '/^_detect_plan_on_branch()/,/^}/p' "$DISPATCH_LIB")
assert_contains "mika#2194 (AC4): _detect_plan_on_branch distingue le code ≥2" \
    '_plan_rc" -ge 2' "$M2194_DETECT_SRC"
assert_contains "mika#2194 (AC4): le refus est nommé plutôt que silencieux" \
    "REFUSED (plan-callout, mika#2194)" "$M2194_DETECT_SRC"
# Le motif voyage jusqu'au RESULT : le stderr d'avant-pilote est perdu sur un
# dispatch qui réussit (classe mika#2050), et ce refus laisse le dispatch
# réussir. Une surface que personne ne lit reproduirait le défaut du Signal M.
assert_contains "mika#2194: le refus atteint le RESULT du callback" \
    "_PLAN_CALLOUT_REFUSAL" "$M2194_DETECT_SRC"
M2194_DELIVER_SRC=$(sed -n '/^_deliver_callback()/,/^}/p' "$DISPATCH_LIB")
assert_contains "mika#2194: _deliver_callback annexe le refus" \
    "_annex_plan_callout_refusal" "$M2194_DELIVER_SRC"

# ============================================================================
# mika#2194 vol 5 (AC4) — le scan anti-copie des TABLES DE TIER 2
# ============================================================================
#
# Ce que le scan ci-dessus borne, c'est le motif du callout. Celui-ci borne
# l'autre table que le vol 5 retire : les paraphrases du tier 2, qui vivaient
# dans `_parse_disposition_fuzzy` et `_parse_verdict_fuzzy` — déclarées
# TEMPORAIRES au vol 3, donc explicitement en attente de ce retrait. Leur foyer
# unique est désormais `arch_paraphrase::paraphrase`, avec son corpus doré.
#
# Pourquoi un scan et pas la seule disparition des deux fonctions : une fonction
# retirée ne garantit rien sur ses littéraux. Le mode de rechute n'est pas « la
# fonction revient » — personne ne la réécrira sous son nom — c'est « quelqu'un
# recopie trois lignes de la table à l'endroit où il en a besoin », exactement ce
# que le vol 3 a vu arriver une fois.
#
# La population : les lignes de COMMANDE de `dispatch-lib.sh`, commentaires
# retirés d'abord. La doctrine de ce fichier cite abondamment les tiers et doit
# pouvoir continuer — c'est le corps qu'on mesure, jamais la prose qui le décrit.
#
# ── CINQ DES QUINZE CHAÎNES DE LA TABLE SONT ÉCARTÉES PAR NOM, avec leur raison.
#
#    `escalate`, `fundamental`, `revise`, `proceed` et `dispatch` sont des mots
#    courants de ce fichier (`dispatch` y est partout : c'est son nom). Une
#    assertion qui les inclurait serait ROUGE À LA NAISSANCE, donc désarmée dans
#    la semaine — et une garde désarmée est pire qu'une garde absente, parce
#    qu'elle se lit comme une garde. Les dix qui restent sont les
#    DISCRIMINANTES : des locutions de paraphrase d'architecte, qu'aucun autre
#    besoin de ce fichier n'a de raison d'écrire.
M2194_T2_NEEDLES=(
    "human review"
    "cannot proceed"
    "out of scope for"
    "needs revision"
    "another pass"
    "address the following"
    "concerns that require"
    "ship it"
    "good to go"
    "plan is clean"
)

# ── UNE exception PAR VALEUR, et elle s'auto-nettoie.
#
#    `human review` subsiste une fois sur une ligne de commande, dans le `RESULT`
#    que `_halt_groom` compose : « Verdict: ESCALATE — human review required. »
#    C'est une chaîne PRODUITE, pas un motif LU — l'inverse exact de ce que le
#    scan refuse. L'exception est par valeur et non par fichier ni par fonction
#    (doctrine mika#1804 / mika#2309), et l'assertion ci-dessous la rend
#    AUTO-NETTOYANTE : le jour où `_halt_groom` cesse d'écrire cette ligne,
#    l'exception rougit et on la retire. Le geste qui la rend inutile est celui
#    qui la fait expirer.
M2194_T2_EXCEPTION='Verdict: ESCALATE — human review required.'

m2194_t2_offenders() { # rend le compte des lignes de commande portant une paraphrase
    local needle count=0 n
    for needle in "${M2194_T2_NEEDLES[@]}"; do
        n=$(printf '%s\n' "$M2194_CMD_LINES" \
            | grep -vF -- "$M2194_T2_EXCEPTION" \
            | grep -ciF -- "$needle" || true)
        count=$((count + n))
    done
    printf '%s' "$count"
}

assert_eq "mika#2194 (AC4): aucune paraphrase de tier 2 ne subsiste dans dispatch-lib.sh" \
    "0" "$(m2194_t2_offenders)"

assert_eq "mika#2194 (AC4): l'exception \`human review\` a encore son écrivain (auto-nettoyage)" \
    "1" "$(printf '%s\n' "$M2194_CMD_LINES" | grep -cF -- "$M2194_T2_EXCEPTION" || true)"

# Contrôle de bonne foi POSITIF : sur une fixture qui recopie trois lignes de la
# table, le prédicat DOIT accuser. Sur un zéro il n'y a plus aucune population
# pour le dire à sa place, et « zéro paraphrase » se lit exactement comme « le
# prédicat ne regarde rien » (classe mika#2205).
M2194_T2_FX='        *"ship it"*|*"good to go"*|*"plan is clean"*) printf READY ;;'
M2194_T2_FX_HITS=0
for m2194_needle in "${M2194_T2_NEEDLES[@]}"; do
    M2194_T2_FX_HITS=$((M2194_T2_FX_HITS + $(printf '%s\n' "$M2194_T2_FX" | grep -ciF -- "$m2194_needle" || true)))
done
assert_eq "mika#2194 (AC4, contrôle positif): le prédicat accuse une table recopiée" \
    "3" "$M2194_T2_FX_HITS"

# ── LE TERME D'ANTI-VACUITÉ, mesuré sur une révision IMMUABLE.
#
#    Sans lui, un zéro et un prédicat aveugle se lisent pareil : si les dix
#    chaînes n'étaient jamais des paraphrases de ce fichier, le zéro serait vrai
#    sans rien mesurer. La population positive est donc prise dans l'arbre
#    d'AVANT le retrait — `593a745c5`, le vol 4, un commit mergé : les dix
#    chaînes y sont, sur des lignes de commande, dans les deux fonctions fuzzy.
#    Le jour où elles n'y sont plus, c'est que l'assertion a cessé de mesurer son
#    objet, et elle rougit.
#
#    La révision peut être INACCESSIBLE sans être fautive : `actions/checkout`
#    clone à `fetch-depth: 1`, et l'objet n'est alors pas dans le dépôt. On
#    distingue les deux cas — révision absente ⇒ SKIP qui se dit, révision
#    présente mais vidée de ses chaînes ⇒ rouge. Confondre les deux donnerait soit
#    une CI rouge sur rien, soit un vert acheté par un clone peu profond.
M2194_T2_PRESWITCH_REV='593a745c5'
if ! git cat-file -e "${M2194_T2_PRESWITCH_REV}:skills/bundled/_shared/dispatch-lib.sh" 2>/dev/null; then
    SKIPPED=$((SKIPPED + 1))
    echo "  ⊘ SKIP mika#2194 (AC4, anti-vacuité) — la révision pre-switch ${M2194_T2_PRESWITCH_REV} n'est pas dans ce clone."
    echo "    Un clone à 'fetch-depth: 1' n'a pas l'objet ; l'absence de la révision"
    echo "    n'est pas l'absence des chaînes, et seule la seconde doit rougir."
    echo "    Remède : git fetch --unshallow (ou fetch-depth: 0 dans le workflow)."
else
    M2194_T2_OLD=$(git show "${M2194_T2_PRESWITCH_REV}:skills/bundled/_shared/dispatch-lib.sh" \
        | grep -v '^[[:space:]]*#' || true)
    # La taille de la population est DITE : une anti-vacuité qui rougit sans
    # nommer ce qu'elle a lu envoie chercher la cause dans la mauvaise moitié.
    echo "    → mika#2194 (AC4): $(printf '%s\n' "$M2194_T2_OLD" | wc -l) lignes de commande lues dans ${M2194_T2_PRESWITCH_REV}"
    # `grep -ciF` et non `grep -qiF` : sous `set -o pipefail`, un `-q` ferme le
    # tube au premier match, `printf` meurt sur SIGPIPE, et le pipeline rend 141
    # — donc le `if` lit FAUX sur les chaînes PRÉSENTES. Mesuré ici le
    # 2026-11-02 : les dix comptaient zéro sur une population de 5 670 lignes.
    # C'est la classe de panne que ce ticket existe pour sortir du bash, et elle
    # mord jusque dans le test qui l'énonce.
    M2194_T2_OLD_COVERED=0
    for m2194_needle in "${M2194_T2_NEEDLES[@]}"; do
        if [ "$(printf '%s\n' "$M2194_T2_OLD" | grep -ciF -- "$m2194_needle" || true)" -gt 0 ]; then
            M2194_T2_OLD_COVERED=$((M2194_T2_OLD_COVERED + 1))
        fi
    done
    # Les DIX, pas « au moins une » : un seuil bas laisserait neuf chaînes cesser
    # d'être des paraphrases sans que personne ne l'apprenne.
    assert_eq "mika#2194 (AC4, anti-vacuité): les dix chaînes étaient bien dans ${M2194_T2_PRESWITCH_REV}" \
        "10" "$M2194_T2_OLD_COVERED"
fi

# Et les deux fonctions qui portaient la table ne sont plus définies du tout —
# ce que la sentinelle de bascule ne dit pas : elle compte des délégations, pas
# des absences.
assert_eq "mika#2194 (AC4): _parse_disposition_fuzzy n'est plus définie" "no" \
    "$(if declare -f _parse_disposition_fuzzy >/dev/null 2>&1; then printf 'yes'; else printf 'no'; fi)"
assert_eq "mika#2194 (AC4): _parse_verdict_fuzzy n'est plus définie" "no" \
    "$(if declare -f _parse_verdict_fuzzy >/dev/null 2>&1; then printf 'yes'; else printf 'no'; fi)"

# ============================================================================
# mika#2194 vol 6 (AC4) — le scan anti-copie des MOTIFS DE TIER 1
# ============================================================================
#
# Le scan ci-dessus borne la table du tier 2. Celui-ci borne l'autre moitié
# d'AC4 : les lecteurs de forme `Disposition:` / `Verdict:` que le vol 5 a
# retirés de `_parse_disposition` et `_parse_verdict`. Leur foyer unique est
# désormais `arch_disposition::decide` (`canonical-tokens.tsv:257-262`).
#
# RIEN d'autre dans l'arbre ne tient cette absence, et les trois choses qui en
# ont l'air n'en sont pas : `scripts/check-canonical-tokens.sh:181` porte sur la
# TYPOGRAPHIE (règle L4, espace insécable), l'assertion de `_detect_plan_on_branch`
# plus haut est COMPORTEMENTALE sur `$RESULT`, et le scan de portée de module de
# `plan_callout` lit une source RUST.
#
# ── L'AIGUILLE COUVRE LES DEUX ÉCRITURES DU MOTIF — piège 3 du § 5 de la
#    doctrine (`dispatch-lib-migration.md:453-456`), déjà payé une fois sur le
#    callout. Les deux écritures ne se recouvrent PAS : un littéral contigu
#    (`Disposition:`) et une alternation en source (`(Verdict|Disposition)`).
#    Mesuré le 2026-11-02, discriminant appliqué : sur `HEAD` le littéral compte
#    0 et l'alternation 1 ; sur la révision pre-switch `593a745c5`, 4 et 1. Une
#    aiguille au seul littéral vaudrait zéro aujourd'hui et resterait VERTE si un
#    tier 1 revenait sous forme tolérante à l'emphase — exactement le défaut que
#    le piège 3 documente comme déjà payé.
#
#    Le `:` est EXIGÉ, et c'est une mesure et non un confort : `Fire-Disposition`
#    (`dispatch-lib.sh:10330`, `grep -qF`) est un vrai lecteur, portant le mot
#    `Disposition`, sur une ligne de commande. Relâcher au mot nu le ferait
#    rougir sur du code sain, donc désarmer le scan dans la semaine.
#
#    SENSIBLE À LA CASSE, et ce choix ne porte RIEN aujourd'hui : les deux jetons
#    sont canoniquement capitalisés (`canonical-tokens.tsv:257-258`) et les deux
#    variantes rendent le même verdict une fois le discriminant appliqué. Dit ici
#    pour qu'un futur lecteur ne le croie pas mesuré sur un écart. Sans le
#    discriminant, l'insensible ramasserait 4 artefacts d'affectation de variable
#    (`${_BRANCH_REUSE_VERDICT:-}`, `${disposition:-UNPARSED}`, …) : élargir la
#    population sans élargir la classe de défaut.
M2194_T1_NEEDLE='Disposition:|Verdict:|\(Verdict\|Disposition\)'

# ── UNE exception, PAR VALEUR, avec son ticket — et elle s'auto-nettoie.
#
#    `_second_pass_explicit_iterate` (`dispatch-lib.sh:11060`) est un lecteur de
#    forme tier 1, en bash, CONSERVÉ PAR DÉCISION : AC1 de mika#2641 exclut
#    nommément ITERATE du périmètre de relance, parce que `_parse_verdict` n'a
#    aucun bras ITERATE et qu'une seconde passe qui écrit `Disposition: ITERATE`
#    est une objection LISIBLE et non un illisible. Sa doctrine est au
#    commentaire 11047-11057 de dispatch-lib, et il a deux appelants de
#    production.
#
#    L'énoncé d'AC4 au corps du ticket (« aucun motif de tier 1 ou 2 ne subsiste
#    dans dispatch-lib.sh ») est donc LITTÉRALEMENT FAUX sur ce lecteur, et
#    l'écart est déclaré plutôt que résolu en silence. Rétrécir l'aiguille pour
#    atteindre un zéro littéral serait choisir le NOMBRE plutôt que la
#    CONSÉQUENCE — la faute que mika#2309 refuse sur les budgets d'appel et que
#    mika#1804 a redite sur les couleurs du landing, et celle que le bearing de
#    Prime du 2026-11-02 vient de corriger sur AC5. Le scan NOMME ce lecteur
#    plutôt que de le rencontrer.
#
#    L'exception retire de la population le CORPS DE LA FONCTION NOMMÉE, et non
#    une ligne littérale : c'est l'identité stable à travers un reformatage de la
#    regex.
M2194_T1_EXCEPTION='_second_pass_explicit_iterate'
M2194_T1_EXC_LINES=$(sed -n "/^${M2194_T1_EXCEPTION}()/,/^}/p" "$DISPATCH_LIB" \
    | grep -v '^[[:space:]]*#' | grep -E -- "$M2194_T1_NEEDLE" || true)

m2194_t1_offenders() { # rend le compte des lecteurs de tier 1, exception nommée retirée
    # `grep -vxF` sur une chaîne MULTILIGNE : chaque ligne du corps devient un
    # motif à ligne entière. Le garde-fou sur le vide n'est pas décoratif — avec
    # une exception vide, `grep -vxF -- ''` retirerait les lignes vides de la
    # population, donc un compte juste pour une mauvaise raison.
    if [ -n "$M2194_T1_EXC_LINES" ]; then
        printf '%s\n' "$M2194_CMD_LINES" \
            | grep -vxF -- "$M2194_T1_EXC_LINES" \
            | m2194_read_sites "$M2194_T1_NEEDLE"
    else
        printf '%s\n' "$M2194_CMD_LINES" | m2194_read_sites "$M2194_T1_NEEDLE"
    fi
}

assert_eq "mika#2194 (AC4): aucun lecteur de tier 1 hors l'exception nommée dans dispatch-lib.sh" \
    "0" "$(m2194_t1_offenders)"

# ── PÉREMPTION DE L'EXCEPTION. Le corps de la fonction doit exister et porter
#    EXACTEMENT UN lecteur de l'aiguille. Trois façons de devenir stale, et les
#    trois rougissent : mika#2641 migre vers le moteur (corps vide), la fonction
#    est renommée (corps vide), un second lecteur est ajouté dans ce corps
#    (compte à 2). Le geste qui rend l'exception inutile est celui qui la fait
#    expirer — et ce jour-là on la retire, l'assertion zéro tenant seule.
assert_eq "mika#2194 (AC4): l'exception mika#2641 porte exactement un lecteur (auto-nettoyage)" \
    "1" "$(printf '%s\n' "$M2194_T1_EXC_LINES" | m2194_read_sites "$M2194_T1_NEEDLE")"

# ── CONTRÔLE DE BONNE FOI POSITIF, sur fixture : les QUATRE formes de lecteur
#    que le vol 5 a retirées (lignes 9965, 9974, 10047 et 10064 de la révision
#    pre-switch). Le prédicat doit en compter 4. Sur un zéro il n'y a plus aucune
#    population pour le dire à sa place, et « zéro lecteur » se lirait exactement
#    comme « le prédicat ne regarde rien » (classe mika#2205).
M2194_T1_FX=(
    "    result=\$(printf '%s' \"\$text\" | grep -oE 'Disposition:[[:space:]]*(READY|ITERATE|ESCALATE)' \\"
    "    verdict_keyword=\$(printf '%s' \"\$text\" | grep -oE 'Verdict:[[:space:]]*(GROOMED|ESCALATE)' \\"
    "    result=\$(printf '%s' \"\$text\" | grep -oE 'Verdict:[[:space:]]*(GROOMED|ESCALATE)' \\"
    "        | grep -oE 'Disposition:[[:space:]]*(READY|ITERATE|ESCALATE)' \\"
)
assert_eq "mika#2194 (AC4, contrôle positif): le prédicat accuse les quatre lecteurs retirés" \
    "4" "$(printf '%s\n' "${M2194_T1_FX[@]}" | m2194_read_sites "$M2194_T1_NEEDLE")"

# ── LES DEUX CONTRÔLES NÉGATIFS QUI ÉPINGLENT LE DESSIN DE L'AIGUILLE. Ce sont
#    eux qui la rendent non substituable par un littéral nu, et ils rougissent si
#    quelqu'un la rétrécit — ou la relâche au mot.
#
#    (a) un tier 1 revenu sous forme TOLÉRANTE À L'EMPHASE — donc SANS
#        `Disposition:` contigu — EST compté. C'est la seconde écriture du § 2,
#        celle qu'une aiguille au seul littéral laisserait passer en silence.
M2194_T1_FX_EMPHASE='    grep -qE "^[[:space:]>*_]*(Verdict|Disposition)[*_]*:[[:space:]]*READY"'
assert_eq "mika#2194 (AC4, contrôle négatif a): un lecteur tolérant à l'emphase est compté" \
    "1" "$(printf '%s\n' "$M2194_T1_FX_EMPHASE" | m2194_read_sites "$M2194_T1_NEEDLE")"

#    (b) `Fire-Disposition` n'est PAS compté : vrai lecteur, vrai outil de
#        lecture, portant le mot `Disposition` — mais sans `:` contigu. C'est la
#        mesure qui justifie que l'aiguille garde son `:`.
M2194_T1_FX_FIREDISP="    grep -qF -- 'Fire-Disposition' \"\$first_pass_findings\" 2>/dev/null || return 0"
assert_eq "mika#2194 (AC4, contrôle négatif b): Fire-Disposition est hors population" \
    "0" "$(printf '%s\n' "$M2194_T1_FX_FIREDISP" | m2194_read_sites "$M2194_T1_NEEDLE")"

# ── LE TERME D'ANTI-VACUITÉ, mesuré sur la même révision IMMUABLE que le scan de
#    tier 2 ci-dessus. Les quatre lecteurs retirés par le vol 5 y sont, sur des
#    lignes de commande, dans les deux fonctions fuzzy — plus le lecteur mika#2641
#    qui existait déjà, d'où CINQ. Le jour où ils n'y sont plus, c'est que
#    l'assertion a cessé de mesurer son objet, et elle rougit.
#
#    Même mécanique que le bloc de tier 2 : `git cat-file -e` d'abord, SKIP qui
#    se dit si le clone est shallow (`actions/checkout` à `fetch-depth: 1` n'a
#    pas l'objet), et jamais `grep -q` dans la mesure — sous `set -o pipefail` un
#    `-q` ferme le tube au premier match, `printf`/`git show` meurt sur SIGPIPE
#    et le pipeline rend 141, donc le `if` lit FAUX sur des chaînes PRÉSENTES.
if ! git cat-file -e "${M2194_T2_PRESWITCH_REV}:skills/bundled/_shared/dispatch-lib.sh" 2>/dev/null; then
    SKIPPED=$((SKIPPED + 1))
    echo "  ⊘ SKIP mika#2194 (AC4 tier 1, anti-vacuité) — la révision pre-switch ${M2194_T2_PRESWITCH_REV} n'est pas dans ce clone."
    echo "    Un clone à 'fetch-depth: 1' n'a pas l'objet ; l'absence de la révision"
    echo "    n'est pas l'absence des lecteurs, et seule la seconde doit rougir."
    echo "    Remède : git fetch --unshallow (ou fetch-depth: 0 dans le workflow)."
else
    M2194_T1_OLD_COUNT=$(git show "${M2194_T2_PRESWITCH_REV}:skills/bundled/_shared/dispatch-lib.sh" \
        | m2194_read_sites "$M2194_T1_NEEDLE")
    # CINQ, et pas « au moins un » : un seuil bas laisserait quatre des cinq
    # cesser d'être des lecteurs sans que personne ne l'apprenne.
    assert_eq "mika#2194 (AC4 tier 1, anti-vacuité): les cinq lecteurs étaient bien dans ${M2194_T2_PRESWITCH_REV}" \
        "5" "$M2194_T1_OLD_COUNT"
fi

# ── La forme des deux enveloppes, et le canal du refus (AC3).
#
# Même grille que `_extract_plan_path` ci-dessus, parce que c'est la même
# doctrine : le corps par FICHIER (classe de portée de guillemets cpp#157), les
# trois codes de sortie traités, et le refus qui ATTEINT le `RESULT` — un stderr
# d'avant-pilote est perdu sur un dispatch qui réussit (classe mika#2050), et ce
# refus laisse précisément le dispatch réussir.
for m2194_fn in _parse_disposition _parse_verdict; do
    M2194_W_SRC=$(declare -f "$m2194_fn")
    assert_eq "mika#2194 (vol 5): $m2194_fn est définie" "yes" \
        "$(if [ -n "$M2194_W_SRC" ]; then printf 'yes'; else printf 'no'; fi)"
    assert_contains "mika#2194 (vol 5): $m2194_fn délègue à la sous-commande" \
        "mika arch-disposition" "$M2194_W_SRC"
    assert_contains "mika#2194 (vol 5): $m2194_fn passe la réponse par un fichier" \
        "mktemp" "$M2194_W_SRC"
    assert_contains "mika#2194 (vol 5, AC3): $m2194_fn nomme son refus sur le code ≥2" \
        "_arch_disposition_refuse" "$M2194_W_SRC"
    assert_contains "mika#2194 (vol 5): $m2194_fn écrit encore le canal fuzzy" \
        "_DISPOSITION_FUZZY_FILE" "$M2194_W_SRC"
done
assert_contains "mika#2194 (vol 5, AC3): le refus porte le motif nommé" \
    "REFUSED (arch-disposition, mika#2194)" "$(declare -f _arch_disposition_refuse)"
assert_contains "mika#2194 (vol 5, AC3): _deliver_callback annexe le refus du lecteur" \
    "_annex_arch_disposition_refusal" "$M2194_DELIVER_SRC"
# Le fichier de refus est nettoyé par le trap, comme son jumeau fuzzy : deux
# canaux `$`-suffixés, un seul endroit qui les retire.
assert_contains "mika#2194 (vol 5): le trap de sortie nettoie le fichier de refus" \
    "_ARCH_DISPOSITION_REFUSAL_FILE" "$(declare -f _dispatch_lib_exit_trap)"

# ── AC3 par le COMPORTEMENT, aux deux polarités, dans le même bloc (revue du vol 5).
#
# Les assertions ci-dessus lisent le SOURCE : elles disent que les enveloppes
# nomment le refus, pas qu'un refus traverse réellement le `$(...)` jusqu'au
# `RESULT`. Ici `mika` est remplacé par une fonction du shell, ce qui exerce le
# vrai chemin des enveloppes sans dépendre du binaire, donc sans porte de SKIP :
#   - polarité positive : le moteur sort à 3. Jeton vide, enveloppe à 0 (le
#     contrat de retour que les trois appelants lisent sous errexit), motif
#     `subcommand_error` dans le fichier de refus ;
#   - polarité négative : le moteur lit un jeton. Jeton rendu, fichier de refus
#     ABSENT. Sans elle, « refuse quand il faut » et « refuse toujours » se
#     liraient pareil.
# Chaque cas tourne dans un sous-shell, pour que la fonction `mika` ne masque pas
# le binaire dans la suite du fichier.
for m2194_fn in _parse_disposition _parse_verdict; do
    M2194_REFUSED=$(
        mika() { return 3; }
        rm -f "$_ARCH_DISPOSITION_REFUSAL_FILE"
        m2194_rc=0
        m2194_tok=$(printf 'Disposition: READY\nVerdict: GROOMED\n' | "$m2194_fn" 2>/dev/null) || m2194_rc=$?
        printf 'tok=[%s] rc=%s refus=[%s]' "$m2194_tok" "$m2194_rc" \
            "$(cat "$_ARCH_DISPOSITION_REFUSAL_FILE" 2>/dev/null || true)"
        rm -f "$_ARCH_DISPOSITION_REFUSAL_FILE"
    )
    assert_contains "mika#2194 (vol 5, AC3+): $m2194_fn sur moteur en échec rend un jeton vide" \
        "tok=[] rc=0" "$M2194_REFUSED"
    assert_contains "mika#2194 (vol 5, AC3+): $m2194_fn sur moteur en échec écrit le motif nommé" \
        "refus=[subcommand_error: la sous-commande" "$M2194_REFUSED"

    M2194_SAIN=$(
        mika() { printf 'READY\n1a\n'; return 0; }
        rm -f "$_ARCH_DISPOSITION_REFUSAL_FILE"
        m2194_rc=0
        m2194_tok=$(printf 'Disposition: READY\n' | "$m2194_fn" 2>/dev/null) || m2194_rc=$?
        printf 'tok=[%s] rc=%s refus=%s' "$m2194_tok" "$m2194_rc" \
            "$(if [ -e "$_ARCH_DISPOSITION_REFUSAL_FILE" ]; then printf 'present'; else printf 'absent'; fi)"
        rm -f "$_ARCH_DISPOSITION_REFUSAL_FILE"
    )
    assert_eq "mika#2194 (vol 5, AC3-): $m2194_fn sur réponse saine ne refuse rien" \
        "tok=[READY] rc=0 refus=absent" "$M2194_SAIN"
done

# L'annexe, par le comportement : le motif atteint le `RESULT` une fois et une
# seule (idempotence, deux appels), et un `RESULT` sans refus en attente sort
# intact (polarité négative).
M2194_ANNEXE=$(
    printf '%s' 'subcommand_error: sonde' > "$_ARCH_DISPOSITION_REFUSAL_FILE"
    RESULT="corps du résultat"
    _annex_arch_disposition_refusal
    _annex_arch_disposition_refusal
    rm -f "$_ARCH_DISPOSITION_REFUSAL_FILE"
    printf '%s' "$RESULT"
)
assert_eq "mika#2194 (vol 5, AC3+): l'annexe porte le motif dans le RESULT, une seule fois" \
    "1" "$(grep -cF -- 'REFUSED (arch-disposition, mika#2194) subcommand_error: sonde' <<<"$M2194_ANNEXE" || true)"
assert_contains "mika#2194 (vol 5, AC3+): l'annexe garde le corps du RESULT" \
    "corps du résultat" "$M2194_ANNEXE"
M2194_ANNEXE_VIDE=$(
    rm -f "$_ARCH_DISPOSITION_REFUSAL_FILE"
    RESULT="corps du résultat"
    _annex_arch_disposition_refusal
    printf '%s' "$RESULT"
)
assert_eq "mika#2194 (vol 5, AC3-): sans refus en attente, l'annexe laisse le RESULT intact" \
    "corps du résultat" "$M2194_ANNEXE_VIDE"

# ============================================================================
# mika#2608 R6 — l'inventaire du jeton dans `canonical-tokens.tsv`, fermé à UNE
# ============================================================================
#
# Pourquoi cette assertion existe, et pourquoi aucune garde mika#2201 ne la
# remplace : `canonical-tokens-survey.sh --check` ne vérifie qu'UNE direction —
# tout site strict de l'arbre est déclaré — et son propre commentaire nomme ce
# qu'il laisse passer, mot pour mot : « a row whose file and symbol both still
# exist but which no longer reads the token ». Les deux fonctions bascules
# EXISTENT encore, donc `mika2201_every_declared_symbol_still_exists` serait
# resté vert sur deux lignes devenues fausses. La lecture naïve de l'AC5 — « les
# deux gardes sont vertes » — n'était donc pas une preuve.
#
# La direction générale « toute ligne déclarée matche encore » est REFUSÉE avec
# sa mesure par le survey lui-même : le TSV porte légitimement des lignes qu'il
# ne peut pas produire (une alternance `(?i)`, un palier flou, un lecteur par
# `contains`), et la comparer ainsi ferait rougir le build sur des lignes
# CORRECTES — 14 fausses contre 2 vraies, mesuré. D'où une assertion bornée AU
# JETON plutôt qu'une comparaison à deux sens.
M2608_TOKENS_TSV="$SCRIPT_DIR/../../../scripts/canonical-tokens.tsv"

assert_eq "mika#2608 (R6, anti-vacuité): le TSV des jetons canoniques existe" "yes" \
    "$(if [ -f "$M2608_TOKENS_TSV" ]; then printf 'yes'; else printf 'no'; fi)"

if [ -f "$M2608_TOKENS_TSV" ]; then
    # Les lignes de DÉCLARATION du jeton, commentaires exclus : le fichier cite
    # le jeton dans sa prose de doctrine (y compris pour dire ce qui a migré),
    # donc un compte sur le fichier entier serait faux dans les deux sens.
    M2608_PLAN_ROWS=$(grep -v '^[[:space:]]*#' "$M2608_TOKENS_TSV" \
        | grep -cF -- '> - **Plan:**	' || true)
    assert_eq "mika#2608 (R6): EXACTEMENT une ligne déclarée pour le jeton \`> - **Plan:**\`" \
        "1" "$M2608_PLAN_ROWS"

    # Et c'est bien celle-là : un compte de un porté par une autre ligne
    # satisferait l'inventaire tout en déclarant le mauvais site.
    M2608_PLAN_SITE=$(grep -v '^[[:space:]]*#' "$M2608_TOKENS_TSV" \
        | grep -F -- '> - **Plan:**	' | cut -f3)
    assert_eq "mika#2608 (R6): et c'est le lecteur unique, plan_callout.rs::PLAN_CALLOUT_RE" \
        "crates/mika-agent/src/plan_callout.rs::PLAN_CALLOUT_RE" "$M2608_PLAN_SITE"

    # Les deux sites bascules ne doivent plus être déclarés pour CE jeton. Un
    # zéro global ne le dirait pas : ils restent légitimement déclarés pour
    # d'autres jetons, donc le test porte sur la conjonction (jeton, site).
    M2608_STALE_ROWS=$(grep -v '^[[:space:]]*#' "$M2608_TOKENS_TSV" \
        | grep -F -- '> - **Plan:**	' \
        | grep -cE 'dispatch-lib\.sh::(_committed_plan_on_branch|_set_up_worktree)' || true)
    assert_eq "mika#2608 (R6): aucune ligne du jeton ne déclare plus un site bascule" \
        "0" "$M2608_STALE_ROWS"

    # Contrôle de bonne foi : le prédicat DOIT accuser une ligne remise. Sans
    # lui, « aucun site bascule » est indistinguable de « le prédicat ne regarde
    # rien » — et la tabulation de séparation est exactement le genre de détail
    # dont une faute rendrait ce scan muet (classe mika#2205).
    M2608_FX_STALE_ROW='> - **Plan:**	B	skills/bundled/_shared/dispatch-lib.sh::_set_up_worktree	exact:literal'
    assert_eq "mika#2608 (R6, contrôle négatif): le prédicat accuse une ligne bascule remise" "1" \
        "$(printf '%s\n' "$M2608_FX_STALE_ROW" \
            | grep -F -- '> - **Plan:**	' \
            | grep -cE 'dispatch-lib\.sh::(_committed_plan_on_branch|_set_up_worktree)' || true)"
fi

# --- Summary ---

echo ""
echo "========================================"
echo "Results: $PASS passed, $FAIL failed, SKIPPED: $SKIPPED"
echo "========================================"

if [ "$FAIL" -gt 0 ]; then
    exit 1
fi
exit 0
