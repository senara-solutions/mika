#!/bin/bash
# La borne PAR VOL du Plan-Size Gate, et la porte qui la MESURE — extrait de
# test-dispatch-lib.sh par mika#3178, vol 6.
# mika#2693 livre la seconde borne, dérivée du plafond de TOURS et non des
# lignes, aux deux portes qui en DÉCIDENT (V1–V6) ; mika#2701 livre PORTE 3,
# celle qui la mesure sur la ligne `plan_size_estimate` du dispatch (W1–W7).
#
# DEUX FAMILLES, UN FICHIER, et c'est une mesure, non un confort. Le lien est
# BIDIRECTIONNEL : le détecteur X1 de mika#2693 (agrégat l. 14581-14582) scanne
# une fenêtre de `"$0"` qui vit dans la section mika#2701, et mika#2701 appelle
# `_t2693_bound_probe`, définie par mika#2693. Aucun ordre d'extraction en deux
# fichiers ne le dénoue, et re-cibler le détecteur réécrirait une assertion, ce
# que le périmètre de mika#3178 interdit.
#
# CE QUE LA FENÊTRE ÉLARGIE NE CHANGE PAS. Trois lectures de `"$0"` (agrégat
# l. 14405, 14412, 14581), portant quatre assertions, vont du bandeau
# `# mika#2693` au premier bandeau `# mika#2641` qui suit. Ici aucun bandeau
# `# mika#2641` ne suit : la fenêtre court jusqu'à la fin du fichier et relit la
# section mika#2701 une seconde fois. Les quatre prédicats sont des
# contre-vacuités et des comptes-à-zéro, que l'élargissement ne peut pas faire
# basculer — vérifié au lancement de cette suite, FAIL = 0.
#
# Plages d'origine : lignes 13911–14618 (mika#2693) puis 15135–16423
# (mika#2701) de skills/bundled/_shared/test-dispatch-lib.sh à la base 1d86254e
# — la famille mika#2641 (14619–15134), partie au vol 5, les sépare. Corps et
# queue extraits par `sed -n 'N,Mp'` (mika#3178 D1(a), permission
# claude-pilot#325) : mot pour mot par construction.
set -euo pipefail
_SUITE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-dispatch-lib-suite.sh
source "$_SUITE_DIR/lib-dispatch-lib-suite.sh"
# `_t2636_field` (agrégat l. 13172, famille 18, partie au vol 5) est lue par les
# deux sections ; `_t2178_after` et `_mika2496_logical_invocations` le sont aussi.
# shellcheck source=lib-dispatch-lib-shared-probes-fixtures.sh
source "$_SUITE_DIR/lib-dispatch-lib-shared-probes-fixtures.sh"
# ===========================================================================
# mika#2693 — la SECONDE borne du Plan-Size Gate est PAR VOL, et en TOURS
#
# Le 2026-10-14, trois vols sont morts au plafond de tours EN PASSANT la borne
# par PR de mika#2636 : mika#2683 (832 estimées, 1 432 réelles, mort au tour 201
# dans `ce-simplify-code`), mika#2654 (880/1 160, 201), mika#2687 vol 1
# (443/994, 151). Le travail tenait dans le vol — dernier commit de travail à
# t171, t177, t136 — mais pas la FIN DE PIPELINE, qui coûte des TOURS et non des
# lignes. Et la contrainte dépend du plafond DU ticket : 150 par défaut, 200 avec
# `loop-substrate`.
#
# Les deux bornes cohabitent, et la plus serrée mord. Celle de mika#2636 reste
# intacte : S1–S18 et S13-bis doivent passer SANS UNE LIGNE MODIFIÉE (AC4).
#
# V1 résolveur et paliers · V2 AC3, deux bornes selon le label · V3 co-location
# et non-impression · V4 parité des deux prompts architecte (AC2) · V5 règle
# injectée et format prescrit en forme · V6 anti-vacuité.
# ===========================================================================

echo ""
echo 'Test: mika#2693 — la borne PAR VOL, dérivée du plafond de tours (V1–V6)'
echo "-----------------------------------------------------------------------"

# --- Outillage local de section ---------------------------------------------

# Sonde du résolveur de borne. `$1` = le plafond passé ; `__EMPTY__` demande la
# chaîne vide, c'est-à-dire le budget désarmé.
_t2693_bound_probe() {
    (
        # shellcheck disable=SC1090
        source "$DISPATCH_LIB" 2>/dev/null || true
        t2693_c="$1"
        if [ "$t2693_c" = "__EMPTY__" ]; then t2693_c=""; fi
        _plan_size_per_flight_bound "$t2693_c"
        printf '%s|%s|%s|%s' "$_PLAN_SIZE_PER_FLIGHT_BOUND" \
            "$_PLAN_SIZE_PER_FLIGHT_CEILING" \
            "$_PLAN_SIZE_PER_FLIGHT_CEILING_SOURCE" \
            "${_PLAN_SIZE_PER_FLIGHT_NOTE:-}"
    )
}

# Sonde de la CHAÎNE RÉELLE, et c'est ce qui fait d'elle la sonde d'AC3 :
# `LABELS` -> `_pilot_max_turns` -> `_plan_size_per_flight_bound`. Une sonde sur
# le résolveur seul ne verrait pas qu'un appariement de label relâché donne la
# borne LARGE à un ticket qui n'y a pas droit.
_t2693_chain_probe() {
    (
        # shellcheck disable=SC1090
        source "$DISPATCH_LIB" 2>/dev/null || true
        unset PILOT_MAX_TURNS
        _pilot_max_turns "$1"; _plan_size_per_flight_bound "$_PILOT_MAX_TURNS"
        printf '%s|%s|%s' "$_PLAN_SIZE_PER_FLIGHT_BOUND" \
            "$_PLAN_SIZE_PER_FLIGHT_CEILING" \
            "$_PLAN_SIZE_PER_FLIGHT_CEILING_SOURCE"
    )
}

# Les deux plafonds de sonde du PLANCHER, dérivés des constantes (mika#2707, X1).
# Le plancher de pipeline est une SOMME de deux constantes ; le jour où l'une
# bouge, un littéral `85` fait tirer V1 et W3 pour une raison qui n'est pas un
# défaut — et, pire, un littéral choisi juste sous l'ancien plancher passe
# AU-DESSUS du nouveau et mesure le bras nominal du résolveur en se croyant sur
# le plancher. Le détecteur qui tient cette dérivation est X1, plus bas.
#
# Leur non-vacuité est assertée ICI, avant V1, et non plus bas avec le reste :
# une valeur vide passée à `_t2693_bound_probe` prend le bras du budget DÉSARMÉ
# (`243|150|disarmed_fallback|`), et V1 resterait VERTE en ayant mesuré un autre
# bras que celui qu'elle nomme.
T2707_FLOOR=$(( ${_PLAN_SIZE_FLIGHT_ORIENTATION_TURNS:-0} + ${_PLAN_SIZE_FLIGHT_TAIL_TURNS:-0} ))
T2707_UNDER=$(( T2707_FLOOR - 15 ))
assert_eq "X1 contre-vacuité: le plancher dérivé est un entier strictement positif" "oui" \
    "$([ "$T2707_FLOOR" -gt 0 ] && echo oui || echo "non ($T2707_FLOOR)")"
assert_eq "X1 contre-vacuité: le plafond SOUS le plancher l'est aussi" "oui" \
    "$([ "$T2707_UNDER" -gt 0 ] && echo oui || echo "non ($T2707_UNDER)")"

# --- V1 : le résolveur de borne, ses paliers, son plancher ------------------
#
# ROUGE AVANT : la fonction n'existait pas.
#
# Les deux dernières lignes sont le contrôle du PLANCHER. Un plafond au niveau
# du plancher de pipeline (orientation + fin de pipeline, dérivé en
# `$T2707_FLOOR`) ou en dessous donne un nombre de tours de travail nul ou
# négatif, et la borne doit valoir 0 — JAMAIS un négatif, qui serait « un
# nombre plausible, présenté avec autorité, faux », la classe que l'ancre de
# `_PLAN_SIZE_TOTAL_RE` a déjà dû fermer.

assert_eq "V1: plafond 200 ⇒ borne 429, provenance resolved" "429|200|resolved|" \
    "$(_t2693_bound_probe 200)"
assert_eq "V1: plafond 150 ⇒ borne 279, provenance resolved" "279|150|resolved|" \
    "$(_t2693_bound_probe 150)"
assert_eq "V1: plafond 120 ⇒ borne 189 (troncature entière assumée)" "189|120|resolved|" \
    "$(_t2693_bound_probe 120)"
assert_eq "V1: plafond VIDE (rollback) ⇒ repli 150, provenance disarmed_fallback" \
    "279|150|disarmed_fallback|" "$(_t2693_bound_probe __EMPTY__)"
assert_eq "V1: plafond $T2707_FLOOR (= le plancher) ⇒ borne 0, jamais un négatif" \
    "0|$T2707_FLOOR|resolved|ceiling_below_pipeline_floor" \
    "$(_t2693_bound_probe "$T2707_FLOOR")"
assert_eq "V1: plafond $T2707_UNDER (sous le plancher) ⇒ borne 0, et la note le dit" \
    "0|$T2707_UNDER|resolved|ceiling_below_pipeline_floor" \
    "$(_t2693_bound_probe "$T2707_UNDER")"
# Le repli n'est PAS 200 : ce 200 appartient au `maxTurns` amont de claude-pilot,
# un composant qu'on ne possède pas, et un rollback est une posture d'incident.
assert_not_contains "V1: le repli de budget désarmé ne vaut PAS la borne de 200 tours" \
    "429" "$(_t2693_bound_probe __EMPTY__)"

# --- V2 : AC3 — le MÊME plan donne deux bornes selon le label --------------
#
# ROUGE AVANT : rien ne dérivait de borne d'un plafond.

assert_eq "V2 (AC3): sans loop-substrate ⇒ plafond 150, borne 279" "279|150|resolved" \
    "$(_t2693_chain_probe "p1-important,ready")"
assert_eq "V2 (AC3): avec loop-substrate ⇒ plafond 200, borne 429" "429|200|resolved" \
    "$(_t2693_chain_probe "p1-important,ready,loop-substrate")"
# Contrôle négatif PORTEUR : l'appariement de `_pilot_label_turn_ceiling` est
# EXACT. Un glob de sous-chaîne à la manière de `_label_to_type` rendrait 429 —
# c'est-à-dire la borne large sur un ticket qui n'y a pas droit.
assert_eq "V2: appariement exact — 'not-loop-substrate' ⇒ 279, jamais 429" "279|150|resolved" \
    "$(_t2693_chain_probe "not-loop-substrate")"
assert_eq "V2: idem pour un suffixe — 'loop-substrate-v2' ⇒ 279" "279|150|resolved" \
    "$(_t2693_chain_probe "loop-substrate-v2")"
assert_eq "V2: aucun label ⇒ le défaut de flotte, donc 279" "279|150|resolved" \
    "$(_t2693_chain_probe "")"

# --- V3 : co-location et non-impression (patron S11 / mika#2496) -----------
#
# ROUGE PAR MUTATION, consigné : rendre le résolveur imprimant (`printf` en tête
# de ligne au lieu d'une assignation) fait tirer la 3e assertion ; lui faire
# relire `PILOT_LABEL_TURN_CEILINGS` fait tirer la 5e ; sortir une lecture de
# `$_PLAN_SIZE_PER_FLIGHT_BOUND` de la ligne de son résolveur fait tirer la 1re.
#
# Le scan porte sur TOUTE la famille `_PLAN_SIZE_PER_FLIGHT_*`, pas seulement sur
# la borne : les trois autres globales (plafond, provenance, note) se lisent
# périmées exactement aussi facilement, et une exception pour elles serait la
# moitié manquante de la garde.

T2693_LOGICAL=$(_mika2496_logical_invocations "$DISPATCH_LIB")
T2693_READS=$(printf '%s\n' "$T2693_LOGICAL" \
    | grep -E '\$\{?_PLAN_SIZE_PER_FLIGHT_[A-Z_]+' || true)
T2693_UNCOLOCATED=$(printf '%s\n' "$T2693_READS" \
    | grep -vE '_plan_size_per_flight_bound' | grep -E . || true)
assert_eq "V3: chaque lecture de \$_PLAN_SIZE_PER_FLIGHT_* appelle le résolveur sur la même invocation" \
    "" "$T2693_UNCOLOCATED"
# Contre-vacuité : le scan voit bien des lectures. VUE ROUGE (`non-trouvé`) sur
# l'arbre où le résolveur n'était encore lu par personne — sans elle, supprimer
# tous les lecteurs laisserait l'assertion ci-dessus verte et la garde aveugle.
assert_eq "V3 contre-vacuité: au moins une lecture de \$_PLAN_SIZE_PER_FLIGHT_* existe" "yes" \
    "$([ -n "$T2693_READS" ] && echo yes || echo non-trouvé)"

T2693_RESOLVER_SRC=$(sed -n '/^_plan_size_per_flight_bound()/,/^}/p' "$DISPATCH_LIB")
assert_eq "V3: _plan_size_per_flight_bound a bien été trouvée (guards the guard)" "yes" \
    "$([ -n "$T2693_RESOLVER_SRC" ] && echo yes || echo no)"
assert_eq "V3 × mika#2039: le résolveur n'imprime pas" "0" \
    "$(printf '%s\n' "$T2693_RESOLVER_SRC" | grep -cE '^[[:space:]]*(printf|echo)[[:space:]]' || true)"
assert_eq "V3 × mika#2039: aucune substitution \$(_plan_size_per_flight_bound) ne subsiste" "0" \
    "$(grep -vE '^[[:space:]]*#' "$DISPATCH_LIB" | grep -cF '$(_plan_size_per_flight_bound)' || true)"
# mika#2542 AC5 : `PILOT_LABEL_TURN_CEILINGS` a UN SEUL lecteur. Un second
# lecteur de label serait la seconde table de classification de mika#2539.
assert_eq "V3 × mika#2542 AC5: le résolveur ne relit PAS la table des labels" "0" \
    "$(printf '%s\n' "$T2693_RESOLVER_SRC" | grep -cF 'PILOT_LABEL_TURN_CEILINGS' || true)"
# Les quatre paramètres ont un site de DÉFINITION unique — c'est la moitié
# « un seul site de vérité » de l'AC2 que V4 complète côté prompts.
for t2693_const in _PLAN_SIZE_FLIGHT_ORIENTATION_TURNS _PLAN_SIZE_FLIGHT_TAIL_TURNS \
    _PLAN_SIZE_FLIGHT_LOC_PER_100_TURNS _PLAN_SIZE_FLIGHT_ESTIMATE_FACTOR_PCT; do
    assert_eq "V3 (AC2): $t2693_const a un site de définition unique" "1" \
        "$(grep -cE "^${t2693_const}=" "$DISPATCH_LIB" || true)"
done
# L'annulation des deux mises à l'échelle est DITE au site : sans ce commentaire,
# un recalibrage du débit à 9 lignes/tour s'écrirait `9` et diviserait la borne
# par cent en croyant la corriger.
assert_contains "V3: le site dit l'annulation des deux mises à l'échelle" \
    "ÉCRIT \`900\`, JAMAIS \`9\`" "$(sed -n '/^# mika#2693 — LA SECONDE BORNE/,/^_PLAN_SIZE_FLIGHT_ORIENTATION_TURNS=/p' "$DISPATCH_LIB")"

# --- X2 : les exemples travaillés en prose sont tenus par le résolveur ------
#
# Le bloc de V3 porte DEUX exemples travaillés — `plafond 200 -> 143 × 900 / 300
# = 429` et son jumeau à 150 — et c'est précisément ce qui le rend recalibrable
# plutôt qu'un nombre nu. Mais rien ne les reliait au résolveur : un littéral de
# prose SURVIT au recalibrage en mentant, et il mentirait au seul lecteur qui le
# consulte — celui qui s'apprête à redéplacer une constante. C'est exactement la
# classe de défaut qu'X1 ferme pour le plancher, du côté prose cette fois.
#
# ROUGE PAR MUTATION, consigné : remettre `= 431` sur la ligne du plafond 200
# fait tirer la 3e assertion ; supprimer une des deux lignes fait tirer la 1re ;
# écrire les deux au même nombre fait tirer la 2e.
#
# La boucle est un `for` sur une chaîne, PAS un `while read` sur un tube :
# `assert_eq` incrémente les compteurs globaux `PASS`/`FAIL`, qu'un sous-shell de
# tube jetterait en silence — la sonde compterait vert sans rien avoir compté.

T2707_WORKED=$(sed -n '/^# mika#2693 — LA SECONDE BORNE/,/^_PLAN_SIZE_FLIGHT_ORIENTATION_TURNS=/p' "$DISPATCH_LIB" \
    | sed -nE 's/^#[[:space:]]+plafond ([0-9]+) ->.*= ([0-9]+)$/\1:\2/p')

# Contre-vacuité, deux fois : le bloc a bien livré DEUX exemples, et leurs deux
# bornes sont distinctes. Sans la seconde, deux lignes rendant le même nombre
# passeraient pour un couple de paliers alors qu'elles mesurent un seul bras.
assert_eq "X2 contre-vacuité: exactement deux exemples travaillés sont extraits" "2" \
    "$(printf '%s\n' "$T2707_WORKED" | grep -cE '^[0-9]+:[0-9]+$' || true)"
assert_eq "X2 contre-vacuité: les deux bornes extraites sont distinctes" "2" \
    "$(printf '%s\n' "$T2707_WORKED" | grep -oE ':[0-9]+$' | sort -u | grep -c . || true)"

for t2707_pair in $T2707_WORKED; do
    t2707_c="${t2707_pair%%:*}"
    t2707_b="${t2707_pair##*:}"
    assert_eq "X2: l'exemple travaillé du plafond $t2707_c égale ce que rend le résolveur" \
        "$t2707_b" "$(_t2636_field 1 "$(_t2693_bound_probe "$t2707_c")")"
done

# Fire-Disposition (a) : ARMÉE, table d'exceptions DÉCLARÉE VIDE et assertée
# telle (doctrine mika#2201). Une exception ici serait un exemple travaillé que
# le résolveur contredit — c'est-à-dire exactement le mensonge que X2 ferme.
T2707_PROSE_ALLOWLIST=()
assert_eq "X2: table d'exceptions des exemples travaillés en prose — zero entries" \
    "0" "${#T2707_PROSE_ALLOWLIST[@]}"

# --- V5 : la règle injectée, sa récence, sa conditionnalité ----------------
#
# ROUGE AVANT : le gabarit ne portait qu'un seuil, et aucun plafond.
#
# Miroir du site d'injection RÉEL, plafond compris. `_t2636_inject` reste
# l'aîné et appelle `_plan_size_rule` SANS argument — c'est AC4, et c'est aussi
# la démonstration que la signature est rétro-compatible : il résout 150, le
# repli fail-safe. Ce miroir-ci est celui qui passe un plafond.
_t2693_inject() {
    local skill="$1" ceiling="${2:-}" repo="${3:-mika}" issue_num="${4:-2693}"
    local prompt="${repo}#${issue_num}"
    prompt=$(printf '%s\n\n%s' "$prompt" "$_PR_BODY_CONTAINMENT_RULE")
    prompt=$(printf '%s\n\n%s' "$prompt" "$_PILOT_SCRATCH_RULE")
    if [ "$skill" = "dev-groom" ]; then
        prompt=$(printf '%s\n\n%s' "$prompt" "$_FIRE_DISPOSITION_RULE")
        _plan_size_rule "$ceiling"; prompt=$(printf '%s\n\n%s' "$prompt" "$_PLAN_SIZE_RULE")
    fi
    printf '%s' "$prompt"
}

T2693_GROOM_200=$(_t2693_inject "dev-groom" "200")
T2693_GROOM_150=$(_t2693_inject "dev-groom" "150")
T2693_PILOT=$(_t2693_inject "dev-pilot" "200")

# V2 (AC3), moitié comportementale : LA RÈGLE PORTE DEUX NOMBRES DIFFÉRENTS. Les
# sondes de résolveur plus haut montrent que le calcul distingue les paliers ;
# celles-ci montrent que la distinction ARRIVE AU GROOMEUR, ce qui est le seul
# endroit où elle a un effet.
assert_contains "V2 (AC3) × V5: à 200 tours la règle porte la borne 429" \
    "429 lignes estimées" "$T2693_GROOM_200"
assert_contains "V2 (AC3) × V5: et son plafond" \
    "plafond de CE ticket est de 200 tours" "$T2693_GROOM_200"
assert_not_contains "V2 (AC3) × V5: à 200 tours elle ne porte PAS 279" \
    "279 lignes estimées" "$T2693_GROOM_200"
assert_contains "V2 (AC3) × V5: à 150 tours la règle porte la borne 279" \
    "279 lignes estimées" "$T2693_GROOM_150"
assert_contains "V2 (AC3) × V5: et son plafond" \
    "plafond de CE ticket est de 150 tours" "$T2693_GROOM_150"
assert_not_contains "V2 (AC3) × V5: à 150 tours elle ne porte PAS 429" \
    "429 lignes estimées" "$T2693_GROOM_150"

# La DÉRIVATION est écrite, et sous la forme exacte que le format prescrit — pas
# « / 3,0 » là où le format dit « / 3 ». Vue ROUGE à la sonde : la première
# rédaction faisait diverger la forme donnée de la forme demandée, dès la
# première ligne du § que le groomeur doit écrire.
assert_contains "V5: la règle écrit la dérivation, pas seulement le nombre" \
    "(200 − 27 − 30) × 9 / 3" "$T2693_GROOM_200"
assert_contains "V5: idem au palier 150" \
    "(150 − 27 − 30) × 9 / 3" "$T2693_GROOM_150"
assert_not_contains "V5: un dixième nul ne s'écrit pas (« / 3 », jamais « / 3,0 »)" \
    "/ 3,0" "$T2693_GROOM_200"
# Depuis le recalibrage de mika#2707 le DÉBIT a lui aussi un dixième nul (900 ⇒
# « 9 »), ce qui n'était pas le cas de 750 ⇒ « 7,5 » : la moitié manquante de la
# garde ci-dessus devient portante le jour où elle le devient.
assert_not_contains "V5: idem côté débit (« × 9 », jamais « × 9,0 »)" \
    "× 9,0" "$T2693_GROOM_200"
# La borne par PR de mika#2636 est toujours là : les deux cohabitent, la règle
# n'en a pas remplacé une par l'autre (AC4, moitié comportementale).
assert_contains "V5 (AC4): la borne par PR de mika#2636 est toujours portée" \
    "Au-dessus de 1000 lignes" "$T2693_GROOM_200"
assert_contains "V5: et la règle dit que la plus serrée MORD" \
    "LA PLUS SERRÉE MORD" "$T2693_GROOM_200"
# Les trois choses sans lesquelles la règle ne serait qu'un nombre.
assert_contains "V5: la règle nomme le découpage en VOLS" \
    "DÉCOUPE EN VOLS" "$T2693_GROOM_200"
assert_contains "V5: et la ligne qui nomme la suite" \
    'Tracked in:' "$T2693_GROOM_200"
assert_contains "V5 (AC2): la règle CITE son site de vérité" \
    '`_plan_size_per_flight_bound` dans `skills/bundled/_shared/dispatch-lib.sh`' \
    "$T2693_GROOM_200"
assert_contains "V5: et le document où vit la justification des paramètres" \
    'une-estimation-de-taille-se-compare-a-un-seuil-dans-sa-propre-unite.md' \
    "$T2693_GROOM_200"
assert_contains "V5: la règle dit que l'architecte juge le VOL COURANT" \
    "jamais la somme des vols" "$T2693_GROOM_200"
# Aucun placeholder ne survit à la substitution. Un `__…__` qui passe est la
# régression la plus bête et la plus probable de ce gabarit : il part en prompt
# tel quel et le groomeur lit un gabarit au lieu d'un nombre.
assert_eq "V5: aucun placeholder __…__ ne survit dans la règle rendue" "0" \
    "$(printf '%s\n' "$T2693_GROOM_200" | grep -cE '__[A-Z_]+__' || true)"
assert_eq "V5: idem au palier 150" "0" \
    "$(printf '%s\n' "$T2693_GROOM_150" | grep -cE '__[A-Z_]+__' || true)"
# Contre-vacuité du scan de placeholder : le GABARIT, lui, en porte bien quatre.
assert_eq "V5 contre-vacuité: le gabarit porte bien quatre placeholders distincts" "4" \
    "$(printf '%s\n' "${_PLAN_SIZE_RULE_TEMPLATE:-}" | grep -oE '__[A-Z_]+__' | sort -u | wc -l | tr -d ' ')"

# Le FORMAT PRESCRIT porte les deux lignes de déclaration EN FORME. Il est
# interpolé à deux sites (S13-bis) dont l'un — le finding synthétique du
# rattrapage — ne connaît aucun plafond : y figer une valeur lui ferait
# prescrire un nombre qu'il n'a aucun moyen de vérifier.
assert_contains "V5: le format prescrit la ligne de plafond" \
    'Plafond de tours :' "${_PLAN_SIZE_FORMAT_SPEC:-}"
assert_contains "V5: et la ligne de borne par vol" \
    'Borne par vol :' "${_PLAN_SIZE_FORMAT_SPEC:-}"
assert_contains "V5: le format porte des chevrons, donc une FORME" \
    '<plafond>' "${_PLAN_SIZE_FORMAT_SPEC:-}"
for t2693_val in 200 431 243; do
    assert_not_contains "V5: le format ne FIGE pas la valeur $t2693_val" \
        "$t2693_val" "${_PLAN_SIZE_FORMAT_SPEC:-}"
done
assert_contains "V5: le format dit que l'architecte n'a QUE le plan pour l'apprendre" \
    'jamais les labels' "${_PLAN_SIZE_FORMAT_SPEC:-}"
assert_contains "V5: et nomme le repli à 150 d'un plan muet" \
    'plafond de 150 tours' "${_PLAN_SIZE_FORMAT_SPEC:-}"

# Conditionnalité, récence, et l'invariant de position de mika#138 — les trois
# propriétés que S13 tient pour la borne par PR, re-tenues pour celle-ci parce
# que le site d'injection a changé de forme (le résolveur de plafond s'y est
# ajouté) et qu'un changement de forme est exactement ce qui les casse.
assert_not_contains "V5: la règle n'est PAS injectée pour SKILL=dev-pilot" \
    'SECONDE BORNE (mika#2693)' "$T2693_PILOT"
assert_contains "V5: mais dev-pilot reçoit bien la règle inconditionnelle voisine" \
    'RÈGLE DE DISPATCH (mika#2211)' "$T2693_PILOT"
# mika#138, invariant de position 2 : si la première ligne cesse d'être
# `<repo>#<num>`, le dispatch tombe en mode free-text et AUCUN worktree n'est
# créé. Le plafond résolu juste avant l'injection ne doit rien préfixer.
assert_eq "V5 × mika#138: la première ligne du PROMPT reste exactement mika#2693" "mika#2693" \
    "$(printf '%s' "$T2693_GROOM_200" | head -1)"
assert_eq "V5 × mika#138: idem sur le chemin dev-pilot" "mika#2693" \
    "$(printf '%s' "$T2693_PILOT" | head -1)"
# LA RÉCENCE EST LE SEUL LEVIER d'une règle en fin d'un prompt de 16 KiB, et la
# seconde borne est la DERNIÈRE chose que lit un groomeur.
T2693_LN_FD=$(printf '%s\n' "$T2693_GROOM_200" | grep -n 'RÈGLE DE GROOMING (mika#2306)' | head -1 | cut -d: -f1)
T2693_LN_PF=$(printf '%s\n' "$T2693_GROOM_200" | grep -n 'SECONDE BORNE (mika#2693)' | head -1 | cut -d: -f1)
assert_eq "V5: la borne par vol vient APRÈS la règle mika#2306" "yes" \
    "$([ -n "$T2693_LN_FD" ] && [ -n "$T2693_LN_PF" ] && [ "$T2693_LN_PF" -gt "$T2693_LN_FD" ] && echo yes || echo no)"
T2693_TAIL=$(printf '%s\n' "$T2693_GROOM_200" | tail -1)
assert_eq "V5: et elle est le DERNIER bloc du prompt (sa phrase de clôture le termine)" "yes" \
    "$(case "$T2693_TAIL" in *"déjà résolus pour toi."*) echo yes ;; *) echo "non: $T2693_TAIL" ;; esac)"

# La co-location du PLAFOND au site d'injection. `$_PILOT_MAX_TURNS` est posé
# par `_pilot_max_turns` et par personne d'autre ; un site qui le lirait sans
# l'appeler lirait l'état d'un autre dispatch. Scan mika#2496 déjà en place plus
# haut dans ce fichier, re-tenu ici sur le nouveau lecteur.
T2693_INJ_UNCOLOCATED=$(_mika2496_logical_invocations "$DISPATCH_LIB" \
    | grep -E '\$\{?_PILOT_MAX_TURNS\b' | grep -vE '_pilot_max_turns' || true)
assert_eq "V5 × mika#2496: chaque lecture de \$_PILOT_MAX_TURNS reste co-localisée" "" \
    "$T2693_INJ_UNCOLOCATED"
# La conditionnalité se lit par APPARTENANCE AU BLOC, jamais par un préfixe —
# sinon déplacer l'injection d'une ligne APRÈS le `fi` reste vert, et c'est la
# régression exacte que ce scan existe pour attraper (leçon de S13).
T2693_GROOM_BLOCK=$(printf '%s\n' "$T2636_SUW_SRC" \
    | sed -n '/if \[ "\$SKILL" = "dev-groom" \]; then/,/^        fi/p')
assert_eq "V5 contre-vacuité: le bloc gardé sur le skill a bien été extrait" "non-vide" \
    "$([ -n "$T2693_GROOM_BLOCK" ] && echo non-vide || echo vide)"
assert_contains "V5: la résolution du plafond vit DANS la branche gardée sur le skill" \
    '_pilot_max_turns' "$T2693_GROOM_BLOCK"
assert_contains "V5: et le plafond est bien PASSÉ à la règle, pas lu par portée" \
    '_plan_size_rule "$_PILOT_MAX_TURNS"' "$T2693_GROOM_BLOCK"

# --- V4 (AC2) : parité des deux prompts architecte, du type S14 ------------
#
# ROUGE AVANT, consigné : sur les prompts nus, les six extractions rendaient la
# chaîne VIDE et les six assertions de parité ont tiré — c'est exactement la
# divergence MUETTE que S14 existe pour refuser, transposée aux quatre
# paramètres de la borne par vol.
#
# Le jugement vit chez l'architecte, dont le `system_prompt.md` est STATIQUE :
# aucune interpolation au dispatch. Les quatre paramètres et les deux bornes de
# référence vivent donc littéraux dans les deux prompts et en variables dans
# dispatch-lib. Doublon assumé, du même type que le seuil de S14, et tenu par le
# même moyen — sans ce test, recalibrer le débit laisserait les deux prompts sur
# l'ancienne borne et rien ne le dirait.
#
# LA FENÊTRE DE S14 EST RÉUTILISÉE TELLE QUELLE, et le sous-bloc est en `####`
# pour cette raison : `sed -n '/^### Plan-Size Gate/,/^### /p'` ne s'arrête pas
# sur `#### `, donc le sous-bloc entre dans la fenêtre des deux tests sans
# qu'aucune ligne de S14 ne bouge (AC4).

T2693_B200=$(_t2693_bound_probe 200)
T2693_B150=$(_t2693_bound_probe 150)
T2693_EXPECT_B200=$(_t2636_field 1 "$T2693_B200")
T2693_EXPECT_B150=$(_t2636_field 1 "$T2693_B150")
# Le 150 des prompts est le DÉFAUT DE FLOTTE, pas un nombre choisi : on le tient
# contre ce que la chaîne réelle résout quand le budget est désarmé.
T2693_EXPECT_FALLBACK=$(_t2636_field 2 "$(_t2693_bound_probe __EMPTY__)")

for t2693_prompt in mika-arch-groom-ticket mika-arch-second-review; do
    t2693_pf="$SCRIPT_DIR/../$t2693_prompt/system_prompt.md"
    if [ -r "$t2693_pf" ]; then
        t2693_gate=$(sed -n '/^### Plan-Size Gate/,/^### /p' "$t2693_pf")
        t2693_sub=$(printf '%s\n' "$t2693_gate" | sed -n '/^#### Per-flight bound/,$p')
        assert_eq "V4: $t2693_prompt porte le sous-bloc de borne par vol" "non-vide" \
            "$([ -n "$t2693_sub" ] && echo non-vide || echo vide)"

        # Les quatre paramètres, extraits à l'ancre et comparés aux CONSTANTES
        # SHELL. C'est la moitié « un seul site de vérité » de l'AC2 : le site
        # décide, le prompt récite, et ce test interdit qu'ils se séparent.
        t2693_orient=$(sed -nE 's/^\*\*Per-flight parameters:\*\* orientation ([0-9]+) turns.*/\1/p' "$t2693_pf" | head -1)
        t2693_tail=$(sed -nE 's/^\*\*Per-flight parameters:\*\*.*pipeline tail ([0-9]+) turns.*/\1/p' "$t2693_pf" | head -1)
        t2693_rate=$(sed -nE 's/^\*\*Per-flight parameters:\*\*.*throughput ([0-9]+) lines per 100 turns.*/\1/p' "$t2693_pf" | head -1)
        t2693_factor=$(sed -nE 's/^\*\*Per-flight parameters:\*\*.*factor ([0-9]+) %.*/\1/p' "$t2693_pf" | head -1)
        assert_eq "V4 (AC2): $t2693_prompt — orientation égale la constante shell" \
            "$_PLAN_SIZE_FLIGHT_ORIENTATION_TURNS" "$t2693_orient"
        assert_eq "V4 (AC2): $t2693_prompt — fin de pipeline égale la constante shell" \
            "$_PLAN_SIZE_FLIGHT_TAIL_TURNS" "$t2693_tail"
        assert_eq "V4 (AC2): $t2693_prompt — débit égale la constante shell" \
            "$_PLAN_SIZE_FLIGHT_LOC_PER_100_TURNS" "$t2693_rate"
        assert_eq "V4 (AC2): $t2693_prompt — facteur égale la constante shell" \
            "$_PLAN_SIZE_FLIGHT_ESTIMATE_FACTOR_PCT" "$t2693_factor"

        # Les deux bornes de référence sont comparées à ce que le RÉSOLVEUR
        # calcule, jamais à un littéral retapé dans le test : un test qui
        # répéterait 431 serait un troisième site de vérité.
        t2693_ref200=$(sed -nE 's/^\*\*Reference bounds:\*\* ([0-9]+) estimated lines at a 200-turn ceiling.*/\1/p' "$t2693_pf" | head -1)
        # Pas de `·` dans l'ancre : un séparateur multi-octets fait dépendre
        # l'extraction de la locale du runner, et un test qui rend la chaîne
        # vide hors UTF-8 serait vert pour la mauvaise raison.
        t2693_ref150=$(sed -nE 's/^\*\*Reference bounds:\*\*.* ([0-9]+) at a 150-turn ceiling.*/\1/p' "$t2693_pf" | head -1)
        assert_eq "V4 (AC2): $t2693_prompt — borne de référence à 200 tours = résolveur" \
            "$T2693_EXPECT_B200" "$t2693_ref200"
        assert_eq "V4 (AC2): $t2693_prompt — borne de référence à 150 tours = résolveur" \
            "$T2693_EXPECT_B150" "$t2693_ref150"

        # Le repli d'un plan MUET. C'est la direction prudente, et c'est le seul
        # endroit où l'architecte décide sans information : borne plus serrée ⇒
        # plan plus petit ⇒ jamais une mort par volume.
        t2693_fb=$(printf '%s\n' "$t2693_sub" | sed -nE 's/.*takes \*\*([0-9]+) turns\*\* \(fail-safe.*/\1/p' | head -1)
        assert_eq "V4: $t2693_prompt — un plan sans déclaration est jugé sur le défaut de flotte" \
            "$T2693_EXPECT_FALLBACK" "$t2693_fb"

        # Le sous-bloc cite son site de vérité et nomme la ligne qui rachète un
        # dépassement. Sans `Tracked in:` nommé, la branche 4 est une porte
        # ouverte : « j'ai découpé » sans dire où va la suite.
        assert_contains "V4 (AC2): $t2693_prompt — le sous-bloc CITE le site de vérité" \
            '_plan_size_per_flight_bound' "$t2693_sub"
        assert_contains "V4: $t2693_prompt — et nomme la ligne \`Tracked in:\`" \
            'Tracked in:' "$t2693_sub"
        assert_contains "V4: $t2693_prompt — il nomme les deux lignes de déclaration du plan" \
            'Plafond de tours' "$t2693_sub"
        assert_contains "V4: $t2693_prompt — et juge le VOL COURANT, pas la somme" \
            'never the sum of flights' "$t2693_sub"
        # La borne par PR est intacte dans la même fenêtre : les deux bornes
        # cohabitent dans le prompt comme dans le shell (AC4).
        assert_contains "V4 (AC4): $t2693_prompt — le seuil par PR de mika#2636 est intact" \
            '**Threshold:** 1000 lines of code outside `docs/`.' "$t2693_gate"
    else
        assert_eq "V4: $t2693_prompt/system_prompt.md lisible" "lisible" \
            "fichier introuvable: $t2693_pf"
    fi
done

# Les verdicts sont ceux qui existent déjà — aucun mode d'échec neuf. Première
# passe ITERATE, seconde ESCALATE, et la seconde est sans recours : un sous-bloc
# qui offrirait ITERATE à la seconde passe inventerait une troisième passe.
T2693_SUB_FIRST=$(sed -n '/^#### Per-flight bound/,/^### /p' "$SCRIPT_DIR/../mika-arch-groom-ticket/system_prompt.md")
T2693_SUB_SECOND=$(sed -n '/^#### Per-flight bound/,/^### /p' "$SCRIPT_DIR/../mika-arch-second-review/system_prompt.md")
assert_contains "V4: le sous-bloc de première passe rend ITERATE" \
    '`ITERATE`' "$T2693_SUB_FIRST"
assert_contains "V4: celui de seconde passe rend ESCALATE" \
    '`ESCALATE`' "$T2693_SUB_SECOND"
assert_not_contains "V4: et la seconde passe n'offre PAS ITERATE (pas de troisième passe)" \
    '`ITERATE`' "$T2693_SUB_SECOND"
# Contre-vacuité de l'assertion ci-dessus : elle ne serait rien sur un bloc vide,
# et c'est l'état où ce test est né. Les deux sous-blocs sont lus NON VIDES avant
# qu'on conclue quoi que ce soit de leur contenu.
assert_eq "V4 contre-vacuité: les deux sous-blocs de verdict sont lus non vides" "oui|oui" \
    "$([ -n "$T2693_SUB_FIRST" ] && printf 'oui' || printf 'non')|$([ -n "$T2693_SUB_SECOND" ] && printf 'oui' || printf 'non')"

# --- V6 : anti-vacuité et hermétisme de toute la section -------------------
#
# Une section de test peut passer en entier sans rien avoir mesuré : fenêtre
# vide, fichier absent lu comme « rien à reprocher », sonde qui interroge le
# réseau au lieu du dépôt. Les quatre assertions ci-dessous sont les gardes de
# ces quatre façons-là, et elles sont la raison pour laquelle le bloc `else` de
# la boucle V4 asserte au lieu de passer en silence.

# 1. La fenêtre de gate des deux prompts est non vide — même garde que S14, sur
#    la même fenêtre, parce que V4 en dépend entièrement.
for t2693_prompt in mika-arch-groom-ticket mika-arch-second-review; do
    assert_eq "V6: $t2693_prompt — la fenêtre de Plan-Size Gate est lue non vide" "non-vide" \
        "$([ -n "$(sed -n '/^### Plan-Size Gate/,/^### /p' "$SCRIPT_DIR/../$t2693_prompt/system_prompt.md")" ] \
            && echo non-vide || echo vide)"
    assert_eq "V6: $t2693_prompt/system_prompt.md est bien LISIBLE, pas absent" "lisible" \
        "$([ -r "$SCRIPT_DIR/../$t2693_prompt/system_prompt.md" ] && echo lisible || echo "absent")"
done

# 2. Le bloc de test lui-même est extrait non vide. Une section renommée ou
#    déplacée qui ne s'exécuterait plus serait silencieusement « verte ».
assert_eq "V6 contre-vacuité: le bloc de test mika#2693 est extrait non vide" "non-vide" \
    "$([ -n "$(sed -n '/^# mika#2693 — la SECONDE borne du Plan-Size Gate/,/^# mika#2641 —/p' "$0")" ] \
        && echo non-vide || echo vide)"

# 3. HERMÉTISME : aucune sonde de cette section n'appelle `gh`. Tout ce qu'elle
#    mesure est dans le dépôt — les labels sont passés en littéral à
#    `_pilot_max_turns`, jamais lus sur un ticket. Un test qui interrogerait
#    GitHub serait rouge hors réseau et vert pour la mauvaise raison.
T2693_TEST_BLOCK=$(sed -n '/^# mika#2693 — la SECONDE borne du Plan-Size Gate/,/^# mika#2641 —/p' "$0")
assert_eq "V6 hermétisme: la section n'invoque jamais \`gh\`" "0" \
    "$(printf '%s\n' "$T2693_TEST_BLOCK" | grep -vE '^[[:space:]]*#' | grep -cE '(^|[^A-Za-z0-9_-])gh[[:space:]]' || true)"

# 4. FIRE-DISPOSITION, option (a) : la table d'exceptions des scans de source de
#    cette section est DÉCLARÉE et VIDE, et son vide est asserté à l'exécution.
#    Déclarée pour que le prochain qui veut y mettre une entrée voie d'abord
#    qu'elle existe exprès ; assertée vide pour qu'une entrée ajoutée en
#    silence tire. Les détecteurs partent ARMÉS — doctrine mika#2201 : on route
#    le site vers la règle, on n'ajoute pas d'exception.
T2693_SOURCE_SCAN_ALLOWLIST=()
assert_eq "V6: table d'exceptions des scans de source (V3, V5, V6) — zero entries" \
    "0" "${#T2693_SOURCE_SCAN_ALLOWLIST[@]}"

# --- V7 : le diagnostic résolu ARRIVE au groomeur --------------------------
#
# ROUGE AVANT : `_PLAN_SIZE_PER_FLIGHT_CEILING_SOURCE` et
# `_PLAN_SIZE_PER_FLIGHT_NOTE` étaient résolues puis jetées — write-only partout
# sauf dans les sondes de V1/V2. Le plan engageait l'inverse au § du plancher :
# « la règle injectée DIT alors au groomeur que le plafond en vigueur ne peut
# héberger aucune implémentation ». UN DIAGNOSTIC CALCULÉ PUIS TU EST PIRE QU'UN
# DIAGNOSTIC ABSENT : la globale existe, la sonde la voit, et la garde se relit
# comme posée alors que personne ne la reçoit. Trouvé par la revue de code de ce
# vol, pas par le pilote.
#
# Le groomeur est le destinataire, pas l'opérateur : l'implémentation part dans
# la même seconde que le succès du groom (mika#1614), donc aucune fenêtre ne
# s'ouvre pour qu'un humain lise un WARN de stderr avant que le plan soit écrit.
_plan_size_rule "200"; T2693_RULE_200="$_PLAN_SIZE_RULE"
_plan_size_rule "150"; T2693_RULE_150="$_PLAN_SIZE_RULE"
_plan_size_rule "";    T2693_RULE_DISARMED="$_PLAN_SIZE_RULE"
# Le quatrième rendu est celui du PLANCHER, et son plafond est DÉRIVÉ (mika#2707,
# X1) : écrit en littéral, il passait AU-DESSUS du plancher dès que la queue est
# recalibrée, `_plan_size_rule` cessait d'alerter, et les quatre assertions de
# plancher ci-dessous tiraient sans qu'aucun défaut existe. Trouvé par la
# mutation de X1 ; ce site n'était PAS dans l'inventaire d'ancres du plan.
_plan_size_rule "$T2707_UNDER";  T2693_RULE_FLOOR="$_PLAN_SIZE_RULE"

# Contre-vacuité d'abord : les quatre rendus existent. Sans elle, un
# `_plan_size_rule` qui rendrait la chaîne vide ferait passer les quatre
# `assert_not_contains` ci-dessous.
for t2693_body in "$T2693_RULE_200" "$T2693_RULE_150" "$T2693_RULE_DISARMED" \
    "$T2693_RULE_FLOOR"; do
    assert_eq "V7 contre-vacuité: les quatre règles rendues ne sont pas vides" "non-vide" \
        "$([ -n "$t2693_body" ] && echo non-vide || echo vide)"
done

# Le cas NOMINAL ne gagne pas une ligne — c'est la moitié qui empêche l'alerte
# de devenir du bruit permanent qu'on cesse de lire.
assert_not_contains "V7: un plafond de 200 ne porte AUCUNE alerte" \
    'ALERTE PLAFOND' "$T2693_RULE_200"
assert_not_contains "V7: un plafond de 150 ne porte AUCUNE alerte" \
    'ALERTE PLAFOND' "$T2693_RULE_150"

# Budget DÉSARMÉ : la provenance `disarmed_fallback` est dite, et elle est dite
# comme telle — ni « défaut » ni un label, parce que le groomeur doit écrire une
# parenthèse vraie sur la ligne `Plafond de tours :`.
assert_contains "V7: un budget désarmé est DIT au groomeur" \
    'ALERTE PLAFOND' "$T2693_RULE_DISARMED"
assert_contains "V7: et il est nommé comme désarmé" 'DÉSARMÉ' "$T2693_RULE_DISARMED"
assert_contains "V7: la provenance à écrire est le repli, pas un label" \
    'repli fail-safe' "$T2693_RULE_DISARMED"
assert_not_contains "V7: le désarmement n'emprunte pas la phrase du plancher" \
    'AUCUNE' "$T2693_RULE_DISARMED"

# PLANCHER : la note `ceiling_below_pipeline_floor` dit au groomeur de ne pas
# écrire de plan et de remonter le plafond. La borne de 0 seule ne le dirait
# pas : lue sans la phrase, elle se confond avec « découpe plus fin ».
assert_contains "V7: un plafond sous le plancher est DIT au groomeur" \
    'ALERTE PLAFOND' "$T2693_RULE_FLOOR"
assert_contains "V7: et il dit qu'aucune implémentation ne tient" \
    'ne peut héberger AUCUNE' "$T2693_RULE_FLOOR"
assert_contains "V7: et il nomme la remontée à l'opérateur" \
    "remonte-le" "$T2693_RULE_FLOOR"
assert_not_contains "V7: le plancher n'emprunte pas la phrase du désarmement" \
    'DÉSARMÉ' "$T2693_RULE_FLOOR"

# RÉCENCE (S13) : l'alerte est le DERNIER paragraphe de la règle, qui est
# elle-même le dernier bloc du prompt. Une alerte posée avant la citation du
# site de vérité perdrait le seul levier qu'a une consigne en fin de 16 KiB.
assert_contains "V7 récence: l'alerte plancher est le dernier mot de la règle" \
    "l'opérateur." \
    "$(printf '%s\n' "$T2693_RULE_FLOOR" | grep -vE '^[[:space:]]*$' | tail -1)"
assert_contains "V7 récence: l'alerte de désarmement est le dernier mot de la règle" \
    'défaut' \
    "$(printf '%s\n' "$T2693_RULE_DISARMED" | grep -vE '^[[:space:]]*$' | tail -1)"

# --- V7-bis : les deux 150 sont tenus ensemble -----------------------------
#
# Le repli de `_plan_size_per_flight_bound` et le défaut de flotte de
# `_pilot_max_turns` sont le MÊME nombre pour la même raison, et mika#2542 (AC9)
# épingle `local _default="150"` littéralement — on ne peut donc pas hisser une
# constante partagée sans toucher au test d'un autre ticket. La duplication est
# alors FORCÉE, et c'est exactement le cas où un test de parité la tient :
# retoucher le défaut de flotte sans retoucher le repli laisserait V1 et V4
# vertes, les deux prompts statiques à 150, et la divergence MUETTE — le défaut
# que toute cette section existe pour refuser.
T2693_FLEET_DEFAULT=$(sed -n '/^_pilot_max_turns()/,/^}/p' "$DISPATCH_LIB" \
    | sed -n 's/^[[:space:]]*local _default="\([0-9]\{1,\}\)".*/\1/p')
T2693_FLIGHT_FALLBACK=$(sed -n '/^_plan_size_per_flight_bound()/,/^}/p' "$DISPATCH_LIB" \
    | sed -n 's/^[[:space:]]*_ceiling="\([0-9]\{1,\}\)".*/\1/p')
assert_eq "V7-bis contre-vacuité: le défaut de flotte a bien été extrait" "yes" \
    "$([ -n "$T2693_FLEET_DEFAULT" ] && echo yes || echo non-trouvé)"
assert_eq "V7-bis contre-vacuité: le repli de la borne a bien été extrait" "yes" \
    "$([ -n "$T2693_FLIGHT_FALLBACK" ] && echo yes || echo non-trouvé)"
assert_eq "V7-bis: le repli de la borne par vol EST le défaut de flotte" \
    "$T2693_FLEET_DEFAULT" "$T2693_FLIGHT_FALLBACK"

# --- V7-ter : la dérivation affichée reproduit la borne --------------------
#
# Le rendu humain des deux mises à l'échelle garde UN chiffre après la virgule
# (`% 100 / 10`). C'est exact tant que les deux constantes sont des multiples de
# 10 — et ça cesse de l'être en silence sinon : un débit recalibré à 775 ferait
# écrire « × 7,7 / 2 » (442) à côté d'une borne de 445, et la § 2 de la règle
# demande au groomeur d'écrire CETTE dérivation comme ce qui rend la borne
# recalibrable. On épingle donc la précondition là où un recalibrage la casse,
# au lieu de généraliser un formateur dont personne n'a besoin aujourd'hui.
assert_eq "V7-ter: le débit est un multiple de 10 (rendu décimal exact)" "0" \
    "$(( ${_PLAN_SIZE_FLIGHT_LOC_PER_100_TURNS:-7} % 10 ))"
assert_eq "V7-ter: le facteur est un multiple de 10 (rendu décimal exact)" "0" \
    "$(( ${_PLAN_SIZE_FLIGHT_ESTIMATE_FACTOR_PCT:-7} % 10 ))"

# --- V7-quater : le format ne retape plus les quatre paramètres ------------
#
# Trouvé par la revue de code : le format prescrivait « (<plafond> − 27 − 30)
# × 9 / 3 », c'est-à-dire un CINQUIÈME site de vérité que rien ne tenait.
# `_PLAN_SIZE_FORMAT_SPEC` est interpolée à deux sites (S13-bis) et le second —
# le finding synthétique du rattrapage — n'appelle jamais `_plan_size_rule` : là,
# ces littéraux étaient la seule formule que le groomeur voyait.
for t2693_chev in '<orientation>' '<fin de pipeline>' '<débit>' '<facteur>'; do
    assert_contains "V7-quater: le format porte $t2693_chev à chevrons" \
        "$t2693_chev" "${_PLAN_SIZE_FORMAT_SPEC:-}"
done
assert_not_contains "V7-quater: le format ne retape pas orientation et fin de pipeline" \
    '− 27 − 30' "${_PLAN_SIZE_FORMAT_SPEC:-}"
assert_not_contains "V7-quater: le format ne retape pas débit et facteur" \
    '9 / 3' "${_PLAN_SIZE_FORMAT_SPEC:-}"
# Et la dérivation EN VALEUR reste bien celle que la règle rend, elle.
assert_contains "V7-quater: la règle, elle, rend la dérivation en valeur" \
    '(200 − 27 − 30) × 9 / 3' "$T2693_RULE_200"

# --- X1 : le plancher est dérivé -------------------------------------------
#
# mika#2707 recalibrera `_PLAN_SIZE_FLIGHT_TAIL_TURNS` dès que cinq vols
# post-#2695 auront déposé leur ligne `plan_size_estimate`. Ce jour-là, le
# plancher de pipeline — `orientation + fin de pipeline` — se DÉPLACE. Les CINQ
# sondes à plafond de plancher le dérivent désormais (`$T2707_FLOOR` /
# `$T2707_UNDER`, outillage de section) : deux en V1, une en V7, deux en W3.
# Ce détecteur est ce qui empêche la dérivation de pourrir par le prochain qui
# retape un nombre — et c'est lui qui a trouvé la cinquième, celle de V7, que
# l'inventaire d'ancres du plan ne recensait pas.
#
# Pourquoi un détecteur et pas la seule bonne volonté : V1 épingle ses bornes
# (431, 243, 131) en LITTÉRAL exprès — doctrine D3, c'est la seule assertion qui
# vérifie l'ARITHMÉTIQUE, et la dériver la rendrait tautologique. Le plancher,
# lui, n'est pas une borne calculée : c'est la SOMME de deux constantes. Le
# littéral y est donc un doublon, pas une épingle — et la frontière entre les
# deux ne se lit pas dans le code, d'où cette assertion qui la dit.
#
# L'ancre est le NOM de la sonde suivi de ses arguments, et le dernier d'entre
# eux. JAMAIS le nombre nu : un `85` nu vit aussi dans un seuil, un numéro de
# ligne, une phrase de prose — mika#2050 a mesuré ce faux positif-là sur un
# autre jeton, et la leçon vaut pour celui-ci.
#
# ROUGE PAR MUTATION, consigné : réécrire `_t2693_bound_probe 85` à la place de
# `_t2693_bound_probe "$T2707_FLOOR"` en V1 porte le compte à 1 et fait tirer.
# Vider l'un des deux blocs extraits fait tirer la contre-vacuité de fenêtre ;
# renommer une sonde fait tirer celle du scan.

T2707_BLOCK_2693=$(sed -n '/^# mika#2693 — la SECONDE borne du Plan-Size Gate/,/^# mika#2641 —/p' "$0")
T2707_BLOCK_2701=$(sed -n '/^# mika#2701 — PORTE 3 : la ligne/,/^# --- dispatch-lib parse toujours ---/p' "$0")
assert_eq "X1 contre-vacuité: les deux blocs de sondes sont extraits non vides" "oui|oui" \
    "$([ -n "$T2707_BLOCK_2693" ] && printf oui || printf non)|$([ -n "$T2707_BLOCK_2701" ] && printf oui || printf non)"

# Tous les appels des TROIS sondes à plafond des deux blocs, réduits à leur
# DERNIER argument — celui qui porte le plafond. Les commentaires sont retirés
# d'abord : la prose ci-dessus nomme les sondes exprès.
#
# `)` et `;` sont HORS de la classe d'arguments, et c'est ce qui rend le dernier
# champ juste : sans le `;`, le match avale gloutonnement l'affectation qui suit
# la commande, `$NF` vaut `T2693_RULE_FLOOR=…` au lieu de `70`, et le détecteur
# rend 0 sur un littéral bien présent. Mesuré par mutation, pas supposé.
# Les guillemets tombent ensuite : `_plan_size_rule "70"` est un littéral.
T2707_PROBE_CEILINGS=$(printf '%s\n%s\n' "$T2707_BLOCK_2693" "$T2707_BLOCK_2701" \
    | grep -vE '^[[:space:]]*#' \
    | grep -oE '(_t2693_bound_probe|_t2701_emit_probe|_plan_size_rule)([[:space:]]+[^[:space:]);]+)+' \
    | awk '{ print $NF }' \
    | tr -d '"' || true)
# Contre-vacuité du scan : un renommage de sonde lui ferait rendre `0` pour la
# mauvaise raison — « vert parce qu'il n'a rien lu », la classe même que X1 ferme.
assert_eq "X1 contre-vacuité: le scan a bien trouvé des appels de sonde" "oui" \
    "$([ -n "$T2707_PROBE_CEILINGS" ] && printf oui || printf non)"

assert_eq "X1: aucune sonde ne retape le plancher ($T2707_FLOOR) en littéral" "0" \
    "$(printf '%s\n' "$T2707_PROBE_CEILINGS" | grep -cxF "$T2707_FLOOR" || true)"
assert_eq "X1: ni le plafond sous le plancher ($T2707_UNDER)" "0" \
    "$(printf '%s\n' "$T2707_PROBE_CEILINGS" | grep -cxF "$T2707_UNDER" || true)"

# FIRE-DISPOSITION, option (a) : la table d'exceptions de CE détecteur est
# DÉCLARÉE et VIDE, et son vide est asserté à l'exécution. Déclarée pour que le
# prochain qui veut y mettre une entrée voie d'abord qu'elle existe exprès ;
# assertée vide pour qu'une entrée ajoutée en silence tire. Les détecteurs
# partent ARMÉS — doctrine mika#2201 : on route le site vers la règle.
T2707_FLOOR_LITERAL_ALLOWLIST=()
assert_eq "X1: table d'exceptions des littéraux de plancher — zero entries" \
    "0" "${#T2707_FLOOR_LITERAL_ALLOWLIST[@]}"

# ===========================================================================
# mika#2701 — PORTE 3 : la ligne `plan_size_estimate` porte la borne PAR VOL
#
# mika#2693 a livré les deux portes qui DÉCIDENT de la borne par vol — la règle
# injectée au groomeur, et les deux gates architecte — et a laissé hors
# périmètre, nommément, la porte qui MESURE. C'est ce bloc.
#
# La ligne émise au dispatch d'implémentation gagne quatre champs, dérivés du
# plafond RÉELLEMENT PASSÉ EN ARGV (D1) : `per_flight_bound_loc=`, `ceiling=`,
# `ceiling_source=`, `per_flight_verdict=`. Elle ne refuse JAMAIS (W4), et la
# file groomée entière le lui doit : un plan déjà groomé ne repasse par aucune
# porte de groom au dispatch suivant, donc refuser ici gèlerait d'un coup tout
# `docs/plans/`. Détection permissive, décision stricte — la répartition des
# trois portes de mika#2636, inchangée.
#
# W1 les quatre champs aux deux paliers · W2 le désarmement · W2-bis un plafond
# d'argv illisible · W3 le plancher, et la note est CONDITIONNELLE · W4 porte 3
# ne refuse rien · W5 un total illisible rend `unknown` dans les DEUX unités ·
# W6 l'ARGV décide, par un discriminant COMPORTEMENTAL · W7 anti-vacuité,
# hermétisme, ordre des champs.
#
# PLACÉ APRÈS LA SECTION mika#2641, et c'est mécanique : la contre-vacuité V6 de
# mika#2693 extrait sa propre fenêtre entre son titre et le titre de la section
# mika#2641. Un bloc neuf glissé dans cet intervalle y entrerait, et V6
# mesurerait alors autre chose que ce que son commentaire annonce — elle
# passerait encore, ce qui est la pire des deux issues.
# ===========================================================================

echo ""
echo 'Test: mika#2701 — porte 3, la ligne porte la borne PAR VOL (W1–W7)'
echo "-----------------------------------------------------------------------"

# --- Outillage local de section ---------------------------------------------

# Sonde de la ligne de porte 3. Elle passe l'argv TEL QUEL à l'émetteur, et
# c'est tout le sujet : AC1 veut que le plafond vienne de là et de nulle part
# ailleurs. `_t2636_emit_probe` n'est pas touchée — elle fige `--max-turns 150`
# dans son argv, et elle est sous AC4.
#
# `$1` = valeur de `_PLAN_SIZE_TOTAL` (vide ⇒ `total_loc=absent`)
# `$2` = plafond à poser dans l'argv ; `__NONE__` ⇒ `--max-turns` ABSENT, ce que
#        produit un budget désarmé (`${_PILOT_MAX_TURNS:+--max-turns …}`)
# `$3` = (optionnel) CSV de labels ; non vide, LA CHAÎNE RÉELLE EST JOUÉE —
#        le résolveur de plafond tourne avant l'émetteur, comme au site de
#        lancement, donc l'état amont est posé dans la portée. Sans lui, W6
#        prouverait « l'argv gagne » contre un environnement vide, c'est-à-dire
#        contre rien.
# `$4` = (optionnel) valeur de `PILOT_MAX_TURNS` dans l'environnement
#
# Rend `rc=<rc>` sur la PREMIÈRE ligne, puis le stderr de l'émetteur. Le rc est
# ce qui fait de W4 une preuve, et non une impression.
_t2701_emit_probe() {
    local t2701_total="$1" t2701_mt="${2:-__NONE__}" t2701_lbl="${3-}" t2701_env="${4-}"
    (
        # shellcheck disable=SC1090
        source "$DISPATCH_LIB" 2>/dev/null || true
        unset PLAN_SIZE_MAX_LOC PILOT_MAX_TURNS
        t2701_argv=(claude-pilot -p --output-format stream-json)
        if [ "$t2701_mt" != "__NONE__" ]; then
            t2701_argv+=(--max-turns "$t2701_mt")
        fi
        if [ -n "$t2701_env" ]; then export PILOT_MAX_TURNS="$t2701_env"; fi
        if [ -n "$t2701_lbl" ]; then _pilot_max_turns "$t2701_lbl"; fi
        _PLAN_SIZE_PLAN_PATH="$T2701_PLAN_PATH"
        _PLAN_SIZE_TOTAL="$t2701_total"
        t2701_err=$(_emit_pilot_budget_line "${t2701_argv[@]}" 2>&1 >/dev/null)
        printf 'rc=%s\n%s' "$?" "$t2701_err"
    )
}

T2701_PLAN_PATH="docs/plans/sonde-2701-plan.md"
_t2701_rc()   { printf '%s' "$1" | head -1 | cut -d= -f2; }
_t2701_err()  { printf '%s' "$1" | tail -n +2; }
_t2701_line() { printf '%s' "$1" | grep -F 'dispatch-lib: plan_size_estimate ' | head -1; }

# Les deux bornes de référence sont CALCULÉES par le résolveur, jamais retapées
# en littéral : un test qui réécrirait 431 serait un troisième site de vérité, et
# il survivrait au recalibrage du ticket de suivi EN MENTANT. Règle posée par V4
# de mika#2693, reprise telle quelle.
T2701_B200=$(_t2636_field 1 "$(_t2693_bound_probe 200)")
T2701_B150=$(_t2636_field 1 "$(_t2693_bound_probe 150)")
assert_eq "W1 contre-vacuité: les deux bornes de référence sont calculées et distinctes" "yes" \
    "$([ -n "$T2701_B200" ] && [ -n "$T2701_B150" ] && [ "$T2701_B200" != "$T2701_B150" ] \
        && echo yes || echo "non: '$T2701_B200' / '$T2701_B150'")"

# --- W1 : les quatre champs, aux deux paliers de plafond --------------------
#
# ROUGE AVANT : la ligne ne portait aucun des quatre champs.

T2701_P200_400=$(_t2701_emit_probe 400 200)
T2701_P200_500=$(_t2701_emit_probe 500 200)
T2701_P150_400=$(_t2701_emit_probe 400 150)
T2701_P150_200=$(_t2701_emit_probe 200 150)

# Contre-vacuité AVANT toute conclusion : les quatre sondes ont bien produit une
# ligne. Un émetteur muet rendrait rouges les `assert_contains` ci-dessous, mais
# VERTS tous les `assert_not_contains` de W2, W3, W5 et W6.
for t2701_out in "$T2701_P200_400" "$T2701_P200_500" "$T2701_P150_400" "$T2701_P150_200"; do
    assert_eq "W1 contre-vacuité: la sonde rend une ligne plan_size_estimate" "non-vide" \
        "$([ -n "$(_t2701_line "$t2701_out")" ] && echo non-vide || echo vide)"
done

assert_contains "W1: plafond 200, total 400 ⇒ borne $T2701_B200, resolved, under_bound" \
    "per_flight_bound_loc=${T2701_B200} ceiling=200 ceiling_source=resolved per_flight_verdict=under_bound" \
    "$(_t2701_line "$T2701_P200_400")"
assert_contains "W1: plafond 200, total 500 ⇒ même borne, verdict over_bound" \
    "per_flight_bound_loc=${T2701_B200} ceiling=200 ceiling_source=resolved per_flight_verdict=over_bound" \
    "$(_t2701_line "$T2701_P200_500")"
assert_contains "W1: plafond 150, total 400 ⇒ borne $T2701_B150, resolved, over_bound" \
    "per_flight_bound_loc=${T2701_B150} ceiling=150 ceiling_source=resolved per_flight_verdict=over_bound" \
    "$(_t2701_line "$T2701_P150_400")"
assert_contains "W1: plafond 150, total 200 ⇒ même borne, verdict under_bound" \
    "per_flight_bound_loc=${T2701_B150} ceiling=150 ceiling_source=resolved per_flight_verdict=under_bound" \
    "$(_t2701_line "$T2701_P150_200")"

# LE CŒUR DE W1 : le MÊME total (400) rend deux verdicts PAR VOL opposés selon le
# plafond, pendant que le verdict PAR PR, lui, ne bouge pas. C'est la moitié qui
# prouve que le champ neuf mesure bien le vol, et n'est pas une seconde lecture
# du seuil par PR sous un autre nom.
assert_contains "W1 (le cœur): à total 400 égal, le verdict par PR est le même aux deux plafonds" \
    "total_loc=400 threshold_loc=1000 verdict=under_threshold" \
    "$(_t2701_line "$T2701_P150_400")"
assert_contains "W1 (le cœur): …et celui par PR l'est aussi sur l'autre palier" \
    "total_loc=400 threshold_loc=1000 verdict=under_threshold" \
    "$(_t2701_line "$T2701_P200_400")"

# --- W2 : AC3, moitié désarmée ----------------------------------------------
#
# ROUGE AVANT : aucun champ de provenance n'existait.

T2701_DISARMED=$(_t2701_emit_probe 400 __NONE__)
T2701_DISARMED_LINE=$(_t2701_line "$T2701_DISARMED")
assert_eq "W2 contre-vacuité: la sonde désarmée rend bien une ligne" "non-vide" \
    "$([ -n "$T2701_DISARMED_LINE" ] && echo non-vide || echo vide)"

assert_contains "W2 (AC3): budget désarmé ⇒ ceiling_source=disarmed_fallback" \
    "ceiling_source=disarmed_fallback" "$T2701_DISARMED_LINE"
# D2 : `ceiling=` porte le plafond RÉSOLU. Sans le 150, le 243 qui l'accompagne
# serait un nombre sans dérivation possible — « un nombre plausible, présenté
# avec autorité », la classe que l'ancre de `_PLAN_SIZE_TOTAL_RE` a dû fermer.
assert_contains "W2 (D2): et ceiling=150, le plafond RÉSOLU" \
    "ceiling=150 ceiling_source=disarmed_fallback" "$T2701_DISARMED_LINE"
assert_not_contains "W2 (D2): la ligne n'écrit JAMAIS ceiling=none" \
    "ceiling=none" "$T2701_DISARMED_LINE"
assert_contains "W2: la borne du repli est celle de 150 tours" \
    "per_flight_bound_loc=${T2701_B150} " "$T2701_DISARMED_LINE"
# Le repli n'emprunte PAS le `maxTurns=200` amont de claude-pilot : ce 200
# appartient à un composant qu'on ne possède pas, et un rollback est une posture
# d'incident.
assert_not_contains "W2: le repli ne prend JAMAIS la borne de 200 tours" \
    "per_flight_bound_loc=${T2701_B200}" "$T2701_DISARMED_LINE"
# Les deux faits se lisent ENSEMBLE, sans jointure : la valeur brute d'argv est
# sur la ligne immédiatement au-dessus, et `ceiling_source=` est le lien.
assert_contains "W2: la ligne sœur pilot_budget_armed max_turns=none est sur la même sortie" \
    "pilot_budget_armed max_turns=none" "$(_t2701_err "$T2701_DISARMED")"

# --- W2-bis : D4, un plafond d'argv illisible a sa propre ligne -------------
#
# Population mesurée aujourd'hui : VIDE — le résolveur amont n'assigne jamais que
# `""` ou des chiffres. Le garde-fou existe pour la raison opératoire :
# `_plan_size_per_flight_bound` fait de l'ARITHMÉTIQUE sur son argument, et
# l'argv est la seule entrée de cette fonction qui ne vienne pas d'un résolveur
# de la maison.

T2701_BADMT=$(_t2701_emit_probe 400 abc)
assert_eq "W2-bis contre-vacuité: la sonde à plafond illisible rend bien du stderr" "non-vide" \
    "$([ -n "$(_t2701_err "$T2701_BADMT")" ] && echo non-vide || echo vide)"
assert_contains "W2-bis (D4): un plafond d'argv illisible obtient sa propre ligne" \
    "plan_size_flight_ceiling_invalid" "$(_t2701_err "$T2701_BADMT")"
assert_contains "W2-bis (D4): puis la borne retombe sur le repli, provenance dite" \
    "ceiling=150 ceiling_source=disarmed_fallback" "$(_t2701_line "$T2701_BADMT")"
assert_not_contains "W2-bis: aucune arithmétique n'est tentée sur la valeur illisible" \
    "ceiling=abc" "$(_t2701_line "$T2701_BADMT")"
# Contre-vacuité de la première : le cas nominal n'émet PAS cette ligne. Sans
# elle, une ligne `*_invalid` émise inconditionnellement passerait pour une garde.
assert_not_contains "W2-bis: un plafond valide n'émet AUCUNE ligne *_ceiling_invalid" \
    "plan_size_flight_ceiling_invalid" "$(_t2701_err "$T2701_P200_400")"

# --- W3 : AC3, moitié plancher, et la note est CONDITIONNELLE ---------------
#
# ROUGE PAR MUTATION, consigné : émettre la note inconditionnellement fait tirer
# la dernière assertion ; écrire `${_PLAN_SIZE_PER_FLIGHT_NOTE}` sans le `:+`
# produit un `per_flight_note=` vide et la fait tirer aussi.

T2701_FLOOR_UNDER=$(_t2701_emit_probe 400 "$T2707_UNDER")
T2701_FLOOR_EXACT=$(_t2701_emit_probe 400 "$T2707_FLOOR")
for t2701_out in "$T2701_FLOOR_UNDER" "$T2701_FLOOR_EXACT"; do
    assert_eq "W3 contre-vacuité: la sonde de plancher rend bien une ligne" "non-vide" \
        "$([ -n "$(_t2701_line "$t2701_out")" ] && echo non-vide || echo vide)"
done

assert_contains "W3 (AC3): plafond $T2707_UNDER (sous le plancher) ⇒ borne 0, et la note le DIT" \
    "per_flight_bound_loc=0 ceiling=$T2707_UNDER ceiling_source=resolved per_flight_verdict=over_bound per_flight_note=ceiling_below_pipeline_floor" \
    "$(_t2701_line "$T2701_FLOOR_UNDER")"
assert_contains "W3 (AC3): plafond $T2707_FLOOR (= le plancher exact) ⇒ même chose" \
    "per_flight_bound_loc=0 ceiling=$T2707_FLOOR ceiling_source=resolved per_flight_verdict=over_bound per_flight_note=ceiling_below_pipeline_floor" \
    "$(_t2701_line "$T2701_FLOOR_EXACT")"
assert_not_contains "W3: et JAMAIS une borne négative" \
    "per_flight_bound_loc=-" "$(_t2701_line "$T2701_FLOOR_UNDER")"
# LA MOITIÉ QUI COMPTE, et qui est aussi la contre-vacuité des deux précédentes :
# sans elle, une note émise inconditionnellement les ferait passer toutes les deux.
assert_not_contains "W3 (D4): un plafond de 200 ne porte AUCUN per_flight_note=" \
    "per_flight_note=" "$(_t2701_line "$T2701_P200_400")"
assert_not_contains "W3 (D4): ni un plafond de 150" \
    "per_flight_note=" "$(_t2701_line "$T2701_P150_400")"

# --- W4 : AC2, PORTE 3 NE REFUSE RIEN ---------------------------------------
#
# ROUGE PAR MUTATION : insérer un `return 1` après l'émission fait tirer la
# première assertion.
#
# Un plan à 900 lignes dispatché à 150 tours PASSE la borne par PR (1 000) et
# explose la borne par vol (243). C'est exactement la population que porte 3 doit
# MESURER sans la bloquer : un plan déjà groomé ne repasse par aucune porte de
# groom au dispatch suivant, donc refuser ici gèlerait tout `docs/plans/`.

T2701_BIG=$(_t2701_emit_probe 900 150)
T2701_BIG_ERR=$(_t2701_err "$T2701_BIG")
assert_eq "W4 contre-vacuité: la sonde du gros plan rend bien du stderr" "non-vide" \
    "$([ -n "$T2701_BIG_ERR" ] && echo non-vide || echo vide)"

assert_eq "W4 (AC2): l'émetteur rend 0 sur un plan très au-dessus de la borne par vol" \
    "0" "$(_t2701_rc "$T2701_BIG")"
assert_contains "W4 (AC2): et la ligne est émise, COMPLÈTE" \
    "total_loc=900 threshold_loc=1000 verdict=under_threshold per_flight_bound_loc=${T2701_B150} ceiling=150 ceiling_source=resolved per_flight_verdict=over_bound" \
    "$(_t2701_line "$T2701_BIG")"
for t2701_refus in 'REFUSED' 'abort' 'PIPELINE FAILURE'; do
    assert_not_contains "W4 (AC2): aucun vocabulaire de refus sur la sortie — $t2701_refus" \
        "$t2701_refus" "$T2701_BIG_ERR"
done
# LE CONTRÔLE QUI COMPTE : la ligne émise AVANT est toujours là, donc rien n'a
# été court-circuité en amont. Sans elle, une fonction qui sortirait en tête
# rendrait les trois `assert_not_contains` ci-dessus verts.
assert_contains "W4: la ligne pilot_budget_armed, émise AVANT, est toujours là" \
    "pilot_budget_armed max_turns=150" "$T2701_BIG_ERR"

# --- W5 : un total illisible rend `unknown`, dans les DEUX unités -----------
#
# ROUGE AVANT : le champ n'existait pas. ROUGE PAR MUTATION : sortir le calcul
# par vol du `case` lui fait comparer `absent` à un entier.
#
# Les deux verdicts partagent la MÊME branche de parsabilité, et ce test est ce
# qui interdit qu'ils divergent — un `per_flight_verdict=under_bound` sur un
# total absent serait un `0` déguisé en mesure (*un `null` n'est jamais un `0`*,
# mika#2331).

T2701_ABSENT=$(_t2701_emit_probe "" 150)
T2701_UNPARSABLE=$(_t2701_emit_probe "mille-deux-cents" 150)
for t2701_out in "$T2701_ABSENT" "$T2701_UNPARSABLE"; do
    assert_eq "W5 contre-vacuité: la sonde à total illisible rend bien une ligne" "non-vide" \
        "$([ -n "$(_t2701_line "$t2701_out")" ] && echo non-vide || echo vide)"
done

assert_contains "W5: total absent ⇒ verdict=unknown ET per_flight_verdict=unknown" \
    "total_loc=absent threshold_loc=1000 verdict=unknown per_flight_bound_loc=${T2701_B150} ceiling=150 ceiling_source=resolved per_flight_verdict=unknown" \
    "$(_t2701_line "$T2701_ABSENT")"
# Les deux VALEURS restent distinctes sur la ligne, parce que leurs remèdes sont
# opposés — groomer le plan, ou réparer le motif.
assert_contains "W5: total illisible ⇒ idem, et la valeur reste distincte d'absent" \
    "total_loc=mille-deux-cents threshold_loc=1000 verdict=unknown per_flight_bound_loc=${T2701_B150} ceiling=150 ceiling_source=resolved per_flight_verdict=unknown" \
    "$(_t2701_line "$T2701_UNPARSABLE")"
assert_not_contains "W5: un total absent ne rend JAMAIS un verdict par vol chiffré" \
    "per_flight_verdict=under_bound" "$(_t2701_line "$T2701_ABSENT")"
assert_not_contains "W5: ni sur un total illisible" \
    "per_flight_verdict=over_bound" "$(_t2701_line "$T2701_UNPARSABLE")"

# --- W6 : AC1, L'ARGV DÉCIDE, et le discriminant est COMPORTEMENTAL ---------
#
# ROUGE PAR MUTATION, consigné : remplacer le plafond d'argv par l'état amont
# `$_PILOT_MAX_TURNS` fait tirer le discriminant comportemental ET la troisième
# assertion de source — les deux moitiés, ce qui est la preuve qu'elles mesurent
# la même chose par deux chemins.
#
# `loop-substrate` dans les labels ET 200 dans l'environnement, mais
# `--max-turns 150` dans l'argv. Un scan de source seul dirait « le mot `LABELS`
# n'apparaît pas », ce qui est vrai de n'importe quel code qui lirait le plafond
# par une autre porte dérobée.

T2701_ARGV_WINS=$(_t2701_emit_probe 400 150 "p1-important,ready,loop-substrate" 200)
T2701_ARGV_LINE=$(_t2701_line "$T2701_ARGV_WINS")
assert_eq "W6 contre-vacuité: la sonde de discriminant rend bien une ligne" "non-vide" \
    "$([ -n "$T2701_ARGV_LINE" ] && echo non-vide || echo vide)"
# CONTRÔLE POSITIF de la sonde : la chaîne amont a réellement tourné et a
# réellement résolu 200 par le label. Sans lui, « l'argv gagne » se prouverait
# contre un environnement vide, c'est-à-dire contre rien.
assert_contains "W6 contre-vacuité: la chaîne amont a bien résolu 200 par le label" \
    "source=label label=loop-substrate" "$(_t2701_err "$T2701_ARGV_WINS")"

assert_contains "W6 (AC1): l'ARGV décide — ceiling=150 malgré loop-substrate" \
    "ceiling=150 ceiling_source=resolved" "$T2701_ARGV_LINE"
assert_contains "W6 (AC1): et la borne dérivée est celle de 150 tours" \
    "per_flight_bound_loc=${T2701_B150} " "$T2701_ARGV_LINE"
assert_not_contains "W6: la ligne ne porte JAMAIS le plafond que les labels résolvent" \
    "ceiling=200" "$T2701_ARGV_LINE"
assert_not_contains "W6: ni la borne de 200 tours" \
    "per_flight_bound_loc=${T2701_B200}" "$T2701_ARGV_LINE"

# Les trois assertions de source, qui sont le DÉTECTEUR.
T2701_EMIT_SRC=$(sed -n '/^_emit_pilot_budget_line()/,/^}/p' "$DISPATCH_LIB" \
    | grep -vE '^[[:space:]]*#')
assert_eq "W6 contre-vacuité: le corps de _emit_pilot_budget_line a bien été extrait" "non-vide" \
    "$([ -n "$T2701_EMIT_SRC" ] && echo non-vide || echo vide)"
# mika#2542 AC5 : `PILOT_LABEL_TURN_CEILINGS` a UN SEUL lecteur. Un second
# lecteur de label serait la seconde table de classification de mika#2539.
assert_eq "W6 × mika#2542 AC5: l'émetteur ne nomme pas la table des labels" "0" \
    "$(printf '%s\n' "$T2701_EMIT_SRC" | grep -cF 'PILOT_LABEL_TURN_CEILINGS' || true)"
assert_eq "W6 (AC1): l'émetteur ne lit pas LABELS et ne résout pas le plafond" "0" \
    "$(printf '%s\n' "$T2701_EMIT_SRC" | grep -cE '(\$\{?LABELS\b|_pilot_max_turns)' || true)"
# L'ancre porte `\b`, donc les trois champs de diagnostic que l'émetteur lit
# légitimement (`_SOURCE`, `_INVALID`, `_LABEL`) ne sont PAS appariés. C'est
# l'ancre que V5 de mika#2693 emploie déjà, reprise telle quelle.
assert_eq "W6 (D1): l'émetteur ne lit pas \$_PILOT_MAX_TURNS au sens strict" "0" \
    "$(printf '%s\n' "$T2701_EMIT_SRC" | grep -cE '\$\{?_PILOT_MAX_TURNS\b' || true)"
# Contre-vacuité de l'ancre elle-même : les champs de diagnostic SONT bien lus,
# donc une ancre trop large tirerait au lieu de dormir.
assert_eq "W6 contre-vacuité: les champs de diagnostic amont sont bien lus, eux" "yes" \
    "$(grep -qE -- '\$\{?_PILOT_MAX_TURNS_(SOURCE|INVALID|LABEL)' <<<"$T2701_EMIT_SRC" \
        && echo yes || echo non-trouvé)"

# --- W7 : anti-vacuité, hermétisme, et l'ordre des champs -------------------

# `plan=` EST LE DERNIER CHAMP : assertion sur le SUFFIXE, pas sur la présence.
# C'est la propriété de parsabilité de la ligne — `plan=` porte un chemin, donc
# la seule valeur qui pourrait un jour contenir un espace ; un champ terminal
# reste parsable, un champ au milieu ne l'est plus. Elle se perd en ajoutant un
# champ sans y penser, et aucune assertion de présence ne le verrait.
assert_eq "W7: plan= est le DERNIER champ de la ligne" "yes" \
    "$(case "$(_t2701_line "$T2701_P200_400")" in
        *" plan=${T2701_PLAN_PATH}") echo yes ;;
        *) echo "non: $(_t2701_line "$T2701_P200_400")" ;;
    esac)"
assert_eq "W7: …y compris quand per_flight_note= s'intercale" "yes" \
    "$(case "$(_t2701_line "$T2701_FLOOR_UNDER")" in
        *"per_flight_note=ceiling_below_pipeline_floor plan=${T2701_PLAN_PATH}") echo yes ;;
        *) echo "non: $(_t2701_line "$T2701_FLOOR_UNDER")" ;;
    esac)"

# Les quatre champs sur UNE SEULE ligne, dans l'ordre prescrit — une assertion
# sur la ligne entière, et non quatre `contains` indépendants qui passeraient sur
# quatre lignes différentes.
assert_contains "W7: les quatre champs sont sur UNE ligne, dans l'ordre prescrit" \
    "verdict=under_threshold per_flight_bound_loc=${T2701_B200} ceiling=200 ceiling_source=resolved per_flight_verdict=under_bound plan=" \
    "$(_t2701_line "$T2701_P200_400")"

# UN SEUL SITE D'ÉMISSION. Redondant avec S10 de mika#2636, et assumé comme tel :
# S10 est sous AC4 et ne doit pas bouger, celle-ci dit POURQUOI les champs neufs
# n'ont pas le droit de s'émettre ailleurs.
assert_eq "W7: un seul site d'émission de plan_size_estimate" "1" \
    "$(grep -vE '^[[:space:]]*#' "$DISPATCH_LIB" | grep -cF 'plan_size_estimate total_loc=' || true)"

# Le bloc de test lui-même est extrait non vide : une section renommée ou
# déplacée qui ne s'exécuterait plus serait silencieusement « verte ».
T2701_TEST_BLOCK=$(sed -n '/^# mika#2701 — PORTE 3 : la ligne/,/^# --- dispatch-lib parse toujours/p' "$0")
assert_eq "W7 contre-vacuité: le bloc de test mika#2701 est extrait non vide" "non-vide" \
    "$([ -n "$T2701_TEST_BLOCK" ] && echo non-vide || echo vide)"

# HERMÉTISME : aucune sonde de cette section n'appelle `gh`. Tout est passé en
# littéral à l'émetteur. Un test qui interrogerait GitHub serait rouge hors
# réseau et vert pour la mauvaise raison.
assert_eq "W7 hermétisme: la section n'invoque jamais \`gh\`" "0" \
    "$(printf '%s\n' "$T2701_TEST_BLOCK" | grep -vE '^[[:space:]]*#' | grep -cE '(^|[^A-Za-z0-9_-])gh[[:space:]]' || true)"

# FIRE-DISPOSITION, option (a) : la table d'exceptions des scans de source de
# cette section est DÉCLARÉE et VIDE, et son vide est asserté à l'exécution.
# Déclarée pour que le prochain qui veut y mettre une entrée voie d'abord qu'elle
# existe exprès ; assertée vide pour qu'une entrée ajoutée en silence tire. Les
# détecteurs partent ARMÉS — doctrine mika#2201.
T2701_SOURCE_SCAN_ALLOWLIST=()
assert_eq "W7: table d'exceptions des scans de source (W6, W7) — zero entries" \
    "0" "${#T2701_SOURCE_SCAN_ALLOWLIST[@]}"

# --- dispatch-lib parse toujours -------------------------------------------
T2545_RC=0
bash -n "$DISPATCH_LIB" 2>/dev/null || T2545_RC=$?
assert_eq "dispatch-lib.sh passe bash -n" "0" "$T2545_RC"

# --- mika#2029 : un démon qui porte du code d'egress ne survit plus à son code

echo ""
echo "Test mika#2029: fraîcheur du démon helper — le code installé bat la vivacité"
echo "------------------------------------------------------------"

# `_pilot_flight_fixture <état> <répertoire>` — pose dans <répertoire> l'état des
# fichiers qu'un pilote laisse derrière lui, tel qu'il a été MESURÉ sur l'hôte
# (mika#3031). Partagé par les DEUX sondes de fraîcheur, pour qu'elles ne
# puissent pas en porter deux copies qui divergeraient le jour où l'une bouge.
#
# CE QUE LA MESURE DIT. Le `.log` naît au lancement du pilote et s'écrit jusqu'à
# sa sortie ; le `.stderr` naît À LA SORTIE — il est copié après `PILOT_EXIT=$?`.
# Pendant le vol, il n'existe pas. Sur trois vols mesurés, l'écart entre la
# dernière écriture du `.log` et la naissance du `.stderr` va de +0,6 s à +3,3 s.
#
# CE QUE LES FIXTURES D'AVANT FABRIQUAIENT. Un `*.stderr` frais, c'est-à-dire
# l'état d'un pilote DÉJÀ SORTI — jamais celui d'un vol. Les deux tests de
# déférence étaient donc verts sur un état qui n'arrive pas pendant un vol, et
# muets sur le seul qui arrive.
#
# L'ÂGE posé sur le `.log` est ce qui discrimine un vol d'un `.log` orphelin pour
# de bon : l'hôte en porte 878 sur 3 539 `.log`, et le plus jeune orphelin MORT a
# 11,5 jours. Un signal qui ne regarderait que l'appariement resterait vrai à
# jamais sur ces 878, donc gèlerait la relance pour toujours — c'est-à-dire
# mika#2780 réintroduit par le correctif de mika#3031.
_pilot_flight_fixture() {   # $1 = état, $2 = répertoire de logs
    local state="$1" dir="$2" id age_s
    case "$state" in
        # un vol qui vient de naître, puis un vol plus vieux que l'ancienne
        # fenêtre de 300 s : la déférence ne doit dépendre d'aucune fenêtre tant
        # qu'un pilote vole
        deferred)     id=vol-en-cours; age_s=0 ;;
        deferred_old) id=vol-ancien;   age_s=600 ;;
        # un pilote SORTI : les deux fichiers, tous deux frais. Il n'a plus de
        # tunnel CONNECT à couper, donc il ne doit plus rien différer
        exited)       id=vol-sorti;    age_s=0 ;;
        # un `.log` que plus aucun pilote n'écrit et que plus aucun `.stderr` ne
        # viendra apparier
        orphan)       id=vol-orphelin; age_s=259200 ;;
        *)            return 0 ;;
    esac
    printf 'ligne de vol %s\n' "$id" > "$dir/$id.log"
    if [ "$state" = exited ]; then
        printf 'sortie de %s\n' "$id" > "$dir/$id.stderr"
    fi
    if [ "$age_s" -gt 0 ]; then
        touch -d "-${age_s} seconds" "$dir/$id.log"
    fi
    return 0
}

# CONTRÔLE DE L'INSTRUMENT, et il est tiré AVANT les assertions qui en dépendent.
#
# L'âge de la fixture est posé par `touch -d` sous forme relative. Sur un `touch`
# qui ne la connaît pas, le `.log` resterait FRAIS : `vol-ancien` deviendrait
# indiscernable de `vol-en-cours`, `vol-orphelin` d'un vol, et les deux
# assertions passeraient au vert sur le mauvais état. Cette ligne mesure donc
# l'âge plutôt que de le supposer — et elle est aussi la forme la plus nue de ce
# que le vol établit : un `.log` de 600 s est HORS d'une fenêtre de 300 s, donc
# tout prédicat fenêtré à 300 s rend faux sur un vol de cet âge.
T3031_FIXTURE_DIR=$(mktemp -d)
_pilot_flight_fixture deferred_old "$T3031_FIXTURE_DIR"
T3031_FIXTURE_AGE="$(
    _cut300=$(date -u -d "-300 seconds" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)
    _cut1800=$(date -u -d "-1800 seconds" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)
    _in300=$(find "$T3031_FIXTURE_DIR" -maxdepth 1 -name '*.log' \
        -newermt "${_cut300:-1970-01-01T00:00:00Z}" -print -quit 2>/dev/null)
    _in1800=$(find "$T3031_FIXTURE_DIR" -maxdepth 1 -name '*.log' \
        -newermt "${_cut1800:-1970-01-01T00:00:00Z}" -print -quit 2>/dev/null)
    printf '%s %s' \
        "$([ -n "$_in300" ] && echo dedans || echo dehors)" \
        "$([ -n "$_in1800" ] && echo dedans || echo dehors)"
)"
assert_eq "mika#3031 instrument: un vol de 600 s est hors d'une fenêtre de 300 s, dans celle de 1800 s" \
    "dehors dedans" "$T3031_FIXTURE_AGE"
rm -rf "$T3031_FIXTURE_DIR"

# L'autre moitié du contrôle : AUCUNE fixture de vol ne pose de `.stderr`. C'est
# la propriété que les fixtures d'avant violaient, et un `.stderr` qui
# reviendrait en douce rendrait les tests de déférence verts pour la mauvaise
# raison. Compté sur les quatre états à la fois, `<.log>/<.stderr>`.
T3031_FIXTURE_SHAPE="$(
    for _s in deferred deferred_old exited orphan; do
        _d=$(mktemp -d)
        _pilot_flight_fixture "$_s" "$_d"
        printf '%s=%s/%s ' "$_s" \
            "$(find "$_d" -maxdepth 1 -name '*.log' 2>/dev/null | wc -l | tr -d ' ')" \
            "$(find "$_d" -maxdepth 1 -name '*.stderr' 2>/dev/null | wc -l | tr -d ' ')"
        rm -rf "$_d"
    done
)"
assert_eq "mika#3031 instrument: seul l'état « sorti » pose un \`.stderr\`" \
    "deferred=1/0 deferred_old=1/0 exited=1/1 orphan=1/0 " "$T3031_FIXTURE_SHAPE"

# `_daemon_freshness_probe <état> [lib]` — monte un VRAI porteur de port sur un
# port éphémère, met l'état en place, rappelle `_ensure_pilot_helper`, et rend
# ce que la garde en a fait :
#
#   rc=<n> token=<fresh|stale|stale_deferred|undecidable|none> launches=<n>
#   first=<alive|dead> listening=<yes|no>
#
# `token=none` est l'état NOMINAL silencieux : `fresh` n'écrit rien (D5).
#
# Le second paramètre est le CROCHET DE CONTRE-VACUITÉ (V5) : pointé sur une
# copie de `main`, l'état `stale` y rend `token=none launches=1 first=alive` —
# le chemin « already alive » y retourne 0 en silence, sans jamais regarder
# quelle version écoute. C'est la mesure qui dit que ce bloc n'est pas vide.
_daemon_freshness_probe() {
    local state="$1" lib="${2:-$DISPATCH_LIB}"
    local tmp port bin addon ghaddon ca err rc token launches first listening p i

    tmp=$(mktemp -d)
    mkdir -p "$tmp/bin" "$tmp/pilotlogs" "$tmp/helperlog"
    : > "$tmp/launches"

    # Port éphémère, JAMAIS 8892 (R4) : la suite tourne sur l'hôte de
    # l'opérateur et ne doit toucher aucun démon réel. Rien ici n'appelle
    # `fuser -k` : la sonde tue par pid, et uniquement les pids que son propre
    # faux démon a inscrits.
    port=$(python3 -c '
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
')
    bin="$tmp/bin/mitmdump"
    addon="$tmp/bin/anthropic-addon.py"
    ghaddon="$tmp/bin/github-addon.py"
    ca="$tmp/bin/ca.pem"

    # Un faux mitmdump qui ÉCOUTE VRAIMENT : la garde juge un porteur de port,
    # pas un nom de processus. Il inscrit son propre pid — `exec` le conserve —
    # pour que la sonde compte les lancements et sache si le premier porteur a
    # bien été tué.
    cat > "$bin" <<'FAKE_MITMDUMP'
#!/bin/bash
_port=""; _prev=""
for _a in "$@"; do [ "$_prev" = "--listen-port" ] && _port="$_a"; _prev="$_a"; done
echo "$$" >> "$(dirname "$0")/../launches"
exec python3 -c '
import socket, sys, time
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1])))
s.listen(5)
time.sleep(120)
' "$_port"
FAKE_MITMDUMP
    chmod +x "$bin"
    printf '# anthropic addon\n' > "$addon"
    printf '# github addon\n' > "$ghaddon"
    printf '# ca\n' > "$ca"

    # Le code est posé AVANT le lancement : c'est l'état nominal, et le contrôle
    # négatif V1 en dépend. La seconde pleine met la comparaison de mtime hors de
    # portée d'un `[ -nt ]` qui ne comparerait que les secondes.
    sleep 1.1

    err="$tmp/err"
    (
        # shellcheck disable=SC1090
        source "$lib"
        _PILOT_HELPER_BIN="$bin"
        _PILOT_HELPER_PORT="$port"
        _PILOT_HELPER_ADDON="$addon"
        _PILOT_GH_HELPER_ADDON="$ghaddon"
        _PILOT_HELPER_CA="$ca"
        _PILOT_HELPER_LOG="$tmp/helperlog/helper.log"
        PILOT_LOG_DIR="$tmp/pilotlogs"

        _ensure_pilot_helper >/dev/null 2>&1 || true   # amorçage : le démon d'origine

        # `make install` réécrit l'addon sous le démon déjà lancé.
        case "$state" in
            stale|deferred|deferred_old|exited|orphan|undecidable)
                sleep 1.1; touch "$ghaddon" ;;
        esac
        # L'état des fichiers de vol, mesuré plutôt que fabriqué (mika#3031).
        _pilot_flight_fixture "$state" "$tmp/pilotlogs"
        if [ "$state" = undecidable ]; then
            # Un porteur que la découverte ne rend pas. L'état de PÉREMPTION est
            # identique à V2 : seule la lisibilité du porteur change, donc la
            # sonde distingue bien `undecidable` de `stale`.
            fuser() { return 1; }
        fi

        _ensure_pilot_helper >/dev/null 2>"$err"
    ) && rc=0 || rc=$?

    token=$(grep -oE -m1 'pilot_daemon_freshness\.[a-z_]+' "$err" 2>/dev/null || true)
    token="${token#pilot_daemon_freshness.}"
    [ -n "$token" ] || token=none
    launches=$(wc -l < "$tmp/launches" | tr -d ' ')

    p=$(head -1 "$tmp/launches" 2>/dev/null || true)
    first=dead
    i=0
    while [ $i -lt 10 ]; do
        if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then first=alive; else first=dead; break; fi
        sleep 0.05
        i=$((i + 1))
    done

    listening=no
    if python3 -c '
import socket, sys
s = socket.socket()
s.settimeout(1)
try:
    s.connect(("127.0.0.1", int(sys.argv[1]))); s.close()
except OSError:
    sys.exit(1)
' "$port" 2>/dev/null; then listening=yes; fi

    while read -r p; do kill "$p" 2>/dev/null || true; done < "$tmp/launches"
    rm -rf "$tmp"
    printf 'rc=%s token=%s launches=%s first=%s listening=%s' \
        "$rc" "$token" "$launches" "$first" "$listening"
}

# SKIP BRUYANT (mika#2149, troisième colonne) : sans `fuser`, la découverte du
# porteur rend `undecidable` partout et les quatre sondes mesureraient le même
# rien. Un bloc de porte qui n'a pas pu s'armer ne doit pas se lire comme un vert.
if ! command -v fuser >/dev/null 2>&1; then
    SKIPPED=$((SKIPPED + 1))
    echo "  ⊘ SKIP mika#2029 — 'fuser' introuvable : la garde de fraîcheur identifie"
    echo "    le porteur du port par identité de socket et ne peut rien mesurer sans lui."
    echo "    Remède : installer psmisc (Debian/Ubuntu) ou sys-process/psmisc (Gentoo)."
else
    # V1 — CONTRÔLE NÉGATIF, et contrôle de l'instrument : le comparateur est
    # l'ordre des mtimes entre un fichier et `/proc/<pid>` (D2). Un `/proc/<pid>`
    # dont le mtime ne serait PAS l'instant de démarrage rendrait cette ligne
    # rouge — c'est le signal de bascule vers le repli nommé du plan
    # (`/proc/<pid>/stat` champ 22 + `btime`), et la raison pour laquelle V1
    # s'écrit en premier.
    assert_eq "V1 contrôle négatif: code posé avant le démon ⇒ fresh, silencieux, aucun TERM" \
        "rc=0 token=none launches=1 first=alive listening=yes" \
        "$(_daemon_freshness_probe fresh)"

    # V2 — CONTRÔLE POSITIF. Un addon réinstallé sous le démon : jeton `stale`,
    # le porteur d'origine est mort, un nouveau démon écoute.
    assert_eq "V2 contrôle positif: addon réinstallé ⇒ stale, porteur mort, démon relancé" \
        "rc=0 token=stale launches=2 first=dead listening=yes" \
        "$(_daemon_freshness_probe stale)"

    # V3 — DÉFÉRENCE (D4). Même état que V2, plus l'état MESURÉ d'un vol dans
    # PILOT_LOG_DIR — un `.log` qui s'écrit, aucun `.stderr`. Tuer le mitmdump
    # sous un pilote qui stream fabriquerait la classe de panne que mika#2029
    # existe pour éteindre. Aucun TERM, rc 0, et le prochain dispatch sans frère
    # en vol relancera (auto-guérissant).
    assert_eq "V3 déférence: pilote frère en vol ⇒ stale_deferred, aucun TERM" \
        "rc=0 token=stale_deferred launches=1 first=alive listening=yes" \
        "$(_daemon_freshness_probe deferred)"

    # V3b — LE VOL QUI DURE. Même état que V3, le `.log` vieilli de 600 s. C'est
    # l'état que les 7 relances mesurées par le ticket ont rencontré : leurs vols
    # avaient 79, 103, 189, 512, 679, 1 351 et 1 439 s. Un prédicat fenêtré à
    # 300 s rend faux sur cinq d'entre eux, et c'est exactement ce que fait
    # celui d'avant — voir le test de bonne foi plus bas.
    assert_eq "V3b déférence: un vol de plus de 300 s diffère quand même" \
        "rc=0 token=stale_deferred launches=1 first=alive listening=yes" \
        "$(_daemon_freshness_probe deferred_old)"

    # V3c — LE PILOTE SORTI NE DIFFÈRE PLUS. Les deux fichiers, tous deux frais.
    # Le `.stderr` quitte le prédicat : il naît à la sortie, il ne témoigne
    # d'aucun vol, et sa seule contribution d'avant était de différer la relance
    # 300 s après chaque vol FINI. Un pilote sorti n'a plus de tunnel CONNECT à
    # couper, donc le démon périmé est relancé tout de suite.
    assert_eq "V3c sorti: \`.log\` et \`.stderr\` tous deux frais ⇒ stale, relance" \
        "rc=0 token=stale launches=2 first=dead listening=yes" \
        "$(_daemon_freshness_probe exited)"

    # V3d — LE CONTRÔLE NÉGATIF QUI COMPTE VRAIMENT (AC2). Un `.log` de trois
    # jours sans `.stderr` : un vol tué par SIGKILL n'en aura jamais. L'hôte en
    # porte 878, et un appariement SANS plafond d'ancienneté resterait vrai sur
    # eux à jamais — la relance gelée pour toujours, c'est-à-dire mika#2780
    # réintroduit par ce correctif-ci. Le plafond est donc armé, et cette ligne
    # est ce qui le tient.
    assert_eq "V3d orphelin: un \`.log\` de 3 jours sans \`.stderr\` ⇒ stale, relance" \
        "rc=0 token=stale launches=2 first=dead listening=yes" \
        "$(_daemon_freshness_probe orphan)"

    # V4 — INDÉCIDABLE. Le port est tenu, mais la découverte ne rend pas son
    # porteur. « On ne sait pas » n'est pas « périmé » : aucun TERM, rc 0, et la
    # ligne le dit plutôt que de laisser le silence passer pour un verdict.
    assert_eq "V4 indécidable: porteur non identifiable ⇒ undecidable, aucun TERM" \
        "rc=0 token=undecidable launches=1 first=alive listening=yes" \
        "$(_daemon_freshness_probe undecidable)"

    # V5 — CONTRE-VACUITÉ, constatée le 2026-10-16 et consignée dans la PR. Le
    # crochet `lib` ci-dessus, pointé sur une copie de `main`
    # (`git show origin/main:skills/bundled/_shared/dispatch-lib.sh`), rend sur
    # l'état EXACT de V2 :
    #
    #     rc=0 token=none launches=1 first=alive listening=yes
    #
    # Aucun jeton, aucune relance, le porteur périmé sert encore. C'est la panne
    # de mika#2029 reproduite à la demande, et la preuve que les quatre lignes
    # ci-dessus mesurent le correctif plutôt que le décor. Non assertée en
    # permanence : l'exécuter exigerait de lire une autre révision depuis la
    # suite, donc un test vert hors réseau et rouge en archive détachée.
fi

# Le jeton `fresh` ne doit JAMAIS écrire de ligne : une ligne par dispatch sur
# l'état nominal noierait les quatre autres. Le verdicteur en porte donc
# exactement TROIS — `undecidable`, `stale_deferred`, `stale` — et le quatrième
# (`stale_unstoppable`) vit chez l'arrêteur. Compté plutôt que cherché : un `0`
# serait aussi ce que rendrait une extraction vide.
T2029_VERDICT_BLOCK=$(awk '/^_pilot_daemon_freshness\(\)/,/^}$/' "$DISPATCH_LIB")
assert_eq "mika#2029: le verdicteur écrit 3 lignes nommées, aucune pour \`fresh\`" \
    "3 0" \
    "$(printf '%s\n' "$T2029_VERDICT_BLOCK" | grep -c 'pilot_daemon_freshness\.' || true) $(printf '%s\n' "$T2029_VERDICT_BLOCK" | grep -c 'pilot_daemon_freshness\.fresh' || true)"

# --- mika#3031 : bonne foi — les trois causes sont reproductibles -------------

echo ""
echo "Test mika#3031: bonne foi — chaque cause du signal « frère en vol » se rejoue"
echo "------------------------------------------------------------"

# T3 (AC3) — LA CAUSE A, reproduite à la demande. Sur la fixture d'un vol de
# 600 s, le prédicat d'AVANT et celui d'APRÈS sont tirés côte à côte, et ils ne
# disent pas la même chose : l'ancien rend FAUX sur un pilote vivant.
#
# L'ancien prédicat est RECOPIÉ EN LIGNE plutôt que lu dans une autre révision.
# C'est la raison pour laquelle V5 et R4 ne sont, eux, pas assertés en
# permanence : lire `origin/main` depuis la suite donnerait un test vert hors
# réseau et rouge en archive détachée. Il tient en un `find`, donc le recopier ne
# coûte rien et le garde exécutable partout.
T3031_T3_DIR=$(mktemp -d)
_pilot_flight_fixture deferred_old "$T3031_T3_DIR"
T3031_T3="$(
    # shellcheck disable=SC1090
    source "$DISPATCH_LIB" 2>/dev/null || true
    _old=$(find "$T3031_T3_DIR" -maxdepth 1 -name '*.stderr' \
        -newermt "-300 seconds" -print -quit 2>/dev/null)
    PILOT_LOG_DIR="$T3031_T3_DIR"
    _pilot_sibling_pilot_in_flight; _rc=$?
    case "$_rc" in
        0) _new=vrai ;;
        1) _new=faux ;;
        *) _new="rc$_rc" ;;
    esac
    printf 'avant=%s après=%s' "$([ -n "$_old" ] && echo vrai || echo faux)" "$_new"
)"
assert_eq "T3 bonne foi (cause A): sur un vol de 600 s, l'ancien prédicat rend faux, le nouveau vrai" \
    "avant=faux après=vrai" "$T3031_T3"
rm -rf "$T3031_T3_DIR"

# T4 — CONTRÔLE DE FORME DU TIMESTAMP, sur un `.log` posé à un mtime CONNU
# plutôt qu'à un âge relatif : les deux coupures encadrent cet instant à une
# seconde près, de part et d'autre, donc une forme mal interprétée ne peut pas
# rendre la bonne réponse par chance.
#
# Ce que la ligne établit : la forme ISO 8601 absolue — celle que le prédicat
# emploie — est exacte DANS LES DEUX SENS. C'est l'assertion qui compte, parce
# qu'un `-newermt` mal interprété ne lève aucune erreur : il rend simplement le
# mauvais ensemble, et le signal devient faux en silence.
#
# Elle mesure `@epoch` en regard, et la mesure CORRIGE le grooming de ce ticket :
# la forme epoch est exacte elle aussi sous les deux `find` de ce parc (GNU
# findutils 4.10.0 et bfs 4.1.1). Le § M3 du plan lui prêtait une mauvaise
# interprétation ; le re-calcul montre que l'erreur était dans ses deux libellés
# d'instants, non dans la réponse de `find`. L'ISO absolu reste la forme retenue
# pour une autre raison, qui tient : c'est la seule que GNU documente. Que la
# source n'emploie ni l'une ni l'autre des deux autres formes est une propriété
# STRUCTURELLE, tenue par le scan S2 et non par cette ligne.
#
# `date -u -d` et `touch -d` en forme absolue sont supposés GNU, comme partout
# ailleurs dans cette suite (`_pilot_flight_fixture` vieillit déjà par `touch -d`).
T3031_T4_DIR=$(mktemp -d)
printf 'ligne de vol\n' > "$T3031_T4_DIR/connu.log"
touch -d "2026-03-18T12:00:00Z" "$T3031_T4_DIR/connu.log"
T3031_T4="$(
    _t4_probe() {   # $1 = instant de coupure ; rend trouve|rien
        if [ -n "$(find "$T3031_T4_DIR" -maxdepth 1 -name '*.log' \
            -newermt "$1" -print -quit 2>/dev/null)" ]; then echo trouve; else echo rien; fi
    }
    printf 'iso_avant=%s iso_apres=%s epoch_avant=%s epoch_apres=%s' \
        "$(_t4_probe '2026-03-18T11:59:59Z')" \
        "$(_t4_probe '2026-03-18T12:00:01Z')" \
        "$(_t4_probe "@$(date -u -d '2026-03-18T11:59:59Z' +%s)")" \
        "$(_t4_probe "@$(date -u -d '2026-03-18T12:00:01Z' +%s)")"
)"
assert_eq "T4 forme du timestamp: l'ISO absolu est exact dans les deux sens sur un mtime connu" \
    "iso_avant=trouve iso_apres=rien epoch_avant=trouve epoch_apres=rien" "$T3031_T4"
rm -rf "$T3031_T4_DIR"

# T5 — LA CAUSE B, tenue SANS dépendre du `find` de l'hôte. Un `find` hostile qui
# refuse tout instant relatif est monté par surcharge, et le signal doit rester
# vrai sur la fixture d'un vol. Sous un `find` réel la ligne ne prouverait rien :
# elle serait verte là où la forme relative est acceptée (les deux
# implémentations de ce parc) et n'aurait jamais tiré sur celle qui la refuse.
#
# La surcharge n'existe QUE dans le sous-shell de la sonde — définie au niveau du
# fichier, elle fuirait dans tous les blocs suivants.
#
# Elle TRACE tout `-newermt` qu'elle voit passer dans `$_T3031_T5_TRACE`, et cette
# trace est ce qui rend T5 non vide. Sans elle, T5 serait vert aussi bien quand la
# surcharge est atteinte que quand elle ne l'est pas — un doublon de V3b déguisé
# en mesure, puisque le prédicat corrigé ne passe plus aucun instant relatif.
_t3031_hostile_find() {
    local _prev="" _a
    for _a in "$@"; do
        if [ "$_prev" = "-newermt" ]; then
            [ -n "${_T3031_T5_TRACE:-}" ] && printf '%s\n' "$_a" >> "$_T3031_T5_TRACE"
            case "$_a" in
                -*|+*)
                    echo "find: hostile (mika#3031): refuse un instant relatif : $_a" >&2
                    return 1 ;;
            esac
        fi
        _prev="$_a"
    done
    command find "$@"
}

# CONTRÔLE DE L'INSTRUMENT, tiré avant l'assertion qui en dépend : la surcharge
# refuse-t-elle VRAIMENT le relatif, et laisse-t-elle VRAIMENT passer l'ISO ? Une
# surcharge qui déléguerait tout rendrait T5 vert sans rien avoir mesuré.
T3031_T5_INSTRUMENT="$(
    _d=$(mktemp -d)
    printf 'x\n' > "$_d/a.log"
    find() { _t3031_hostile_find "$@"; }
    _rel=$(find "$_d" -maxdepth 1 -name '*.log' -newermt "-1800 seconds" -print -quit 2>/dev/null)
    _iso=$(find "$_d" -maxdepth 1 -name '*.log' -newermt "1970-01-01T00:00:00Z" -print -quit 2>/dev/null)
    printf 'relatif=%s iso=%s' \
        "$([ -n "$_rel" ] && echo passe || echo refuse)" \
        "$([ -n "$_iso" ] && echo passe || echo refuse)"
    rm -rf "$_d"
)"
assert_eq "mika#3031 instrument: le \`find\` hostile refuse le relatif et accepte l'ISO" \
    "relatif=refuse iso=passe" "$T3031_T5_INSTRUMENT"

if ! command -v fuser >/dev/null 2>&1; then
    SKIPPED=$((SKIPPED + 1))
    echo "  ⊘ SKIP T5 mika#3031 — 'fuser' introuvable : la sonde de fraîcheur ne peut"
    echo "    rien mesurer sans lui (même cause que le SKIP de mika#2029 ci-dessus)."
    echo "    Remède : installer psmisc (Debian/Ubuntu) ou sys-process/psmisc (Gentoo)."
else
    T3031_T5_TRACE_FILE=$(mktemp)
    T3031_T5="$(
        _T3031_T5_TRACE="$T3031_T5_TRACE_FILE"
        find() { _t3031_hostile_find "$@"; }
        _daemon_freshness_probe deferred_old
    )"
    # `vu=oui` dit que la surcharge a bien été ATTEINTE dans le sous-shell de la
    # sonde, et `relatif=0` qu'aucun des instants qui y sont passés n'était
    # relatif — donc que le vert ci-dessus est celui du prédicat corrigé sous un
    # `find` hostile, et non celui d'un `find` réel qui n'aurait rien refusé.
    T3031_T5_SEEN="$(
        _n=$(wc -l < "$T3031_T5_TRACE_FILE" | tr -d ' ')
        _rel=$(grep -cE '^[-+]' "$T3031_T5_TRACE_FILE" || true)
        printf 'vu=%s relatif=%s' "$([ "$_n" -gt 0 ] && echo oui || echo non)" "$_rel"
    )"
    rm -f "$T3031_T5_TRACE_FILE"
    assert_eq "T5 bonne foi (cause B): sous un \`find\` qui refuse le relatif, le vol diffère quand même" \
        "rc=0 token=stale_deferred launches=1 first=alive listening=yes" "$T3031_T5"
    assert_eq "T5 anti-vacuité: la surcharge est atteinte, et aucun instant relatif n'y passe" \
        "vu=oui relatif=0" "$T3031_T5_SEEN"
fi

# --- mika#3031 : deux scans refusent le retour du prédicat et de l'offset -----

echo ""
echo "Test mika#3031: deux scans structurels — un seul signal, aucune coupure relative"
echo "------------------------------------------------------------"

# FIRE-DISPOSITION, option (a) pour les deux scans ci-dessous : la table
# d'exceptions est DÉCLARÉE et VIDE, et son vide est asserté à l'exécution.
# Déclarée pour que le prochain qui veut y mettre une entrée voie d'abord qu'elle
# existe exprès ; assertée vide pour qu'une entrée ajoutée en silence tire. Les
# détecteurs partent ARMÉS — doctrine mika#2201. C'est cette assertion-ci qui
# empêche l'allowlist de devenir celle que mika#2309 condamne : y ajouter une
# entrée sans nommer sa donnée et son ticket rougit la suite.
T3031_SIBLING_PREDICATE_ALLOWLIST=()
assert_eq "S1: table d'exceptions du scan « un seul prédicat frère en vol » — zero entries" \
    "0" "${#T3031_SIBLING_PREDICATE_ALLOWLIST[@]}"
T3031_RELATIVE_NEWERMT_ALLOWLIST=()
assert_eq "S2: table d'exceptions du scan \`-newermt\` relatif — zero entries" \
    "0" "${#T3031_RELATIVE_NEWERMT_ALLOWLIST[@]}"

# S1 (AC4) — UN SEUL PRÉDICAT « frère en vol », donc un seul signal pour les deux
# démons. Le relais et le `mitmdump` passent déjà par le même verdicteur ; ce que
# ce scan refuse, c'est le geste qui les séparerait — un second prédicat écrit
# pour l'un des deux, qui dériverait du premier le jour où l'un est touché (D1).
#
# COMPTÉ, JAMAIS CHERCHÉ : un `grep -c` qui rend `0` est aussi ce que rendrait une
# extraction vide. Les deux nombres sont donc non nuls et assertés ensemble — une
# définition, un appel.
T3031_S1_DEFS=$(grep -cE '^_pilot_sibling_pilot_in_flight\(\)' "$DISPATCH_LIB" || true)
T3031_S1_MENTIONS=$(grep -vE '^[[:space:]]*#' "$DISPATCH_LIB" \
    | grep -cE '_pilot_sibling_pilot_in_flight' || true)
assert_eq "S1 (AC4): un seul prédicat « frère en vol », appelé une seule fois" \
    "defs=1 appels=1" \
    "defs=$T3031_S1_DEFS appels=$((T3031_S1_MENTIONS - T3031_S1_DEFS))"

# S2 — AUCUNE COUPURE `-newermt` EN FORME RELATIVE NI `@epoch`. La forme ISO 8601
# absolue est la seule que GNU documente, donc la seule sur laquelle on puisse
# écrire un invariant qui vaille sur un `find` qu'on n'a pas mesuré. Un lecteur
# futur qui « simplifierait » vers `-newermt "-1800 seconds"` économiserait un
# `date` et rendrait le signal dépendant de l'implémentation présente sur le PATH
# du démon — sans aucune erreur, puisque les deux formes marchent ici.
#
# LE TOTAL EST ASSERTÉ EN REGARD DU ZÉRO, et c'est tout le sujet : un `relatif=0`
# serait aussi ce que rendrait la DISPARITION de la ligne. Le couple dit donc
# « il y a bien une coupure, et elle n'est pas relative » plutôt que « je n'ai
# rien trouvé ».
T3031_S2_TOTAL=$(grep -vE '^[[:space:]]*#' "$DISPATCH_LIB" | grep -cE -- '-newermt' || true)
T3031_S2_RELATIVE=$(grep -vE '^[[:space:]]*#' "$DISPATCH_LIB" \
    | grep -cE -- '-newermt[[:space:]]+"?[-+@]' || true)
assert_eq "S2: une seule coupure \`-newermt\`, et elle n'est ni relative ni \`@epoch\`" \
    "total=1 relatif=0" \
    "total=$T3031_S2_TOTAL relatif=$T3031_S2_RELATIVE"

# ANTI-VACUITÉ DU MOTIF DE S2 : il APPARIE-T-IL les trois formes qu'il refuse ?
# Sans cette ligne, `relatif=0` serait aussi la réponse d'une expression cassée,
# et le scan passerait vert sur le jour même où quelqu'un réécrit la coupure en
# relatif. Tiré sur des lignes synthétiques, jamais sur la source.
T3031_S2_MOTIF="$(
    _m() { printf '%s\n' "$1" | grep -cE -- '-newermt[[:space:]]+"?[-+@]' || true; }
    printf 'moins=%s plus=%s epoch=%s nu=%s iso=%s var=%s' \
        "$(_m '    -newermt "-1800 seconds" \')" \
        "$(_m '    -newermt "+1800 seconds" \')" \
        "$(_m '    -newermt "@1762244000" \')" \
        "$(_m '    -newermt -1800 \')" \
        "$(_m '    -newermt "2026-03-18T12:00:00Z" \')" \
        "$(_m '    -newermt "$_cut" 2>/dev/null)" || true')"
)"
assert_eq "S2 anti-vacuité: le motif apparie bien le relatif et l'\`@epoch\`, et laisse passer l'ISO" \
    "moins=1 plus=1 epoch=1 nu=1 iso=0 var=0" "$T3031_S2_MOTIF"

# --- mika#2780 : la fraîcheur couvre le SECOND porteur, le relais d'egress ----

echo ""
echo "Test mika#2780: fraîcheur du relais d'egress — le code installé bat la vivacité"
echo "------------------------------------------------------------"

# `_relay_freshness_probe <état> [lib]` — jumeau de `_daemon_freshness_probe`,
# pour l'autre porteur : il monte un VRAI porteur de SOCKET UNIX dans un
# `mktemp -d`, met l'état en place, rappelle `_ensure_pilot_egress_proxy`, et
# rend ce que la garde en a fait, dans la même ligne de mesure :
#
#   rc=<n> token=<fresh|stale|stale_deferred|undecidable|none> launches=<n>
#   first=<alive|dead> listening=<yes|no>
#
# `token=none` est l'état NOMINAL silencieux : `fresh` n'écrit rien (D5).
#
# POURQUOI UN JUMEAU ET NON UN HARNAIS BIMODAL. Rendre `_daemon_freshness_probe`
# bimodal demanderait de paramétrer son faux démon, ses variables de lanceur, la
# fonction appelée et sa sonde finale — un refactor dont le chemin `mitmdump`
# est hors périmètre de ce ticket, et dont la casse se lirait comme une
# régression du vol 2.
#
# Le second paramètre est le CROCHET DE CONTRE-VACUITÉ (R4 ci-dessous), de même
# rôle que celui de V5.
_relay_freshness_probe() {
    local state="$1" lib="${2:-$DISPATCH_LIB}"
    local tmp sock bin err rc token launches first listening p i

    tmp=$(mktemp -d)
    mkdir -p "$tmp/bin" "$tmp/pilotlogs" "$tmp/relaylog"
    : > "$tmp/launches"

    # Le socket vit dans le `mktemp -d`, JAMAIS `/tmp/mika-pilot-egress.sock` :
    # c'est le socket de production de l'hôte de l'opérateur, et l'arrêteur tue
    # par identité de socket. Même règle que le port éphémère côté mitmdump (R4
    # du vol 2).
    sock="$tmp/egress.sock"
    bin="$tmp/bin/mika-pilot-egress-proxy"

    # Un faux relais qui ÉCOUTE VRAIMENT sur AF_UNIX : la garde juge un porteur
    # de socket, pas un nom de processus. Il inscrit son propre pid — `exec` le
    # conserve — pour que la sonde compte les lancements et sache si le premier
    # porteur a bien été tué. Le vrai lanceur passe `--host-unix --socket
    # <chemin>`, et `env -i` ne lui laisse que la liste blanche (dont `PATH`).
    #
    # Il délie le chemin avant `bind()`, comme le vrai relais : un socket unix
    # survit à la mort de son porteur, et un `bind()` nu y rendrait EADDRINUSE
    # (mesure S4). Sans cette ligne, R2 échouerait sur le décor et non sur la
    # règle.
    cat > "$bin" <<'FAKE_RELAY'
#!/bin/bash
_sock=""; _prev=""
for _a in "$@"; do [ "$_prev" = "--socket" ] && _sock="$_a"; _prev="$_a"; done
echo "$$" >> "$(dirname "$0")/../launches"
exec python3 -c '
import os, socket, sys, time
p = sys.argv[1]
try:
    os.unlink(p)
except FileNotFoundError:
    pass
s = socket.socket(socket.AF_UNIX)
s.bind(p)
s.listen(5)
time.sleep(120)
' "$_sock"
FAKE_RELAY
    chmod +x "$bin"

    # Le code est posé AVANT le lancement : c'est l'état nominal, et le contrôle
    # négatif R1 en dépend. La seconde pleine met la comparaison de mtime hors de
    # portée d'un `[ -nt ]` qui ne comparerait que les secondes.
    sleep 1.1

    err="$tmp/err"
    (
        # shellcheck disable=SC1090
        source "$lib"
        _PILOT_EGRESS_PROXY_BIN="$bin"
        _PILOT_EGRESS_SOCK="$sock"
        MIKA_PILOT_EGRESS_LOG_DIR="$tmp/relaylog"
        PILOT_LOG_DIR="$tmp/pilotlogs"

        _ensure_pilot_egress_proxy >/dev/null 2>&1 || true   # amorçage

        # `make install` réécrit le binaire sous le démon déjà lancé — c'est
        # littéralement l'occurrence du 2026-10-18 (mika#2778).
        case "$state" in
            stale|deferred|deferred_old) sleep 1.1; touch "$bin" ;;
        esac
        # Même fixture que la sonde jumelle, et c'est le point : l'état d'un vol
        # n'a pas deux définitions dans cette suite (mika#3031).
        _pilot_flight_fixture "$state" "$tmp/pilotlogs"

        _ensure_pilot_egress_proxy >/dev/null 2>"$err"
    ) && rc=0 || rc=$?

    token=$(grep -oE -m1 'pilot_daemon_freshness\.[a-z_]+' "$err" 2>/dev/null || true)
    token="${token#pilot_daemon_freshness.}"
    [ -n "$token" ] || token=none
    launches=$(wc -l < "$tmp/launches" | tr -d ' ')

    p=$(head -1 "$tmp/launches" 2>/dev/null || true)
    first=dead
    i=0
    while [ $i -lt 10 ]; do
        if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then first=alive; else first=dead; break; fi
        sleep 0.05
        i=$((i + 1))
    done

    listening=no
    if python3 -c '
import socket, sys
s = socket.socket(socket.AF_UNIX)
s.settimeout(1)
try:
    s.connect(sys.argv[1]); s.close()
except OSError:
    sys.exit(1)
' "$sock" 2>/dev/null; then listening=yes; fi

    while read -r p; do kill "$p" 2>/dev/null || true; done < "$tmp/launches"
    rm -rf "$tmp"
    printf 'rc=%s token=%s launches=%s first=%s listening=%s' \
        "$rc" "$token" "$launches" "$first" "$listening"
}

# SKIP BRUYANT (mika#2149, troisième colonne), pour la même raison que le bloc
# jumeau : sans `fuser`, la découverte du porteur rend `undecidable` partout et
# les trois sondes mesureraient le même rien.
if ! command -v fuser >/dev/null 2>&1; then
    SKIPPED=$((SKIPPED + 1))
    echo "  ⊘ SKIP mika#2780 — 'fuser' introuvable : la garde de fraîcheur identifie"
    echo "    le porteur du socket par identité de socket et ne peut rien mesurer sans lui."
    echo "    Remède : installer psmisc (Debian/Ubuntu) ou sys-process/psmisc (Gentoo)."
else
    # R1 — CONTRÔLE NÉGATIF, et assertion auto-nettoyante du détecteur
    # (Fire-Disposition). Sans elle, un prédicat qui déraperait vers « toujours
    # périmé » serait un redémarreur permanent déguisé en garde : il couperait
    # les tunnels CONNECT de chaque dispatch, et sur CE porteur-ci une relance
    # ratée refuse le dispatch (posture fail-closed de mika#2049).
    assert_eq "R1 contrôle négatif: code posé avant le relais ⇒ fresh, silencieux, aucun TERM" \
        "rc=0 token=none launches=1 first=alive listening=yes" \
        "$(_relay_freshness_probe fresh)"

    # R2 — CONTRÔLE POSITIF, le cas du ticket. Binaire réinstallé sous le relais
    # déjà lancé : jeton `stale`, le porteur d'origine est mort, un nouveau
    # relais écoute. C'est l'occurrence du 2026-10-18 réparée automatiquement, là
    # où il avait fallu un `TERM` manuel par pid.
    assert_eq "R2 contrôle positif: binaire réinstallé ⇒ stale, porteur mort, relais relancé" \
        "rc=0 token=stale launches=2 first=dead listening=yes" \
        "$(_relay_freshness_probe stale)"

    # R3 — DÉFÉRENCE (D4). Même état que R2, plus l'état MESURÉ d'un vol dans
    # PILOT_LOG_DIR — un `.log` qui s'écrit, aucun `.stderr`. Tuer le relais sous
    # un pilote qui stream couperait ses tunnels CONNECT en vol — la classe de
    # panne que mika#2029 existe pour éteindre. Aucun TERM, rc 0, et le prochain
    # dispatch sans frère en vol relancera (auto-guérissant).
    assert_eq "R3 déférence: pilote frère en vol ⇒ stale_deferred, aucun TERM" \
        "rc=0 token=stale_deferred launches=1 first=alive listening=yes" \
        "$(_relay_freshness_probe deferred)"

    # R3b — LE VOL QUI DURE, sur CE porteur-ci. C'est celui des deux dont la
    # relance coupe les tunnels CONNECT du pilote, donc l'état des 7 relances
    # mesurées par le ticket vaut d'être tenu ici aussi — et non délégué au
    # verdicteur partagé comme l'est `undecidable` (voir R4). Les trois autres
    # états de la sonde jumelle, eux, sont bien des propriétés du verdicteur.
    assert_eq "R3b déférence: un vol de plus de 300 s diffère quand même" \
        "rc=0 token=stale_deferred launches=1 first=alive listening=yes" \
        "$(_relay_freshness_probe deferred_old)"

    # R4 — CONTRE-VACUITÉ, constatée et consignée dans la PR. Le crochet `lib`
    # ci-dessus, pointé sur une copie de `main`
    # (`git show origin/main:skills/bundled/_shared/dispatch-lib.sh`), rend sur
    # l'état EXACT de R2 :
    #
    #     rc=0 token=none launches=1 first=alive listening=yes
    #
    # Aucun jeton, aucune relance, le porteur périmé sert encore : le chemin
    # « already alive » y retourne 0 sans jamais regarder quelle version écoute.
    # C'est la panne de ce ticket reproduite à la demande, et la preuve que les
    # trois lignes ci-dessus mesurent le correctif plutôt que le décor. Non
    # assertée en permanence, pour la même raison que V5 : l'exécuter exigerait
    # de lire une autre révision depuis la suite, donc un test vert hors réseau
    # et rouge en archive détachée.
    #
    # Le quatrième état du verdicteur, `undecidable`, n'a pas de sonde ici : il
    # est une propriété du VERDICTEUR PARTAGÉ, déjà tenue par V4, et sa
    # conséquence côté relais est identique (conservation, `return 0`).
    :
fi

echo ""
echo "Test: mika#2194 — non-régression de forme du canal sur le corpus doré"
echo "----------------------------------------------------------------------"

# UN corpus, DEUX lecteurs — mais depuis la bascule du vol 5, UN SEUL des deux
# mesure encore quelque chose, et ce bloc n'est plus celui-là.
#
# CE QUE CE BLOC ÉTAIT. Jusqu'au vol 4, `_parse_disposition` et `_parse_verdict`
# décidaient elles-mêmes, en bash, indépendamment du Rust. Leur accord avec
# crates/mika-agent/tests/arch_paraphrase_parity.rs sur le MÊME corpus et le MÊME
# fichier d'attendus était donc une PREUVE DE PARITÉ : deux implémentations
# écrites séparément tombaient d'accord, ou l'une des deux rougissait.
#
# CE QU'IL EST DEVENU. Le vol 5 a basculé les deux lecteurs : ils écrivent la
# réponse dans un fichier et appellent `mika arch-disposition`, qui appelle le
# MÊME `arch_disposition::decide` que le lecteur Rust. **Un lecteur comparé à
# lui-même est toujours d'accord avec lui-même.** Ce bloc ne prouve donc plus la
# parité, et le prétendre serait pire que de le supprimer.
#
# LA PREUVE, ELLE, EXISTE — et elle est ailleurs : c'est le commit `593a745c5`
# (vol 4, PR #3014), où ce même bloc comparait le bash autonome au Rust sur ce
# même corpus, et était vert. Immuable sur la branche. Une parité n'a pas besoin
# d'être rejouée éternellement pour avoir eu lieu ; elle a besoin d'avoir été
# mesurée une fois, sur un arbre qu'on peut nommer.
#
# POURQUOI LE GARDER ALORS. Parce qu'il mesure maintenant autre chose, qui n'a
# aucun autre lecteur : la FORME DU CANAL. Que les deux enveloppes écrivent bien
# le corps dans un fichier, appellent bien la sous-commande, rendent bien la
# ligne 1 sur stdout, écrivent bien le fichier fuzzy sur un tier 2 et sur lui
# seul, et n'avortent sur aucune des classes du corpus. Un canal cassé rougit
# ici, sur les 28 classes du corpus plutôt que sur les trois cas d'un test
# d'unité. C'est une non-régression, pas une preuve — et l'en-tête le dit
# désormais au lieu de laisser croire le contraire.
#
# CE BLOC N'ASSERTE PAS LA COLONNE « tier ». La ligne 2 du canal l'expose
# désormais, mais le shell ne la rend pas à ses appelants : les enveloppes la
# consomment pour écrire le fichier fuzzy et la jettent (les trois appelants de
# production ne lisent qu'un jeton — c'est leur contrat, et le vol 5 ne le touche
# pas). Le lecteur Rust reste donc le seul lecteur de cette colonne.
#
# ET IL NE COMPARE LE FRAGMENT QUE SUR LES LIGNES DE TIER 2. Les quatre tiers de
# tête décident sur un littéral et ne citent rien ; la prose écrite sur stderr
# n'est pas un fragment. La moitié « aucun fragment hors du tier 2 » est tenue
# côté Rust, où elle est une propriété du type (`Decision::fragment` est `None`).
#
# Rien à ajouter à scripts/suite-wiring.tsv : ce fichier est atteint par
# `make test-dispatch-lib`, que ci.yml:85 nomme.

M3_CORPUS="$SCRIPT_DIR/../../../crates/mika-agent/tests/fixtures/arch_paraphrase_texts"
M3_TSV="$M3_CORPUS/expectations.tsv"

# Anti-vacuité 1/3 — un lecteur qui ne lit aucun attendu est vert sur zéro cas.
assert_eq "mika#2194 (anti-vacuité 1/3): le corpus d'attendus des cinq tiers existe" "yes" \
    "$(if [ -f "$M3_TSV" ]; then printf 'yes'; else printf 'no'; fi)"

M3_DECLARED=0
if [ -f "$M3_TSV" ]; then
    M3_DECLARED=$(grep -cv '^[[:space:]]*\(#\|$\)' "$M3_TSV" || true)
fi
# Anti-vacuité 2/3 — un corpus sans ligne ne prouve rien non plus.
assert_eq "mika#2194 (anti-vacuité 2/3): le corpus des cinq tiers n'est pas vide" "yes" \
    "$(if [ "$M3_DECLARED" -gt 0 ]; then printf 'yes'; else printf 'no'; fi)"

# Sentinelle de sourcing — le sourcing dominant de cette suite est
# `source "$DISPATCH_LIB" 2>/dev/null || true` (ligne 720) : il AVALE son échec.
# Sans cette assertion, une dispatch-lib devenue insourçable rendrait ce bloc
# muet et vert, parce que chaque appel de fonction inexistante échouerait de la
# même façon que le corpus l'attend pour les classes inertes.
assert_eq "mika#2194 (sentinelle): les deux lecteurs de production sont définis après le sourcing" "yes" \
    "$(if declare -f _parse_disposition >/dev/null 2>&1 \
          && declare -f _parse_verdict >/dev/null 2>&1; then printf 'yes'; else printf 'no'; fi)"

# Sentinelle DE BASCULE — la même, retournée (mika#2194, vol 5).
#
# Elle a été écrite au vol 4 pour épingler l'état d'avant (`== 0` : les deux
# lecteurs décident encore eux-mêmes) et pour ROUGIR le jour de la bascule,
# forçant l'en-tête ci-dessus à changer de camp dans le même commit. Elle a fait
# exactement cela. Elle n'est pas supprimée pour autant — une sentinelle
# supprimée perd son information, une sentinelle inversée la retourne : elle
# garde désormais que la bascule A EU LIEU, dans LES DEUX fonctions.
#
# `== 2`, soit une occurrence littérale par corps. `declare -f` efface les
# commentaires, donc seule l'invocation réelle compte : un corps qui se
# remettrait à décider en bash tout en gardant la doctrine en commentaire tombe
# à 1 et rougit. Pas d'allowlist, parce que pas de population : elle lit deux
# fonctions nommées. Le gabarit du `mktemp` des deux corps dit `mika-arch-dispo`
# abrégé pour ne pas porter une seconde fois le motif — voir le bloc de doctrine
# au-dessus des deux enveloppes dans dispatch-lib.sh.
M3_SWITCHED=$({ declare -f _parse_disposition; declare -f _parse_verdict; } 2>/dev/null \
    | grep -c 'arch-disposition' || true)
assert_eq "mika#2194 (sentinelle de bascule): les deux lecteurs délèguent au moteur" \
    "2" "$M3_SWITCHED"

# La porte du binaire (mika#2194, vol 5 § 4). Depuis la bascule ce bloc a une
# DÉPENDANCE DE BUILD : sans `mika`, chaque enveloppe prend son chemin de refus
# et rend un jeton vide — ce que le corpus attend pour ses seules classes
# inertes, donc le bloc rougirait partout ailleurs sans rien dire d'utile. Le
# SKIP est bruyant, et c'est le cas développeur : en CI `cargo test` précède
# `make test-dispatch-lib`.
if [ "$M3_DECLARED" -gt 0 ] \
    && mika_bin_or_skip "mika#2194 non-régression du canal (corpus doré)" \
    && declare -f _parse_disposition >/dev/null 2>&1 \
    && declare -f _parse_verdict >/dev/null 2>&1; then

    M3_CASES=0
    M3_BAD=0
    M3_ERR=$(mktemp)

    while IFS=$'\t' read -r m3_file m3_pass m3_token m3_frag m3_tier m3_class; do
        case "$m3_file" in ''|'#'*) continue ;; esac
        [ -n "${m3_pass:-}" ] || continue

        # Anti-vacuité 3/3 — un attendu qui désigne un corps absent est un
        # ÉCHEC, pas un saut : une ligne qui ne désigne rien ment avec
        # l'autorité d'un inventaire.
        m3_body_file="$M3_CORPUS/$m3_file"
        if [ ! -f "$m3_body_file" ]; then
            echo "    ✗ $m3_file — corps introuvable (anti-vacuité 3/3)"
            M3_BAD=$((M3_BAD + 1)); continue
        fi
        m3_body=$(cat "$m3_body_file")
        M3_CASES=$((M3_CASES + 1))

        # Pas de `|| true` sur l'appel, et c'est délibéré — la raison a changé
        # au vol 5, le geste non.
        #
        # Avant la bascule, l'absence tenait à une asymétrie des corps : le tier
        # 1a de `_parse_verdict` ne portait pas le `|| true` de son jumeau, donc
        # l'appel pouvait rendre un statut non nul. Les deux corps sont désormais
        # des enveloppes identiques à la passe près, et elles rendent 0 sur TOUS
        # leurs chemins — tiers 0 à 2, UNPARSED et refus compris — parce que les
        # trois appelants de production capturent en `$(...)` nu sous errexit et
        # que l'UNPARSED *est* leur chemin de reprise (mika#1823, mika#2641).
        #
        # Le `|| true` reste absent parce qu'il avalerait le jour où cela
        # cesserait d'être vrai. Un statut non nul remonté ici est le signe que
        # le contrat de retour des enveloppes a bougé — exactement la panne que
        # ce bloc doit nommer plutôt que masquer.
        : >"$M3_ERR"
        case "$m3_pass" in
            first)
                m3_got=$(printf '%s' "$m3_body" | _parse_disposition 2>"$M3_ERR")
                ;;
            second)
                m3_got=$(printf '%s' "$m3_body" | _parse_verdict 2>"$M3_ERR")
                ;;
            *)
                echo "    ✗ $m3_file — passe hors format de fil : '$m3_pass'"
                M3_BAD=$((M3_BAD + 1)); continue
                ;;
        esac

        # Le fragment est la seconde moitié du contrat DU TIER 2 : le bash écrit
        # sur stderr le texte MATCHÉ (grep -o rend l'entrée, casse comprise), pas
        # le motif. Un lecteur qui rendrait le motif serait d'accord sur le jeton
        # et faux dès qu'un corps capitalise son match.
        m3_got_frag=$(sed -n "s/^.*(matched: '\(.*\)')\$/\1/p" "$M3_ERR" | head -1)

        # Une colonne vide porte « - », jamais rien (voir l'en-tête du TSV).
        m3_exp_token="$m3_token"
        m3_exp_frag="$m3_frag"
        if [ "$m3_exp_token" = "-" ]; then m3_exp_token=""; fi
        if [ "$m3_exp_frag" = "-" ]; then m3_exp_frag=""; fi

        if [ "$m3_got" != "$m3_exp_token" ]; then
            echo "    ✗ $m3_file ($m3_pass) — jeton : attendu '${m3_exp_token:--}', obtenu '${m3_got:--}'"
            M3_BAD=$((M3_BAD + 1))
        elif [ "$m3_tier" = "2" ] && [ "$m3_got_frag" != "$m3_exp_frag" ]; then
            echo "    ✗ $m3_file ($m3_pass) — fragment : attendu '${m3_exp_frag:--}', obtenu '${m3_got_frag:--}'"
            M3_BAD=$((M3_BAD + 1))
        fi
    done < "$M3_TSV"

    rm -f "$M3_ERR"

    assert_eq "mika#2194: parité des cinq tiers sur le corpus doré (aucun écart)" \
        "0" "$M3_BAD"

    # Le compte de cas EST une assertion, pas un affichage : un `echo` ne
    # rougit pas, et c'est précisément le mode de panne que l'anti-vacuité vise.
    assert_eq "mika#2194: le lecteur bash nomme son compte de cas (non nul)" "yes" \
        "$(if [ "$M3_CASES" -gt 0 ]; then printf 'yes'; else printf 'no'; fi)"
    assert_eq "mika#2194: le lecteur bash exerce toutes les lignes déclarées du corpus" \
        "$M3_DECLARED" "$M3_CASES"
    echo "    → mika#2194 cinq tiers : $M3_CASES cas exercés (lecteur bash)"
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
