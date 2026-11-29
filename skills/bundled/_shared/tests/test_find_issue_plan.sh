#!/bin/bash
# Test suite for dispatch-lib.sh's _find_issue_plan helper (mika#1421, mika#1617).
#
# Verifies three-tier plan-file discovery:
#   (1) Tier 1: Filename embeds issue number: `2026-06-05-001-fix-1407-...-plan.md`
#   (2) Tier 2: Filename omits issue number, content header references
#       `**Ticket:** mika issue#N` / `**Issue:** mika#N` / YAML `ticket:`/`issue:`
#   (3) Tier 3: Broad issue-number reference in first 50 lines — bare `#N`,
#       `Closes #N`, YAML `number: N`, etc. (mika#1617)
#
# Founding incident: mika#1421 bound the architect-convergence class at n=2
# on 2026-06-06. The brittle filename-only pattern in three callsites caused
# `_iterate_groom_loop` to return non-zero with the plan committed but the
# architect never called.
#
# Run: bash skills/bundled/_shared/tests/test_find_issue_plan.sh
# Expected: all assertions pass, exit 0.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DISPATCH_LIB="$SCRIPT_DIR/../dispatch-lib.sh"

# shellcheck source=skills/bundled/_shared/dispatch-lib.sh
source "$DISPATCH_LIB"

PASS=0
FAIL=0

assert_eq() {
    local label="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        PASS=$((PASS + 1))
        echo "  ✓ $label"
    else
        FAIL=$((FAIL + 1))
        echo "  ✗ $label"
        echo "    expected: '$expected'"
        echo "    actual:   '$actual'"
    fi
}

assert_empty() {
    local label="$1" actual="$2"
    if [ -z "$actual" ]; then
        PASS=$((PASS + 1))
        echo "  ✓ $label"
    else
        FAIL=$((FAIL + 1))
        echo "  ✗ $label (expected empty; got '$actual')"
    fi
}

# Set up a temp worktree directory for fixtures
TMPROOT=$(mktemp -d)
trap 'rm -rf "$TMPROOT"' EXIT
mkdir -p "$TMPROOT/docs/plans"

# Helper: write a plan file >500 bytes
write_plan() {
    local path="$1" ticket_line="${2:-}"
    {
        if [ -n "$ticket_line" ]; then
            echo "# Plan: example"
            echo ""
            echo "$ticket_line"
            echo ""
        fi
        # Pad to >500 bytes
        for i in $(seq 1 30); do echo "Lorem ipsum dolor sit amet padding line $i."; done
    } > "$path"
}

WORKTREE_DIR="$TMPROOT"

# ============================================================================
# Primary: filename embeds issue number
# ============================================================================

echo "Primary (filename-embedded issue number):"

write_plan "$TMPROOT/docs/plans/2026-06-05-001-fix-1407-pilot-push-diagnosis-plan.md" \
    "**Ticket:** mika#1407"
ISSUE_NUM=1407
RESULT=$(_find_issue_plan)
assert_eq "filename embeds 1407 → matches" \
    "$TMPROOT/docs/plans/2026-06-05-001-fix-1407-pilot-push-diagnosis-plan.md" \
    "$RESULT"

# ============================================================================
# Fallback: filename omits issue number, content has the Ticket reference
# ============================================================================

echo
echo "Fallback (content-grep for **Ticket:** mika issue#N — current pilot shape):"

# This is the EXACT filename mika#771 wrote on 2026-06-06 17:22Z
write_plan "$TMPROOT/docs/plans/2026-06-06-003-feat-post-condition-guard-send-message-plan.md" \
    "**Ticket:** mika issue#771"
ISSUE_NUM=771
RESULT=$(_find_issue_plan)
assert_eq "mika#771 founding incident — filename without issue number, content matches" \
    "$TMPROOT/docs/plans/2026-06-06-003-feat-post-condition-guard-send-message-plan.md" \
    "$RESULT"

echo
echo "Fallback (older **Ticket:** mika#N shape):"
write_plan "$TMPROOT/docs/plans/2026-06-04-001-fix-something-cleanup-plan.md" \
    "**Ticket:** mika#999"
ISSUE_NUM=999
RESULT=$(_find_issue_plan)
assert_eq "older Ticket shape (mika#999 — no 'issue' word) matches" \
    "$TMPROOT/docs/plans/2026-06-04-001-fix-something-cleanup-plan.md" \
    "$RESULT"

echo
echo "Fallback (YAML frontmatter 'ticket:' shape):"
write_plan "$TMPROOT/docs/plans/2026-06-04-002-feat-something-else-plan.md" \
    "ticket: mika#888"
ISSUE_NUM=888
RESULT=$(_find_issue_plan)
assert_eq "YAML frontmatter ticket: mika#N matches" \
    "$TMPROOT/docs/plans/2026-06-04-002-feat-something-else-plan.md" \
    "$RESULT"

# ============================================================================
# Negative: prose mentioning #N is NOT enough (anchor discipline)
# ============================================================================

echo
echo "Negative (prose-only mention of #N past line 50 must NOT match):"
# Prose mention of #N is not enough for ANY tier when outside all header zones.
# Tier 2 checks first 20 lines, tier 3 checks first 50 lines.
{
    echo "# Plan: unrelated cleanup"
    echo ""
    for i in $(seq 1 52); do echo "Body padding line $i — approach discussion."; done
    echo "Sister to mika#1234 but ticket is something else"
    for i in $(seq 1 5); do echo "More body line $i."; done
} > "$TMPROOT/docs/plans/2026-06-04-003-unrelated-cleanup-plan.md"
ISSUE_NUM=1234
RESULT=$(_find_issue_plan || true)
assert_empty "prose '#1234' past line 50 → no match (outside all tier zones)" "$RESULT"

echo
echo "Negative (quoted **Ticket:** line in BODY prose past line 50 must NOT match):"
# Regression test for self-test failure: mika#1421's plan QUOTED mika#771's
# `**Ticket:** mika issue#771` header on line 49 (a body quote) to illustrate
# the founding incident. The v1 helper false-positive'd on ISSUE_NUM=771 and
# returned the #1421 plan instead of the actual #771 plan. The header-zone
# scope (first 20 lines for tier 2, first 50 lines for tier 3) closes this
# class. The quoted reference must be past line 50 to avoid tier-3 match.
{
    echo "---"
    echo "ticket: mika#5050"  # CANONICAL ticket in YAML frontmatter
    echo "type: fix"
    echo "---"
    echo ""
    echo "# Plan: Some other thing"
    echo ""
    echo "Some preamble text in the header zone."
    echo ""
    # Pad to push the quoted Ticket reference past line 50 (tier 3 zone)
    for i in $(seq 1 45); do echo "Body padding line $i — discussion of approach."; done
    # NOW the quoted reference appears in BODY (past line 50)
    echo "Line 55 quotes another plan's header to illustrate a point:"
    echo ""
    echo "**Ticket:** mika issue#6060"  # This is a QUOTE, not the real ticket
    echo ""
    for i in $(seq 1 10); do echo "More body discussion line $i."; done
} > "$TMPROOT/docs/plans/2026-06-04-004-fix-something-with-quoted-example-plan.md"

ISSUE_NUM=6060
RESULT=$(_find_issue_plan || true)
assert_empty "quoted **Ticket:** mika issue#6060 in body (line ~55) → no false-positive match" "$RESULT"

# And verify the canonical issue (5050) still matches via its frontmatter header
ISSUE_NUM=5050
RESULT=$(_find_issue_plan)
assert_eq "canonical YAML 'ticket: mika#5050' in frontmatter (line 2) → matches" \
    "$TMPROOT/docs/plans/2026-06-04-004-fix-something-with-quoted-example-plan.md" \
    "$RESULT"

# ============================================================================
# Most-recent-wins when both shapes exist for the same issue
# ============================================================================

echo
echo "Sort order (sort -r over found candidates):"
# Add a second plan with later date for the same issue (#1407) — content shape
write_plan "$TMPROOT/docs/plans/2026-06-07-001-revised-fix-plan.md" \
    "**Ticket:** mika issue#1407"
ISSUE_NUM=1407
RESULT=$(_find_issue_plan)
# Primary pattern matches the 2026-06-05 file (has "-1407-" in name) BEFORE
# the fallback runs. Primary wins; the 2026-06-05 file is returned even
# though 2026-06-07 sorts higher in the fallback path.
assert_eq "primary pattern wins over fallback (returns 2026-06-05 not 2026-06-07)" \
    "$TMPROOT/docs/plans/2026-06-05-001-fix-1407-pilot-push-diagnosis-plan.md" \
    "$RESULT"

# Remove the primary-matching file; rerun. Now only fallback applies.
rm "$TMPROOT/docs/plans/2026-06-05-001-fix-1407-pilot-push-diagnosis-plan.md"
RESULT=$(_find_issue_plan)
assert_eq "fallback-only: most-recent match wins (2026-06-07 returned)" \
    "$TMPROOT/docs/plans/2026-06-07-001-revised-fix-plan.md" \
    "$RESULT"

# ============================================================================
# Guard: unset / missing inputs
# ============================================================================

echo
echo "Input guards:"
ISSUE_NUM=""
RESULT=$(_find_issue_plan 2>/dev/null || true)
assert_empty "ISSUE_NUM unset → returns empty" "$RESULT"
ISSUE_NUM=1407

WORKTREE_DIR_SAVED="$WORKTREE_DIR"
WORKTREE_DIR=""
RESULT=$(_find_issue_plan 2>/dev/null || true)
assert_empty "WORKTREE_DIR unset → returns empty" "$RESULT"
WORKTREE_DIR="$WORKTREE_DIR_SAVED"

# Non-existent docs/plans directory
WORKTREE_DIR="$TMPROOT/nonexistent"
ISSUE_NUM=2222
RESULT=$(_find_issue_plan 2>/dev/null || true)
assert_empty "docs/plans absent → returns empty (no crash)" "$RESULT"
WORKTREE_DIR="$WORKTREE_DIR_SAVED"

# Plan under 500 bytes is excluded
echo "small content for #5555" > "$TMPROOT/docs/plans/2026-06-04-small-plan.md"
echo "**Ticket:** mika issue#5555" >> "$TMPROOT/docs/plans/2026-06-04-small-plan.md"
ISSUE_NUM=5555
RESULT=$(_find_issue_plan 2>/dev/null || true)
assert_empty "<500-byte plan filtered by size guard" "$RESULT"

# ============================================================================
# Tier 3: broad issue-number reference in header zone (mika#1617)
# ============================================================================

echo
echo "Tier 3 (broad issue-number reference in header zone, first 50 lines):"

# Positive: bare #N in H1 (line 1–5)
{
    echo "# Fix for (#1617)"
    echo ""
    echo "Some summary text without a Ticket: or Issue: prefix."
    echo ""
    for i in $(seq 1 30); do echo "Body padding line $i for size."; done
} > "$TMPROOT/docs/plans/2026-06-28-001-fix-console-agent-image-tag-plan.md"
ISSUE_NUM=1617
RESULT=$(_find_issue_plan)
assert_eq "tier 3: bare #N in H1 → matches" \
    "$TMPROOT/docs/plans/2026-06-28-001-fix-console-agent-image-tag-plan.md" \
    "$RESULT"

echo
echo "Tier 3 positive: YAML number: N without #:"
{
    echo "---"
    echo "number: 3030"
    echo "type: fix"
    echo "---"
    echo ""
    echo "# Some plan title"
    echo ""
    for i in $(seq 1 30); do echo "Body padding line $i for size."; done
} > "$TMPROOT/docs/plans/2026-06-28-002-yaml-number-shape-plan.md"
ISSUE_NUM=3030
RESULT=$(_find_issue_plan)
assert_eq "tier 3: YAML 'number: N' without # → matches" \
    "$TMPROOT/docs/plans/2026-06-28-002-yaml-number-shape-plan.md" \
    "$RESULT"

echo
echo "Tier 3 positive: Closes #N in summary (~line 10):"
{
    echo "# Plan: fix something"
    echo ""
    echo "## Problem"
    echo ""
    echo "Something is broken."
    echo ""
    echo "## Solution"
    echo ""
    echo "Closes #4040 by fixing the root cause."
    echo ""
    for i in $(seq 1 30); do echo "Body padding line $i for size."; done
} > "$TMPROOT/docs/plans/2026-06-28-003-closes-ref-plan.md"
ISSUE_NUM=4040
RESULT=$(_find_issue_plan)
assert_eq "tier 3: 'Closes #N' in summary → matches" \
    "$TMPROOT/docs/plans/2026-06-28-003-closes-ref-plan.md" \
    "$RESULT"

echo
echo "Tier 3 negative: #N only past line 50:"
{
    echo "# Plan: unrelated topic"
    echo ""
    for i in $(seq 1 55); do echo "Filler line $i with no issue reference."; done
    echo "This references #7070 but it is past line 50."
    echo ""
    for i in $(seq 1 5); do echo "More filler line $i."; done
} > "$TMPROOT/docs/plans/2026-06-28-004-deep-body-ref-plan.md"
ISSUE_NUM=7070
RESULT=$(_find_issue_plan 2>/dev/null || true)
assert_empty "tier 3: #N only past line 50 → no match (zone boundary)" "$RESULT"

echo
echo "Tier 3 priority: tier 1 wins over tier 3:"
# Create a plan with issue number in filename AND bare #N in body
{
    echo "# Plan: something about (#8080)"
    echo ""
    for i in $(seq 1 30); do echo "Body padding line $i for size."; done
} > "$TMPROOT/docs/plans/2026-06-28-005-fix-8080-something-plan.md"
ISSUE_NUM=8080
RESULT=$(_find_issue_plan)
assert_eq "tier 1 wins over tier 3 (filename match returned)" \
    "$TMPROOT/docs/plans/2026-06-28-005-fix-8080-something-plan.md" \
    "$RESULT"

echo
echo "Tier 3 priority: tier 2 wins over tier 3:"
# Create a plan with **Ticket:** in first 20 lines AND bare #N on line 40
{
    echo "# Plan: something"
    echo ""
    echo "**Ticket:** mika issue#9090"
    echo ""
    for i in $(seq 1 40); do echo "Body padding line $i for size."; done
    echo "Also references #9090 here on line ~45."
} > "$TMPROOT/docs/plans/2026-06-28-006-tier2-wins-plan.md"
ISSUE_NUM=9090
RESULT=$(_find_issue_plan)
assert_eq "tier 2 wins over tier 3 (anchored header match returned)" \
    "$TMPROOT/docs/plans/2026-06-28-006-tier2-wins-plan.md" \
    "$RESULT"

# ============================================================================
# mika#2038: tier-1 header refutation
#
# Tier 1 globs `*-${ISSUE_NUM}-*-plan.md` and used to return the first hit.
# For ISSUE_NUM=2026 that pattern matches `rustsec-2026-0097` — a RustSec
# advisory year, not an issue number — so a pilot dispatched for mika#2026
# was launched on an April plan about bumping `rand`.
#
# The fix keeps the glob permissive (only 255 of 745 real plans honour the
# `<date>-<NNN>-<type>-<issue>-` slot, so an exclusive positional filter
# would reopen the false-negative class of mika#1421/#1602/#1617) and
# instead refutes a candidate whose header names a DIFFERENT issue.
# Silence is not refutation: a plan with no ticket header stays eligible.
# ============================================================================

# Each case below gets its own root — the shared TMPROOT above accumulates
# fixtures from earlier sections that would pollute a glob for these numbers.
fresh_root() {
    local d
    d=$(mktemp -d "$TMPROOT/case-XXXXXX")
    mkdir -p "$d/docs/plans"
    printf '%s' "$d"
}

echo
echo "mika#2038 — tier-1 refutation (helper: _plan_header_refutes_issue):"

HELPER_ROOT=$(fresh_root)

# The founding incident's header, verbatim: no `mika` prefix, bare `#N`.
{
    echo "# Plan: Bump rand to 0.9.3+ to clear RUSTSEC-2026-0097"
    echo ""
    echo "**Issue:** #539"
    echo "**Type:** chore (dependency maintenance)"
    echo ""
    for i in $(seq 1 30); do echo "Body padding line $i for size."; done
} > "$HELPER_ROOT/docs/plans/rustsec-header.md"

if _plan_header_refutes_issue "$HELPER_ROOT/docs/plans/rustsec-header.md" 2026; then
    PASS=$((PASS + 1)); echo "  ✓ '**Issue:** #539' refutes target 2026 (founding incident header)"
else
    FAIL=$((FAIL + 1)); echo "  ✗ '**Issue:** #539' should refute target 2026"
fi

if _plan_header_refutes_issue "$HELPER_ROOT/docs/plans/rustsec-header.md" 539; then
    FAIL=$((FAIL + 1)); echo "  ✗ '**Issue:** #539' must NOT refute its own target 539"
else
    PASS=$((PASS + 1)); echo "  ✓ '**Issue:** #539' does not refute target 539"
fi

{
    echo "---"
    echo "issue: 1679"
    echo "type: fix"
    echo "---"
    echo ""
    echo "# Plan — fix(dispatch-lib): mika#1383 recovery guards (mika#1679)"
    echo ""
    for i in $(seq 1 30); do echo "Body padding line $i for size."; done
} > "$HELPER_ROOT/docs/plans/yaml-issue-header.md"

if _plan_header_refutes_issue "$HELPER_ROOT/docs/plans/yaml-issue-header.md" 1383; then
    PASS=$((PASS + 1)); echo "  ✓ YAML 'issue: 1679' refutes target 1383 (slug cites another ticket)"
else
    FAIL=$((FAIL + 1)); echo "  ✗ YAML 'issue: 1679' should refute target 1383"
fi

if _plan_header_refutes_issue "$HELPER_ROOT/docs/plans/yaml-issue-header.md" 1679; then
    FAIL=$((FAIL + 1)); echo "  ✗ YAML 'issue: 1679' must NOT refute target 1679"
else
    PASS=$((PASS + 1)); echo "  ✓ YAML 'issue: 1679' does not refute target 1679"
fi

# KTD2: silence is not refutation. 13% of the real corpus carries no marker.
{
    for i in $(seq 1 30); do echo "Body padding line $i, no ticket header at all."; done
} > "$HELPER_ROOT/docs/plans/no-header.md"

if _plan_header_refutes_issue "$HELPER_ROOT/docs/plans/no-header.md" 2026; then
    FAIL=$((FAIL + 1)); echo "  ✗ a header-less plan must NOT be refuted (KTD2)"
else
    PASS=$((PASS + 1)); echo "  ✓ header-less plan is not refuted (silence is not refutation)"
fi

# Multiple claims in the header zone: refute only when NONE of them matches.
{
    echo "# Plan: something"
    echo ""
    echo "- **Ticket:** mika issue#2038"
    echo "- **Issue:** #2026"
    echo ""
    for i in $(seq 1 30); do echo "Body padding line $i for size."; done
} > "$HELPER_ROOT/docs/plans/two-claims.md"

if _plan_header_refutes_issue "$HELPER_ROOT/docs/plans/two-claims.md" 2038; then
    FAIL=$((FAIL + 1)); echo "  ✗ header naming the target among several must NOT refute"
else
    PASS=$((PASS + 1)); echo "  ✓ header naming the target among several claims does not refute"
fi

# Word boundary: 160 must not be satisfied by #1600 (mika#1602 discipline).
{
    echo "# Plan: something"
    echo ""
    echo "**Ticket:** mika#1600"
    echo ""
    for i in $(seq 1 30); do echo "Body padding line $i for size."; done
} > "$HELPER_ROOT/docs/plans/prefix-collision.md"

if _plan_header_refutes_issue "$HELPER_ROOT/docs/plans/prefix-collision.md" 160; then
    PASS=$((PASS + 1)); echo "  ✓ '#1600' refutes target 160 (no prefix collision)"
else
    FAIL=$((FAIL + 1)); echo "  ✗ '#1600' should refute target 160"
fi

# Header zone is the first 20 lines, same as tier 2.
{
    echo "# Plan: something"
    for i in $(seq 1 40); do echo "Body padding line $i for size."; done
    echo "**Ticket:** mika#5150"
} > "$HELPER_ROOT/docs/plans/deep-claim.md"
# A frontmatter key that merely ENDS in a refuting label is not a claim.
# Found by the mika#2038 corpus diff: an unanchored `id` matched inside
# `groom_session_id: 557a7808-…` and refuted mika#1469's own plan.
{
    echo "---"
    echo "title: \"fix(engine): webhook_zero_tools guard prefix-narrowing\""
    echo "type: fix"
    echo "origin: GitHub issue mika#1469"
    echo "groom_session_id: 557a7808-17f2-4f7e-bcfe-25e8df3021d9"
    echo "---"
    echo ""
    for i in $(seq 1 30); do echo "Body padding line $i for size."; done
} > "$HELPER_ROOT/docs/plans/session-id-frontmatter.md"

if _plan_header_refutes_issue "$HELPER_ROOT/docs/plans/session-id-frontmatter.md" 1469; then
    FAIL=$((FAIL + 1)); echo "  ✗ 'groom_session_id:' must NOT be read as an issue claim"
else
    PASS=$((PASS + 1)); echo "  ✓ 'groom_session_id: 557a…' is not an issue claim (label is anchored)"
fi

# A cross-reference is not an ownership claim. `Related issue: #456` names an
# issue the plan RELATES to; reading it as ownership refutes the plan for its
# own ticket and drops it out of tier 1.
{
    echo "# Plan — mika#852 follow-up"
    echo ""
    echo "Related issue: #456"
    echo ""
    for i in $(seq 1 30); do echo "Body padding line $i for size."; done
} > "$HELPER_ROOT/docs/plans/cross-reference.md"

if _plan_header_refutes_issue "$HELPER_ROOT/docs/plans/cross-reference.md" 852; then
    FAIL=$((FAIL + 1)); echo "  ✗ 'Related issue: #456' must NOT be read as an ownership claim"
else
    PASS=$((PASS + 1)); echo "  ✓ 'Related issue: #456' is a cross-reference, not a claim"
fi

# Prose that happens to contain a label word is not a claim either.
{
    echo "# Plan: something"
    echo ""
    echo "The issue: 3 phases remain before this lands."
    echo ""
    for i in $(seq 1 30); do echo "Body padding line $i for size."; done
} > "$HELPER_ROOT/docs/plans/prose-label.md"

if _plan_header_refutes_issue "$HELPER_ROOT/docs/plans/prose-label.md" 852; then
    FAIL=$((FAIL + 1)); echo "  ✗ prose 'The issue: 3 phases' must NOT be read as a claim"
else
    PASS=$((PASS + 1)); echo "  ✓ prose 'The issue: 3 phases' is not a claim"
fi

# Two issue numbers in one label line: both are claims, not just the last.
{
    echo "# Plan: something"
    echo ""
    echo "**Ticket:** mika#1772/#1773"
    echo ""
    for i in $(seq 1 30); do echo "Body padding line $i for size."; done
} > "$HELPER_ROOT/docs/plans/two-numbers-one-line.md"

if _plan_header_refutes_issue "$HELPER_ROOT/docs/plans/two-numbers-one-line.md" 1772; then
    FAIL=$((FAIL + 1)); echo "  ✗ 'mika#1772/#1773' must claim BOTH numbers, not only the last"
else
    PASS=$((PASS + 1)); echo "  ✓ 'mika#1772/#1773' claims both numbers"
fi

if _plan_header_refutes_issue "$HELPER_ROOT/docs/plans/two-numbers-one-line.md" 1773; then
    FAIL=$((FAIL + 1)); echo "  ✗ 'mika#1772/#1773' must not refute its own second number"
else
    PASS=$((PASS + 1)); echo "  ✓ 'mika#1772/#1773' does not refute 1773 either"
fi


if _plan_header_refutes_issue "$HELPER_ROOT/docs/plans/deep-claim.md" 2026; then
    FAIL=$((FAIL + 1)); echo "  ✗ a claim past line 20 must NOT refute (header-zone scope)"
else
    PASS=$((PASS + 1)); echo "  ✓ claim past line 20 does not refute (header-zone scope)"
fi

# ============================================================================
# mika#2606: the three typographic shapes our plans actually write, plus the
# quote block.
#
# The mika#2038 reader required the colon GLUED to the label and admitted no
# quote prefix. Our plans are written in French — space before the colon — and
# often sit their header in a `>` block, so the reader was mute on most of them:
# measured on the 165 plans of 2026-09, it read 39 headers and missed 126, of
# which 112 carry a real label line. The refutation guard above therefore
# refuted nothing on those plans. It did not fail; it saw nothing — the mika#2205
# class, where a guard nobody has exercised reads exactly like one that works.
#
# THESE HEADER LINES ARE REAL AND FROZEN. Each is copied verbatim from the plan
# named beside it. Do NOT refresh them from docs/plans/ and do NOT replace them
# with tidier equivalents: regenerating fixtures from the repo erases the very
# shapes the reader must recognise, which is the doctrine mika#2158 had to write
# for its own frozen fixtures. They are LINES, not copies of the plan files —
# six whole plans would add ~100 KB of noise and drift the day someone edits one.
# ============================================================================

echo
echo "mika#2606 — the header shapes our plans really write (helper: _plan_header_claimed_issues):"

SHAPES_ROOT=$(fresh_root)

# Writes a plan whose header zone carries exactly $2 (via this file's own
# write_plan, which already pads past the 500-byte filter), and returns what the
# reader claims from it as a space-separated set.
claims_of() {
    local nick="$1" line="$2" f
    f="$SHAPES_ROOT/docs/plans/shape-${nick}.md"
    write_plan "$f" "$line"
    _plan_header_claimed_issues "$f" | tr '\n' ' ' | sed 's/ $//'
}

# --- Non-regression: the five shapes mika#2038/#1617 already read. These sit
# --- in the same block as what changes, so a regression is visible next to it.
assert_eq "'**Issue:** #539' still claims 539 (founding incident)" \
    "539" "$(claims_of glued-bold '**Issue:** #539')"
assert_eq "YAML 'issue: 1679' still claims 1679 (bare numeric, mika#1617)" \
    "1679" "$(claims_of glued-yaml 'issue: 1679')"
assert_eq "YAML 'number: 3030' still claims 3030" \
    "3030" "$(claims_of glued-number 'number: 3030')"
assert_eq "'issue: senara-solutions/mika#1772' still claims 1772 (org prefix)" \
    "1772" "$(claims_of glued-org 'issue: senara-solutions/mika#1772')"
assert_eq "'**Ticket:** mika#1772/#1773' still claims BOTH numbers" \
    "1772 1773" "$(claims_of glued-two '**Ticket:** mika#1772/#1773')"

# --- Shape 1: the space sits INSIDE the bold (`**Ticket :**`). 50 plans.
# From docs/plans/2026-09-15-003-fix-2295-*-plan.md
assert_eq "'**Ticket :** mika issue#2295' claims 2295 (space inside the bold)" \
    "2295" "$(claims_of fr-inside '**Ticket :** mika issue#2295 — fenêtre de contexte')"
# From docs/plans/2026-09-15-005-fix-2293-*-plan.md — the fourth header the ticket
# cites by name. Same shape as 2295, asserted rather than assumed covered, and its
# transcribed title carries a backticked env var and a `120 s` that must NOT be
# read as a claim.
assert_eq "'**Ticket :** mika issue#2293 — \`MIKA_…\` (120 s) …' claims only 2293" \
    "2293" "$(claims_of fr-inside-envvar '**Ticket :** mika issue#2293 — `MIKA_LLM_HTTP_TIMEOUT_SECS` (120 s) coupe une génération')"

# --- Shape 2: the header sits in a quote block. 28 plans.
# From docs/plans/2026-09-15-004-fix-2315-*-plan.md
assert_eq "'> Ticket : senara-solutions/mika#2315' claims 2315 (quote block)" \
    "2315" "$(claims_of quoted-bare '> Ticket : senara-solutions/mika#2315 (p1 substrat)')"
# From docs/plans/2026-09-15-004-test-2310-*-plan.md
assert_eq "'> - **Ticket :** …#2310' claims 2310 (quote + dash + bold)" \
    "2310" "$(claims_of quoted-dash-bold '> - **Ticket :** senara-solutions/mika#2310')"

# --- Shape 3: the bold CLOSES before the colon (`**Ticket** :`). 9 plans, and
# --- the shape the ticket's own proposed pattern does NOT reach: its
# --- `(\s*:\*\*|\s*:)` reads the space inside the bold but not outside it.
# --- Implemented to the ticket's letter, 9 real headers would stay unread and
# --- AC3 would be reported satisfied over them.
# From docs/plans/2026-09-21-003-fix-2331-*-plan.md
assert_eq "'- **Ticket** : …#2331' claims 2331 (bold closes before the colon)" \
    "2331" "$(claims_of fr-outside '- **Ticket** : senara-solutions/mika#2331')"
# From docs/plans/2026-09-24-002-fix-2522-*-plan.md
assert_eq "'> **Ticket** : …#2523' claims 2523 (quote + bold closes)" \
    "2523" "$(claims_of quoted-fr-outside '> **Ticket** : senara-solutions/mika#2523 — « … »')"
# From docs/plans/2026-09-27-001-fix-2575-*-plan.md — value wrapped in backticks
assert_eq "'- **Ticket** : \`mika issue#2575\`' claims 2575 (backticked value)" \
    "2575" "$(claims_of fr-outside-backtick '- **Ticket** : `mika issue#2575`')"

# --- The dominant shape: the ticket TITLE transcribed after the number, which
# --- imports every `#N` the title contains. Asserted with BOTH numbers, not
# --- just the right one: that is the third mika#2038 narrowing ("every `#N` on
# --- a label line counts") pinned on a line the widening makes newly readable.
# --- A greedy read keeping only the last `#N` would go red here — the very
# --- defect that narrowing was written for, when `**Ticket:** mika#1772/#1773`
# --- claimed only 1773. Widening can only GROW the claimed set, and refutation
# --- needs NONE of the claimed numbers to be the target, so a bigger set makes
# --- refutation less likely, never more.
# From docs/plans/2026-09-30-003-fix-2606-*-plan.md (this ticket's own plan)
assert_eq "a transcribed title claims its own number AND the ones it cites" \
    "2038 2606" \
    "$(claims_of transcribed-title '**Ticket :** mika issue#2606 — garde de réfutation #2038 muette')"

echo
echo "mika#2606 — the two patterns move together (bare-numeric in the NEW shapes):"

# The function reads by two branches: a `grep` for `#N`, and a `sed` that strips
# the prefix so a `grep` can see a BARE numeric value. Each carried its own copy
# of the prefix. Widening the grep alone leaves the sed blind on exactly the
# lines the grep just admitted — and every `#N` fixture above stays green, so a
# half-fix is green on all of them and silently broken only here. These four are
# the only assertions that tell "both patterns moved" from "the `#N` half works".
assert_eq "bare numeric survives the space before the colon" \
    "1679" "$(claims_of nu-fr 'issue : 1679')"
assert_eq "bare numeric survives a quote prefix" \
    "1679" "$(claims_of nu-quoted '> issue: 1679')"
assert_eq "bare numeric survives quote AND space before the colon" \
    "1679" "$(claims_of nu-quoted-fr '> issue : 1679')"
assert_eq "bare numeric survives the bold closing before the colon" \
    "1679" "$(claims_of nu-fr-outside '- **issue** : 1679')"

echo
echo "mika#2606 — the three mika#2038 narrowings are intact:"

# Narrowing 1: the label anchors the line. Widening the prefix must not let a
# word in front of the label through.
assert_empty "'Related issue: #456' is still a cross-reference, not a claim" \
    "$(claims_of narrow-xref 'Related issue: #456')"
assert_empty "prose 'The issue: 3 phases remain' is still not a claim" \
    "$(claims_of narrow-prose 'The issue: 3 phases remain before this lands.')"
# Narrowing 2: `id` is not a refuting label.
assert_empty "'groom_session_id: 557a…' still claims nothing" \
    "$(claims_of narrow-sessionid 'groom_session_id: 557a7808-17f2-4f7e-bcfe-25e8df3021d9')"
# A NEW negative the widening makes thinkable: `[[:space:]]*` must not span
# letters, so a label followed by words is not a header field. The property holds
# by construction — which is exactly the kind one believes and never checks.
assert_empty "'**Ticket** de fond : mika#111' claims nothing (space spans no letters)" \
    "$(claims_of narrow-words '**Ticket** de fond : mika#111')"

echo
echo "mika#2606 — the two bounds that keep the widening from claiming rubbish:"

# Bound 1: the quote prefix admits at most ONE `>`. Our issue bodies carry their
# own `> - **Ticket:**` callouts, so a plan that quotes a ticket body inside its
# 20-line header zone produces `> > - **Ticket:**` — a FOREIGN header, in the
# zone chosen to keep quoted foreign headers out. Unbounded nesting would read it
# as this plan's own claim and refute the plan for its real ticket. Measured: 0
# plans change across the corpus when the prefix is bounded to one.
assert_empty "a NESTED quote is a quoted foreign header, not this plan's claim" \
    "$(claims_of bound-nested-quote '> > - **Ticket :** senara-solutions/mika#2038')"
assert_eq "one quote level is still this plan's own header" \
    "2038" "$(claims_of bound-one-quote '> - **Ticket :** senara-solutions/mika#2038')"

# Bound 2: a bare numeric value counts only when the number is the WHOLE value.
# A prefix match reads an issue claim out of a date, a version or a sentence, and
# such a plan then refutes for every target including its own. The first of these
# is a PRE-EXISTING sharp edge (the old glued pattern claimed 2026 from it too);
# the widening would have extended it to the French and quote forms.
assert_empty "'**Ticket:** 2026-09-30' claims nothing (a date is not an issue)" \
    "$(claims_of bound-date '**Ticket:** 2026-09-30')"
assert_empty "'- Issue : 3 phases remain' claims nothing (a sentence is not an issue)" \
    "$(claims_of bound-sentence '- Issue : 3 phases remain')"
assert_empty "'number : 1.2.3' claims nothing (a version is not an issue)" \
    "$(claims_of bound-version 'number : 1.2.3')"
assert_empty "'> Issue : 42 tickets restants' claims nothing (leading count is not an issue)" \
    "$(claims_of bound-count '> Issue :    42 tickets restants')"
# …and the two real bare-numeric shapes mika#1617 taught must survive the bound,
# including one with a trailing blank (a CRLF file would otherwise go silent).
assert_eq "bare numeric with a trailing blank still claims" \
    "1679" "$(claims_of bound-trailing-blank 'issue: 1679 ')"

# And the widening must still REFUTE, not merely parse: a French-typography
# header naming another ticket is the population the guard was mute on.
{
    echo "# Plan — mika#2572"
    echo ""
    echo "**Ticket :** senara-solutions/mika#2572"
    echo ""
    for i in $(seq 1 30); do echo "Body padding line $i for size."; done
} > "$SHAPES_ROOT/docs/plans/fr-header-refutes.md"

if _plan_header_refutes_issue "$SHAPES_ROOT/docs/plans/fr-header-refutes.md" 1837; then
    PASS=$((PASS + 1)); echo "  ✓ '**Ticket :** …#2572' refutes target 1837 (the guard was mute here)"
else
    FAIL=$((FAIL + 1)); echo "  ✗ '**Ticket :** …#2572' should refute target 1837"
fi

if _plan_header_refutes_issue "$SHAPES_ROOT/docs/plans/fr-header-refutes.md" 2572; then
    FAIL=$((FAIL + 1)); echo "  ✗ '**Ticket :** …#2572' must NOT refute its own target 2572"
else
    PASS=$((PASS + 1)); echo "  ✓ '**Ticket :** …#2572' does not refute its own target 2572"
fi

echo
echo "mika#2038 — tier 1 discards the RustSec false positive:"

CASE_ROOT=$(fresh_root)
RUSTSEC_PLAN="$CASE_ROOT/docs/plans/2026-04-11-003-chore-deps-bump-rand-clear-rustsec-2026-0097-plan.md"
{
    echo "# Plan: Bump rand to 0.9.3+ to clear RUSTSEC-2026-0097"
    echo ""
    echo "**Issue:** #539"
    echo "**Type:** chore (dependency maintenance)"
    echo ""
    for i in $(seq 1 30); do echo "Body padding line $i for size."; done
} > "$RUSTSEC_PLAN"

WORKTREE_DIR="$CASE_ROOT"
ISSUE_NUM=2026
RESULT=$(_find_issue_plan 2>/dev/null || true)
assert_empty "the April rustsec-2026-0097 plan is not returned for #2026" "$RESULT"

# Tier 3 is exercised for real below: a body that cites the target number is
# the shape the real corpus has, and the shape that made the first draft of
# this fix return a foreign plan for #2026.
echo
echo "mika#2038 — the correct plan still wins when both are present:"
CORRECT_PLAN="$CASE_ROOT/docs/plans/2026-08-29-004-obs-loop-pr-origin-plan.md"
{
    echo "# Plan: PR origin is not measurable"
    echo ""
    echo "**Ticket:** mika issue#2026"
    echo ""
    for i in $(seq 1 30); do echo "Body padding line $i for size."; done
} > "$CORRECT_PLAN"

RESULT=$(_find_issue_plan 2>/dev/null)
assert_eq "correct #2026 plan is found via tier 2 once tier 1 refutes the April one" \
    "$CORRECT_PLAN" "$RESULT"

echo
echo "mika#2038 — a refuted candidate is not handed back by tier 3:"

# Every fixture above pads its body with text that never mentions the target,
# so tier 3 structurally cannot fire and a green "not returned" assertion
# proves nothing about it. Real plans cite other tickets in their prose all
# the time — this plan's own Problem Frame names mika#2026 nine times. The
# refutation has to hold at the tier that reads bodies, not just at tier 1.
CASE_ROOT=$(fresh_root)
{
    echo "# Plan: Bump rand to 0.9.3+ to clear RUSTSEC-2026-0097"
    echo ""
    echo "**Issue:** #539"
    echo ""
    for i in $(seq 1 30); do echo "Body padding line $i for size."; done
} > "$CASE_ROOT/docs/plans/2026-04-11-003-chore-deps-bump-rand-clear-rustsec-2026-0097-plan.md"
{
    echo "# Plan: an unrelated ticket that merely discusses mika#2026"
    echo ""
    echo "**Ticket:** mika issue#2038"
    echo ""
    echo "A pilot dispatched for mika#2026 was launched on the wrong plan."
    echo ""
    for i in $(seq 1 30); do echo "Body padding line $i for size."; done
} > "$CASE_ROOT/docs/plans/2026-08-29-002-fix-2038-tier1-refutation-plan.md"

WORKTREE_DIR="$CASE_ROOT"
ISSUE_NUM=2026
RESULT=$(_find_issue_plan 2>/dev/null || true)
assert_empty "no plan is returned for #2026 when every candidate belongs to another issue" "$RESULT"

echo
echo "mika#2038 — off-slot filenames still resolve at tier 1 (no false negatives):"

# 66% of the real corpus does not honour the <date>-<NNN>-<type>-<issue>- slot.
CASE_ROOT=$(fresh_root)
OFFSLOT_PLAN="$CASE_ROOT/docs/plans/2026-05-19-feat-1150-send-message-guard-cohort-F2-plan.md"
{
    echo "# Plan: post-crash send_message guard (mika#1150 F2)"
    echo ""
    echo "ticket: mika#1150 (F2 + partial F3 only)"
    echo ""
    for i in $(seq 1 30); do echo "Body padding line $i for size."; done
} > "$OFFSLOT_PLAN"

WORKTREE_DIR="$CASE_ROOT"
ISSUE_NUM=1150
RESULT=$(_find_issue_plan 2>/dev/null)
assert_eq "off-slot filename (no NNN counter) still returned" "$OFFSLOT_PLAN" "$RESULT"

CASE_ROOT=$(fresh_root)
MIKA_PREFIX_PLAN="$CASE_ROOT/docs/plans/2026-06-10-001-fix-mika-1475-deploy-info-off-main-abort-plan.md"
{
    echo "# Plan: deploy info off-main abort"
    echo ""
    for i in $(seq 1 30); do echo "Body padding line $i for size."; done
} > "$MIKA_PREFIX_PLAN"

WORKTREE_DIR="$CASE_ROOT"
ISSUE_NUM=1475
RESULT=$(_find_issue_plan 2>/dev/null)
assert_eq "header-less, 'mika-' prefixed filename still returned (KTD2 + KTD1)" \
    "$MIKA_PREFIX_PLAN" "$RESULT"

echo
echo "mika#2038 — slot position ranks survivors (KTD4):"

CASE_ROOT=$(fresh_root)
IN_SLOT="$CASE_ROOT/docs/plans/2026-07-01-002-fix-3300-in-slot-plan.md"
OFF_SLOT="$CASE_ROOT/docs/plans/2026-07-02-001-fix-rustsec-3300-0097-plan.md"
for f in "$IN_SLOT" "$OFF_SLOT"; do
    { echo "# Plan: candidate"; echo ""
      for i in $(seq 1 30); do echo "Body padding line $i for size."; done; } > "$f"
done

WORKTREE_DIR="$CASE_ROOT"
ISSUE_NUM=3300
RESULT=$(_find_issue_plan 2>/dev/null)
assert_eq "in-slot candidate beats the newer off-slot one" "$IN_SLOT" "$RESULT"

CASE_ROOT=$(fresh_root)
OLDER="$CASE_ROOT/docs/plans/2026-07-01-001-fix-3400-older-plan.md"
NEWER="$CASE_ROOT/docs/plans/2026-07-09-001-fix-3400-newer-plan.md"
for f in "$OLDER" "$NEWER"; do
    { echo "# Plan: candidate"; echo ""
      for i in $(seq 1 30); do echo "Body padding line $i for size."; done; } > "$f"
done

WORKTREE_DIR="$CASE_ROOT"
ISSUE_NUM=3400
RESULT=$(_find_issue_plan 2>/dev/null)
assert_eq "two in-slot candidates → reverse-sort first (most recent) wins" "$NEWER" "$RESULT"

echo
echo "mika#2038 — the selection is logged to stderr (R5):"

CASE_ROOT=$(fresh_root)
DECOY="$CASE_ROOT/docs/plans/2026-04-11-003-chore-deps-bump-rand-clear-rustsec-2026-0097-plan.md"
{
    echo "# Plan: Bump rand"
    echo ""
    echo "**Issue:** #539"
    echo ""
    for i in $(seq 1 30); do echo "Body padding line $i for size."; done
} > "$DECOY"
KEEPER="$CASE_ROOT/docs/plans/2026-08-29-005-obs-2026-real-plan.md"
{
    echo "# Plan: the real one"
    echo ""
    echo "**Ticket:** mika issue#2026"
    echo ""
    for i in $(seq 1 30); do echo "Body padding line $i for size."; done
} > "$KEEPER"

WORKTREE_DIR="$CASE_ROOT"
ISSUE_NUM=2026
STDERR=$(_find_issue_plan 2>&1 >/dev/null || true)

case "$STDERR" in
    *rustsec-2026-0097*539*) PASS=$((PASS + 1)); echo "  ✓ discard is logged with the candidate and the issue its header claimed" ;;
    *) FAIL=$((FAIL + 1)); echo "  ✗ discard line missing the candidate path and claimed issue; got: $STDERR" ;;
esac

case "$STDERR" in
    *2026-08-29-005-obs-2026-real-plan.md*) PASS=$((PASS + 1)); echo "  ✓ selection is logged with the chosen path" ;;
    *) FAIL=$((FAIL + 1)); echo "  ✗ selection line missing the chosen path; got: $STDERR" ;;
esac

echo
echo "mika#2038 — the refutation ledger tells callers WHY nothing was returned (R6):"

# The three PIPELINE FAILURE strings used to assert "no filename match" and send
# the operator after a discovery bug or pilot drift. After a refutation that is
# false: a plan matched and was discarded on purpose. Callers read this global.
CASE_ROOT=$(fresh_root)
{
    echo "# Plan: Bump rand"
    echo ""
    echo "**Issue:** #539"
    echo ""
    for i in $(seq 1 30); do echo "Body padding line $i for size."; done
} > "$CASE_ROOT/docs/plans/2026-04-11-003-chore-deps-bump-rand-clear-rustsec-2026-0097-plan.md"

WORKTREE_DIR="$CASE_ROOT"
ISSUE_NUM=2026
_find_issue_plan >/dev/null 2>&1 || true
case "${FIND_ISSUE_PLAN_REFUTED:-}" in
    *rustsec-2026-0097*539*) PASS=$((PASS + 1)); echo "  ✓ the discarded candidate and its claimed issue reach the caller" ;;
    *) FAIL=$((FAIL + 1)); echo "  ✗ FIND_ISSUE_PLAN_REFUTED did not name the discard; got: '${FIND_ISSUE_PLAN_REFUTED:-}'" ;;
esac

# And it is cleared on entry, so a later clean call cannot inherit a stale claim.
CASE_ROOT=$(fresh_root)
GOOD="$CASE_ROOT/docs/plans/2026-08-29-006-fix-4242-clean-plan.md"
{
    echo "# Plan: clean"; echo ""
    for i in $(seq 1 30); do echo "Body padding line $i for size."; done
} > "$GOOD"
WORKTREE_DIR="$CASE_ROOT"
ISSUE_NUM=4242
_find_issue_plan >/dev/null 2>&1 || true
if [ -z "${FIND_ISSUE_PLAN_REFUTED:-}" ]; then
    PASS=$((PASS + 1)); echo "  ✓ the ledger is cleared on entry (no stale claim carried forward)"
else
    FAIL=$((FAIL + 1)); echo "  ✗ stale refutation carried into a clean call: '${FIND_ISSUE_PLAN_REFUTED}'"
fi

echo
echo "mika#2038 — empty plans dir is unchanged:"
CASE_ROOT=$(fresh_root)
WORKTREE_DIR="$CASE_ROOT"
ISSUE_NUM=9999
RESULT=$(_find_issue_plan 2>/dev/null || true)
assert_empty "empty docs/plans → no match, no stdout" "$RESULT"

# Restore the shared root for anything appended after this section.
WORKTREE_DIR="$TMPROOT"

# ============================================================================
# mika#3188 — a plan inherited unchanged from `main` is not this groom's product
#
# On a multi-slice ticket (one plan per slice, each merged with its slice) the
# plans of merged slices sit in the dispatch worktree by inheritance from
# `main`. A groom that wrote nothing was therefore handed the previous slice's
# plan: the Class C policy-deny text was skipped, the architect re-read an
# already-delivered plan, and the GROOMED callout certified a session that had
# produced nothing. Measured 2026-11-28 on mika#3178 slice 4, twice.
#
# The filter is opt-in on FIND_ISSUE_PLAN_REQUIRE_PRODUCED, armed only on the
# `dev-groom` arm of dispatch_claude_pilot. Every case above runs unarmed and
# is unchanged — that is the property the opt-in buys.
# ============================================================================

_fip_git_fixture() {
    # A real git repo whose `origin/main` resolves, with no remote and no
    # network: `update-ref refs/remotes/origin/main HEAD` is the whole trick.
    #
    # Deliberately NOT borrowing lib-dispatch-lib-groom-gate-fixtures.sh (a
    # bare + `file://` clone pair): this suite is standalone, the mika#3178
    # aggregate split is in flight, and a new coupling toward its libraries is
    # precisely what must not be created now.
    #
    # Args: $1 = repo dir (already holding the files to commit).
    local d="$1"
    git -C "$d" init -q
    git -C "$d" config user.email "fixture@example.invalid"
    git -C "$d" config user.name "fixture"
    git -C "$d" add -A
    git -C "$d" commit -q -m "fixture: base commit standing in for origin/main"
    git -C "$d" update-ref refs/remotes/origin/main HEAD
}

_fip_call() {
    # The POST-FLIGHT'S OWN IDIOM, and the reason it is not `$(…)`: the two
    # ledgers `_find_issue_plan` fills are globals, and a command substitution
    # is a subshell, so a `$(…)` call reads them back empty at exactly the site
    # built to annex them. That is the trap `_plan_provenance` documents, and it
    # is why `PLAN_REFUTED_NOTE` had been inert since mika#2038. Measured here
    # first: the cases below failed on an empty ledger across a `$(…)` and pass
    # on a bare call. The answer comes back by name, in FIND_ISSUE_PLAN_PATH.
    FIP_RC=0
    _find_issue_plan >/dev/null 2>&1 || FIP_RC=$?
    RESULT="${FIND_ISSUE_PLAN_PATH:-}"
}

echo
echo "mika#3188 — AC1: the only plan of the ticket is inherited from main, the groom wrote nothing:"

CASE_ROOT=$(fresh_root)
INHERITED="$CASE_ROOT/docs/plans/2026-11-28-001-test-3178-slice-3-plan.md"
write_plan "$INHERITED" "**Ticket:** mika issue#3178"
_fip_git_fixture "$CASE_ROOT"

WORKTREE_DIR="$CASE_ROOT"
ISSUE_NUM=3178
FIND_ISSUE_PLAN_REQUIRE_PRODUCED=1
_fip_call

assert_empty "inherited-only plan → no answer (not 'already committed')" "$RESULT"
assert_empty "inherited-only plan → no stdout either" "$(_find_issue_plan 2>/dev/null || true)"
if [ "$FIP_RC" -ne 0 ]; then
    PASS=$((PASS + 1)); echo "  ✓ _find_issue_plan returns non-zero, so the post-flight declares a groom failure"
else
    FAIL=$((FAIL + 1)); echo "  ✗ _find_issue_plan returned 0 on an inherited-only plan"
fi
case "${FIND_ISSUE_PLAN_INHERITED:-}" in
    *2026-11-28-001-test-3178-slice-3-plan.md*)
        PASS=$((PASS + 1)); echo "  ✓ FIND_ISSUE_PLAN_INHERITED names the discarded file for the operator" ;;
    *)
        FAIL=$((FAIL + 1)); echo "  ✗ the ledger did not name the discard; got: '${FIND_ISSUE_PLAN_INHERITED:-}'" ;;
esac

# The ledger is a global, not a `local` — the post-flight reads it AFTER the
# call to compose PLAN_INHERITED_NOTE. A `local` would leave the three annexed
# notes permanently empty, and this assertion is what makes that redden.
echo
echo "mika#3188 — the same fixture, UNARMED, is unchanged (what the opt-in buys):"
unset FIND_ISSUE_PLAN_REQUIRE_PRODUCED
_fip_call
assert_eq "unarmed → the inherited plan is still found, exactly as before" "$INHERITED" "$RESULT"
assert_empty "unarmed → the inherited ledger stays empty" "${FIND_ISSUE_PLAN_INHERITED:-}"

echo
echo "mika#3188 — AC4: a plan this groom committed on the branch is still found:"

CASE_ROOT=$(fresh_root)
OLD_SLICE="$CASE_ROOT/docs/plans/2026-11-28-001-test-3178-slice-3-plan.md"
write_plan "$OLD_SLICE" "**Ticket:** mika issue#3178"
_fip_git_fixture "$CASE_ROOT"
# This slice's plan: written AFTER the base commit, so absent from origin/main.
NEW_SLICE="$CASE_ROOT/docs/plans/2026-11-29-002-test-3178-slice-4-plan.md"
write_plan "$NEW_SLICE" "**Ticket:** mika issue#3178"
git -C "$CASE_ROOT" add -A
git -C "$CASE_ROOT" commit -q -m "docs(plans): slice 4 plan, committed on the dispatch branch"

WORKTREE_DIR="$CASE_ROOT"
ISSUE_NUM=3178
FIND_ISSUE_PLAN_REQUIRE_PRODUCED=1
_fip_call
assert_eq "two plans, one inherited one committed here → the committed one wins" "$NEW_SLICE" "$RESULT"
assert_eq "the global answer and stdout agree (four callers still read stdout)" \
    "$NEW_SLICE" "$(_find_issue_plan 2>/dev/null || true)"
case "${FIND_ISSUE_PLAN_INHERITED:-}" in
    *2026-11-28-001-test-3178-slice-3-plan.md*)
        PASS=$((PASS + 1)); echo "  ✓ the inherited sibling is still named in the ledger, even on success" ;;
    *)
        FAIL=$((FAIL + 1)); echo "  ✗ the inherited sibling was not recorded; got: '${FIND_ISSUE_PLAN_INHERITED:-}'" ;;
esac

echo
echo "mika#3188 — AC4 variant: inherited THEN modified in the worktree is produced:"

# The filter is on byte identity, not on existence on `main`. A groom that
# revises an existing plan in place — which is what the re-groom of this very
# ticket did — has produced it.
CASE_ROOT=$(fresh_root)
REVISED="$CASE_ROOT/docs/plans/2026-11-28-001-test-3178-slice-3-plan.md"
write_plan "$REVISED" "**Ticket:** mika issue#3178"
_fip_git_fixture "$CASE_ROOT"
echo "rev 2: a line this groom added, so the blob differs from origin/main." >> "$REVISED"

WORKTREE_DIR="$CASE_ROOT"
ISSUE_NUM=3178
FIND_ISSUE_PLAN_REQUIRE_PRODUCED=1
_fip_call
assert_eq "inherited then modified → found (identity of bytes, not of path)" "$REVISED" "$RESULT"
assert_empty "a modified plan is not recorded as inherited" "${FIND_ISSUE_PLAN_INHERITED:-}"

echo
echo "mika#3188 — fail-open: no origin/main is a NON-measure, never a refusal:"

# Risk 2 of the plan: this suite is not a git repo in its other cases, and a
# shallow clone has no origin/main either. We refute on evidence, never on
# absence — so discovery must behave exactly as it did before.
CASE_ROOT=$(fresh_root)
NO_GIT="$CASE_ROOT/docs/plans/2026-11-28-001-test-3178-slice-3-plan.md"
write_plan "$NO_GIT" "**Ticket:** mika issue#3178"

WORKTREE_DIR="$CASE_ROOT"
ISSUE_NUM=3178
FIND_ISSUE_PLAN_REQUIRE_PRODUCED=1
_fip_call
assert_eq "armed but no git repo at all → the plan is still found" "$NO_GIT" "$RESULT"
assert_empty "a non-measure records no discard" "${FIND_ISSUE_PLAN_INHERITED:-}"

# A git repo with no `origin/main` ref — the shallow-clone shape.
CASE_ROOT=$(fresh_root)
NO_MAIN="$CASE_ROOT/docs/plans/2026-11-28-001-test-3178-slice-3-plan.md"
write_plan "$NO_MAIN" "**Ticket:** mika issue#3178"
git -C "$CASE_ROOT" init -q
git -C "$CASE_ROOT" config user.email "fixture@example.invalid"
git -C "$CASE_ROOT" config user.name "fixture"
git -C "$CASE_ROOT" add -A
git -C "$CASE_ROOT" commit -q -m "fixture: committed, but no origin/main exists"

WORKTREE_DIR="$CASE_ROOT"
ISSUE_NUM=3178
FIND_ISSUE_PLAN_REQUIRE_PRODUCED=1
RESULT=$(_find_issue_plan 2>/dev/null || true)
assert_eq "armed, git repo, no origin/main → the plan is still found" "$NO_MAIN" "$RESULT"

echo
echo "mika#3188 — the predicate itself (two arguments, no global read):"

CASE_ROOT=$(fresh_root)
PRED_PLAN="$CASE_ROOT/docs/plans/2026-11-28-001-test-3178-slice-3-plan.md"
write_plan "$PRED_PLAN" "**Ticket:** mika issue#3178"
_fip_git_fixture "$CASE_ROOT"

if _plan_is_inherited_unchanged "$CASE_ROOT" "$PRED_PLAN"; then
    PASS=$((PASS + 1)); echo "  ✓ identical to origin/main → 0"
else
    FAIL=$((FAIL + 1)); echo "  ✗ identical to origin/main returned non-zero"
fi
if _plan_is_inherited_unchanged "$CASE_ROOT" "/etc/hostname"; then
    FAIL=$((FAIL + 1)); echo "  ✗ a path outside the worktree was called inherited"
else
    PASS=$((PASS + 1)); echo "  ✓ path outside the worktree → 1 (fail-open on a non-measure)"
fi
if _plan_is_inherited_unchanged "$CASE_ROOT" "$CASE_ROOT/docs/plans/absent-plan.md"; then
    FAIL=$((FAIL + 1)); echo "  ✗ an unhashable (absent) file was called inherited"
else
    PASS=$((PASS + 1)); echo "  ✓ unhashable file → 1 (fail-open on a non-measure)"
fi

echo
echo "mika#3188 — KTD1 structural guard: the grooming gate never asks this question:"

# AC3's second half, asserted on the SHAPE of the code rather than on a run.
# `_plan_provenance`'s doc-comment refuses to be a gate condition — a ticket
# that was legitimately groomed and whose PR merged also carries its plan on
# `main`, so blocking the gate on inheritance would re-strand exactly the
# tickets the gate exists to protect. That refusal stays right, and this
# assertion is what keeps a future refactor from quietly pulling the filter
# into the gate. It lands WITH the change it guards: a guard that arrives
# afterwards guards nothing.
#
# SCOPE IS BOUNDED, and the maintenance note above `_plan_provenance` in
# dispatch-lib.sh says so: a redirection through a function-name variable, an
# `eval`, or a rename of `_find_issue_plan` would all pass through here without
# the KTD1 contract being honoured; a rename of `_plan_provenance` would redden
# it with no defect present. If KTD1 evolves, update this assertion or remove
# it with its reason written down — never let it pass in silence.
GATE_BODY=$(declare -f _committed_plan_on_branch)
case "$GATE_BODY" in
    *_find_issue_plan*)
        FAIL=$((FAIL + 1)); echo "  ✗ _committed_plan_on_branch now calls _find_issue_plan — the gate inherited the producer's question (KTD1)" ;;
    *)
        PASS=$((PASS + 1)); echo "  ✓ _committed_plan_on_branch does not call _find_issue_plan" ;;
esac

PROV_BODY=$(declare -f _plan_provenance)
case "$PROV_BODY" in
    *_find_issue_plan*)
        FAIL=$((FAIL + 1)); echo "  ✗ _plan_provenance now calls _find_issue_plan (KTD1)" ;;
    *)
        PASS=$((PASS + 1)); echo "  ✓ _plan_provenance does not call _find_issue_plan" ;;
esac
case "$PROV_BODY" in
    *FIND_ISSUE_PLAN_REQUIRE_PRODUCED*)
        FAIL=$((FAIL + 1)); echo "  ✗ _plan_provenance reads the arming global — it describes, it must never decide (KTD1)" ;;
    *)
        PASS=$((PASS + 1)); echo "  ✓ _plan_provenance does not read FIND_ISSUE_PLAN_REQUIRE_PRODUCED" ;;
esac
case "$PROV_BODY" in
    *"return 1"*)
        FAIL=$((FAIL + 1)); echo "  ✗ _plan_provenance now refuses — it describes, never decides (KTD1)" ;;
    *)
        PASS=$((PASS + 1)); echo "  ✓ _plan_provenance still has no refusal path" ;;
esac

# Restore the shared root and disarm, so anything appended later starts clean.
unset FIND_ISSUE_PLAN_REQUIRE_PRODUCED
WORKTREE_DIR="$TMPROOT"

# ============================================================================
# Summary
# ============================================================================

echo
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
